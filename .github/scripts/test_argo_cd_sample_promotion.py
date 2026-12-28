import base64
from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
from datetime import datetime, timedelta, timezone
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import argo_cd_sample_promotion as promotion


REPO = "example/sample"
TARGET = "example/release"
IMAGE = "ghcr.io/example/sample"
WORKFLOW = "build.yml"
PATH = "digests/argo-cd-sample.digest"
HOMELAB_SHA = "a" * 40
SOURCE_SHA = "b" * 40
PREVIOUS_SHA = "c" * 40
RELEASE_SHA = "d" * 40
TREE_SHA = "e" * 40
BLOB_SHA = "f" * 40
OLD_DIGEST = "sha256:" + "1" * 64
DIGEST = "sha256:" + "2" * 64
RUN_URI = "https://github.com/example/sample/actions/runs/123/attempts/2"
PROVENANCE = "https://slsa.dev/provenance/v1"
SBOM = "https://spdx.dev/Document/v2.3"
HEALTHY_SHA = "1" * 40
FAILED_SOURCE = "2" * 40
CORRECTION_SHA = "9" * 40
CHART_DIGEST = "sha256:" + "a" * 64
REPORTER_APP_ID = 456
NOW = datetime(2026, 12, 27, 12, tzinfo=timezone.utc)


class GitHubFixture:
    def __init__(self):
        self.homelab = HOMELAB_SHA
        self.head = RELEASE_SHA
        self.source = SOURCE_SHA
        self.build_source = SOURCE_SHA
        self.release_branch = "release-pins"
        self.protected = True
        self.conclusion = "success"
        self.attempt = 2
        self.subject = IMAGE
        self.attested_digest = DIGEST[7:]
        self.invocation = RUN_URI
        self.reject_attestation = False
        self.image_media_type = "application/vnd.oci.image.manifest.v1+json"
        self.image_platform = "linux\namd64"
        self.pin = OLD_DIGEST
        self.previous_source = PREVIOUS_SHA
        self.compare = "ahead"
        self.extra_tree_entry = None
        self.pin_mode = "100644"
        self.concurrent_update = False
        self.next_release = "9" * 40
        self.write_attempts = 0
        self.commits = []

    def run(self, args, *, env, input=None, **kwargs):
        assert "PROMOTION_READ_TOKEN" not in env and "PROMOTION_WRITE_TOKEN" not in env
        if args[:3] == ["docker", "buildx", "imagetools"]:
            assert "GH_TOKEN" not in env
            if args[4] == f"{IMAGE}@{DIGEST}":
                return self.response(args, f"{self.image_media_type}\n{self.image_platform}", raw=True)
            assert args[4] == f"{IMAGE}:sha-{self.build_source}"
            return self.response(args, DIGEST, raw=True)
        if args[:3] == ["gh", "attestation", "verify"]:
            assert env["GH_TOKEN"] == "read-token"
            assert args[3] == f"oci://{IMAGE}@{DIGEST}"
            for flag, value in {
                "--repo": REPO,
                "--source-ref": "refs/heads/main",
                "--source-digest": self.build_source,
                "--cert-identity": f"https://github.com/{REPO}/.github/workflows/{WORKFLOW}@refs/heads/main",
            }.items():
                assert args[args.index(flag) + 1] == value
            predicate = args[args.index("--predicate-type") + 1]
            if self.reject_attestation and predicate == SBOM:
                return subprocess.CompletedProcess(args, 1, "", "::error::untrusted remote text")
            return self.response(args, [{
                "verificationResult": {
                    "signature": {"certificate": {"runInvocationURI": self.invocation}},
                    "statement": {
                        "predicateType": predicate,
                        "subject": [{"name": self.subject, "digest": {"sha256": self.attested_digest}}],
                    },
                },
            }])
        route = args[4]
        assert args[:4] == ["gh", "api", "--hostname", "github.com"]
        if route == "graphql":
            assert env["GH_TOKEN"] == "write-token"
            payload = json.loads(input)
            assert "createCommitOnBranch" in payload["query"]
            change = payload["variables"]["input"]
            self.write_attempts += 1
            if self.concurrent_update:
                self.head = "7" * 40
            if change["expectedHeadOid"] != self.head:
                return self.response(args, {"errors": [{"type": "STALE_DATA"}]})
            self.commits.append(change)
            self.pin = base64.b64decode(change["fileChanges"]["additions"][0]["contents"]).decode().strip()
            self.previous_source = SOURCE_SHA
            self.head = self.next_release
            return self.response(args, {"data": {"createCommitOnBranch": {"commit": {"oid": self.head}}}})
        assert env["GH_TOKEN"] == "read-token"
        if route == f"repos/{TARGET}/git/ref/heads/main":
            return self.ref(args, "refs/heads/main", self.homelab)
        if route == f"repos/{REPO}/git/ref/heads/main":
            return self.ref(args, "refs/heads/main", self.source)
        if route == f"repos/{REPO}/actions/workflows/{WORKFLOW}/runs?branch=main&event=push&head_sha={self.build_source}&per_page=1":
            return self.response(args, {"total_count": 1, "workflow_runs": [{
                "id": 123,
                "run_attempt": self.attempt,
                "repository": {"full_name": REPO},
                "head_repository": {"full_name": REPO},
                "head_branch": "main",
                "head_sha": self.build_source,
                "event": "push",
                "path": f".github/workflows/{WORKFLOW}",
                "status": "completed",
                "conclusion": self.conclusion,
            }]})
        if route == f"repos/{TARGET}/branches/release-pins":
            return self.response(args, {
                "name": self.release_branch, "protected": self.protected, "commit": {"sha": self.head},
            })
        if route == f"repos/{TARGET}/git/commits/{self.head}":
            return self.response(args, {
                "sha": self.head, "tree": {"sha": TREE_SHA},
                "parents": [],
                "message": (
                    f"Pin sample\n\nSource-Repository: {REPO}\nSource-Ref: refs/heads/main\n"
                    f"Source-SHA: {self.previous_source}\nPromoted-Image: {IMAGE}@{self.pin}"
                ),
            })
        if route == f"repos/{TARGET}/git/trees/{TREE_SHA}?recursive=1":
            entries = [
                {"path": "digests", "mode": "040000", "type": "tree"},
                {"path": PATH, "mode": self.pin_mode, "type": "blob", "sha": BLOB_SHA},
            ]
            if self.extra_tree_entry:
                entries.append(self.extra_tree_entry)
            return self.response(args, {"sha": TREE_SHA, "truncated": False, "tree": entries})
        if route == f"repos/{TARGET}/git/blobs/{BLOB_SHA}":
            content = base64.b64encode(f"{self.pin}\n".encode()).decode()
            return self.response(args, {"sha": BLOB_SHA, "encoding": "base64", "content": content})
        if route == f"repos/{REPO}/compare/{PREVIOUS_SHA}...{SOURCE_SHA}":
            return self.response(args, {"status": self.compare})
        raise AssertionError(f"unexpected GitHub route: {route}")

    @staticmethod
    def response(args, payload, *, raw=False):
        return subprocess.CompletedProcess(args, 0, payload if raw else json.dumps(payload), "")

    def ref(self, args, ref, sha):
        return self.response(args, {"ref": ref, "object": {"type": "commit", "sha": sha}})


def stamp(seconds):
    return (NOW + timedelta(seconds=seconds)).strftime("%Y-%m-%dT%H:%M:%SZ")


def rollout_check(sha, digest, check_id, conclusion, *, observed=-20, previous=None):
    report = {
        "schema": 1,
        "application": "argo-cd-sample",
        "release_sha": sha,
        "chart_digest": CHART_DIGEST,
        "image_repository": IMAGE,
        "image_digest": digest,
        "operation_finished": "2026-12-26T00:00:00Z",
        "application_uid": "00000000-0000-0000-0000-000000000001",
        "deployment_uid": "00000000-0000-0000-0000-000000000002",
        "generation": 3,
        "replicaset_uid": "00000000-0000-0000-0000-000000000003",
        "pod_uid": "00000000-0000-0000-0000-000000000004",
        "conclusion": conclusion,
        "observed_at": stamp(observed),
        "previous_failure_at": stamp(previous) if previous is not None else None,
        "reason": "RunningManifestVerified" if conclusion == "success" else "ProgressDeadlineExceeded",
    }
    return {
        "id": check_id, "app": {"id": REPORTER_APP_ID}, "name": "argocd-sample-rollout",
        "head_sha": sha, "external_id": f"argo-cd-sample:{sha}", "status": "completed",
        "conclusion": conclusion, "output": {"text": json.dumps(report)},
    }


class PrivateReporter(unittest.TestCase):
    def test_talos_check_requires_its_own_application_and_external_id(self):
        run = rollout_check(RELEASE_SHA, DIGEST, 23, "success")
        run["name"] = "talos-rollout"
        run["external_id"] = f"talos:{RELEASE_SHA}"
        reader = unittest.mock.Mock()
        reader.get.return_value = {"check_runs": [run]}
        release = promotion.Release(RELEASE_SHA, DIGEST, FAILED_SOURCE, None, [], True, None)
        producer = promotion.Producer("example/app", "ci.yml", IMAGE)
        reporter = promotion.Reporter(REPORTER_APP_ID, CHART_DIGEST, application="talos")
        with self.assertRaises(promotion.Rejected):
            reporter.check(reader, "example/delivery", producer, release)
        run["output"]["text"] = run["output"]["text"].replace("argo-cd-sample", "talos")
        self.assertTrue(reporter.check(reader, "example/delivery", producer, release).healthy)
        self.assertIn("check_name=talos-rollout&", reader.get.call_args.args[0])
        run["external_id"] = f"argo-cd-sample:{RELEASE_SHA}"
        with self.assertRaises(promotion.Rejected):
            reporter.check(reader, "example/delivery", producer, release)


class RecoveryGitHub(GitHubFixture):
    def __init__(self):
        super().__init__()
        self.history = {
            RELEASE_SHA: (HEALTHY_SHA, FAILED_SOURCE, DIGEST),
            HEALTHY_SHA: (None, PREVIOUS_SHA, OLD_DIGEST),
        }
        self.checks = {
            RELEASE_SHA: [rollout_check(RELEASE_SHA, DIGEST, 23, "failure", previous=-80)],
            HEALTHY_SHA: [rollout_check(HEALTHY_SHA, OLD_DIGEST, 21, "success", observed=-3600)],
        }
        self.unsigned = set()
        self.legacy = set()
        self.created = {}
        self.source_comparisons = {
            (PREVIOUS_SHA, FAILED_SOURCE): "ahead",
            (PREVIOUS_SHA, SOURCE_SHA): "ahead",
            (FAILED_SOURCE, SOURCE_SHA): "ahead",
        }
        self.commit_timeouts = []
        self.ambiguous_write = False

    def run(self, args, *, env, input=None, **kwargs):
        route = args[4]
        target_git = f"repos/{TARGET}/git/"
        if route.startswith(target_git + "commits/"):
            sha = route.rsplit("/", 1)[-1]
            parent, source, digest = self.history[sha]
            message = (
                f"Promote argo-cd-sample image\n\nSource-Repository: {REPO}\nSource-Ref: refs/heads/main\n"
                f"Source-SHA: {source}\nPromoted-Image: {IMAGE}@{digest}"
            )
            if sha not in self.legacy:
                message += f"\nSource-Run: {RUN_URI}"
            if sha in self.created:
                written = self.created[sha]
                message = written["headline"] + "\n\n" + written["body"]
            return self.response(args, {
                "sha": sha, "tree": {"sha": sha},
                "parents": [{"sha": parent}] if parent else [],
                "message": message,
                "verification": {
                    "verified": sha not in self.unsigned, "reason": "valid" if sha not in self.unsigned else "unsigned",
                },
            })
        if route.startswith(target_git + "trees/"):
            sha = route.rsplit("/", 1)[-1].split("?")[0]
            return self.response(args, {"sha": sha, "truncated": False, "tree": [
                {"path": "digests", "mode": "040000", "type": "tree"},
                {"path": PATH, "mode": "100644", "type": "blob", "sha": sha},
            ]})
        if route.startswith(target_git + "blobs/"):
            sha = route.rsplit("/", 1)[-1]
            digest = self.history[sha][2]
            return self.response(args, {
                "sha": sha, "encoding": "base64", "content": base64.b64encode(f"{digest}\n".encode()).decode(),
            })
        if "/check-runs?" in route:
            assert env["GH_TOKEN"] == "read-token"
            sha = route.split("/")[-2]
            params = dict(param.split("=") for param in route.split("?")[-1].split("&"))
            assert params == {
                "check_name": "argocd-sample-rollout", "app_id": str(REPORTER_APP_ID), "filter": "all",
                "per_page": "100", "page": params["page"],
            }
            page = int(params["page"])
            return self.response(args, {"check_runs": self.checks.get(sha, [])[(page - 1) * 100:page * 100]})
        if route.startswith(f"repos/{REPO}/compare/"):
            base, source = route.rsplit("/", 1)[-1].split("...")
            return self.response(args, {"status": self.source_comparisons[(base, source)]})
        if route == "graphql":
            self.commit_timeouts.append(kwargs["timeout"])
        previous_size = len(self.commits)
        result = super().run(args, env=env, input=input, **kwargs)
        if len(self.commits) > previous_size:
            commit = self.commits[-1]
            body = commit["message"]["body"]
            source = next(line.split(": ")[1] for line in body.splitlines() if line.startswith("Source-SHA: "))
            self.history[self.head] = (commit["expectedHeadOid"], source, self.pin)
            self.created[self.head] = commit["message"]
            if self.ambiguous_write:
                raise subprocess.TimeoutExpired(args, kwargs["timeout"])
        return result


class PromotionTests(unittest.TestCase):
    def setUp(self):
        self.github = GitHubFixture()
        self.policy = promotion.Producer(REPO, WORKFLOW, IMAGE)
        fake = patch.object(promotion.subprocess, "run", side_effect=self.github.run)
        fake.start()
        self.addCleanup(fake.stop)
        self.read = promotion.GitHub("read-token")
        self.write = promotion.GitHub("write-token")

    def verify(self):
        return promotion.verify(self.read, TARGET, self.policy, HOMELAB_SHA)

    def apply(self, plan):
        return promotion.write(self.read, self.write, TARGET, self.policy, HOMELAB_SHA, plan)

    def test_success_writes_only_selected_digest_with_source_metadata(self):
        self.assertEqual(self.apply(self.verify()), "9" * 40)
        change, = self.github.commits
        self.assertEqual(change["branch"], {"repositoryNameWithOwner": TARGET, "branchName": "release-pins"})
        self.assertEqual(change["expectedHeadOid"], RELEASE_SHA)
        self.assertEqual(change["fileChanges"], {"additions": [{
            "path": PATH, "contents": base64.b64encode(f"{DIGEST}\n".encode()).decode(),
        }]})
        self.assertIn(f"Source-SHA: {SOURCE_SHA}", change["message"]["body"])
        self.assertIn(f"Source-Run: {RUN_URI}", change["message"]["body"])

    def test_cli_hands_the_verified_plan_to_the_writer_in_the_same_run(self):
        with tempfile.TemporaryDirectory() as temp:
            plan = Path(temp) / "plan.json"
            output = Path(temp) / "output"
            env = {
                **self.workflow_env(),
                "GITHUB_OUTPUT": str(output),
            }
            with patch.dict(os.environ, env, clear=True), redirect_stdout(io.StringIO()):
                with patch.object(promotion.sys, "argv", ["promotion", "verify", str(plan)]):
                    self.assertEqual(promotion.main(), 0)
                self.assertEqual(output.read_text(), "ready=true\n")
                self.assertEqual(self.github.commits, [])
                with patch.dict(os.environ, {"PROMOTION_WRITE_TOKEN": "write-token"}):
                    with patch.object(promotion.sys, "argv", ["promotion", "write", str(plan)]):
                        self.assertEqual(promotion.main(), 0)
                self.assertEqual(self.github.pin, DIGEST)

    def test_disabled_wrong_ref_or_wrong_repository_cannot_verify_or_write(self):
        for key, value in [
            ("PROMOTION_ENABLED", ""),
            ("GITHUB_REF", "refs/heads/unreviewed"),
            ("GITHUB_REPOSITORY", "example/other"),
            ("GITHUB_EVENT_NAME", "pull_request"),
        ]:
            with self.subTest(key=key), patch.dict(os.environ, {**self.workflow_env(), key: value}, clear=True):
                for phase in ["verify", "write"]:
                    with patch.object(promotion.sys, "argv", ["promotion", phase, "no-plan"]):
                        with patch.object(promotion.subprocess, "run") as command, redirect_stderr(io.StringIO()):
                            self.assertEqual(promotion.main(), 1)
                        command.assert_not_called()

    @staticmethod
    def workflow_env():
        return {
            "PROMOTION_REPOSITORY": TARGET,
            "GITHUB_REPOSITORY": TARGET,
            "GITHUB_REF": "refs/heads/main",
            "GITHUB_REF_PROTECTED": "true",
            "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_SHA": HOMELAB_SHA,
            "PROMOTION_ENABLED": "true",
            "PRODUCER_REPO": REPO,
            "PRODUCER_WORKFLOW": WORKFLOW,
            "PRODUCER_IMAGE": IMAGE,
            "PROMOTION_READ_TOKEN": "read-token",
        }

    def test_invalid_attestations_cannot_authorize_a_write(self):
        for field, value in [
            ("reject_attestation", True),
            ("subject", "ghcr.io/other/sample"),
            ("attested_digest", OLD_DIGEST[7:]),
            ("invocation", RUN_URI[:-1] + "1"),
        ]:
            with self.subTest(field=field):
                self.github = GitHubFixture()
                setattr(self.github, field, value)
                with patch.object(promotion.subprocess, "run", side_effect=self.github.run):
                    with self.assertRaisesRegex(promotion.Rejected, "attestation"):
                        self.verify()
                self.assertEqual(self.github.commits, [])

    def test_failed_authoritative_run_is_rejected(self):
        self.github.conclusion = "failure"
        with self.assertRaisesRegex(promotion.Rejected, "did not succeed"):
            self.verify()
        self.assertEqual(self.github.commits, [])

    def test_ambiguous_or_unsupported_runtime_identity_is_rejected(self):
        for field, value in [
            ("image_media_type", "application/vnd.oci.image.index.v1+json"),
            ("image_platform", "linux\narm64"),
        ]:
            with self.subTest(field=field), patch.object(self.github, field, value):
                with self.assertRaisesRegex(promotion.Rejected, "single linux/amd64"):
                    self.verify()
        self.assertEqual(self.github.commits, [])

    def test_successful_promotion_replayed_at_same_sha_is_a_no_op(self):
        self.apply(self.verify())
        with self.assertRaisesRegex(promotion.Skipped, "already pinned"):
            self.verify()
        self.assertEqual(len(self.github.commits), 1)

    def test_older_source_is_rejected_even_if_it_is_now_main(self):
        self.github.compare = "behind"
        with self.assertRaisesRegex(promotion.Rejected, "not a descendant"):
            self.verify()

    def test_same_source_cannot_replace_the_current_pin(self):
        self.github.previous_source = SOURCE_SHA
        with self.assertRaisesRegex(promotion.Rejected, "already promoted a different digest"):
            self.verify()

    def test_source_run_and_reviewed_checkout_are_rechecked_before_writing(self):
        for field, value in [("source", "1" * 40), ("attempt", 3), ("homelab", "2" * 40)]:
            with self.subTest(field=field):
                plan = self.verify()
                with patch.object(self.github, field, value):
                    with self.assertRaisesRegex(promotion.Rejected, "changed"):
                        self.apply(plan)
        self.assertEqual(self.github.commits, [])

    def test_concurrent_release_update_is_not_overwritten_or_retried(self):
        plan = self.verify()
        self.github.concurrent_update = True
        with self.assertRaisesRegex(promotion.Rejected, "conditional commit"):
            self.apply(plan)
        self.assertEqual(self.github.commits, [])
        self.assertEqual(self.github.head, "7" * 40)
        self.assertEqual(self.github.write_attempts, 1)

    def test_unexpected_release_ref_or_tree_is_rejected(self):
        for field, value in [
            ("release_branch", "main"),
            ("protected", False),
            ("pin_mode", "120000"),
            ("extra_tree_entry", {"path": "override.yaml", "mode": "100644", "type": "blob"}),
        ]:
            with self.subTest(field=field), patch.object(self.github, field, value):
                with self.assertRaisesRegex(promotion.Rejected, "release-pins"):
                    self.verify()
        self.assertEqual(self.github.commits, [])


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.github = RecoveryGitHub()
        for context in (
            patch.object(promotion.subprocess, "run", side_effect=self.github.run),
            patch.object(promotion, "utc_now", return_value=NOW),
        ):
            context.start()
            self.addCleanup(context.stop)
        self.reader = promotion.GitHub("read-token")
        self.writer = promotion.GitHub("write-token")
        self.producer = promotion.Producer(REPO, WORKFLOW, IMAGE)

    def verify(self, *, enabled=True):
        return promotion.verify(
            self.reader, TARGET, self.producer, HOMELAB_SHA,
            evidence=promotion.Reporter(REPORTER_APP_ID, CHART_DIGEST), recovery_enabled=enabled,
        )

    def apply(self, plan, *, enabled=True):
        return promotion.write(
            self.reader, self.writer, TARGET, self.producer, HOMELAB_SHA, plan,
            evidence=promotion.Reporter(REPORTER_APP_ID, CHART_DIGEST), recovery_enabled=enabled,
        )

    def test_restores_only_the_last_healthy_digest_before_considering_producer_build(self):
        self.github.conclusion = "failure"
        plan = self.verify()
        self.github.checks[RELEASE_SHA] = [rollout_check(RELEASE_SHA, DIGEST, 23, "failure", observed=-10, previous=-20)]
        self.assertEqual(self.apply(plan), CORRECTION_SHA)
        change, = self.github.commits
        self.assertEqual(change["expectedHeadOid"], RELEASE_SHA)
        self.assertEqual(change["fileChanges"], {"additions": [{
            "path": PATH, "contents": base64.b64encode(f"{OLD_DIGEST}\n".encode()).decode(),
        }]})
        for line in [
            f"Source-SHA: {PREVIOUS_SHA}", f"Source-Run: {RUN_URI}",
            f"Recovery-Failed-Release: {RELEASE_SHA}", f"Recovery-Restored-Release: {HEALTHY_SHA}",
            f"Recovery-Rejected-Source: {FAILED_SOURCE}", f"Recovery-Reporter-App: {REPORTER_APP_ID}",
            "Recovery-Failure-Check: 23", "Recovery-Healthy-Check: 21",
        ]:
            self.assertIn(line, change["message"]["body"].splitlines())
        evidence = next(line.split(": ", 1)[1] for line in change["message"]["body"].splitlines()
                        if line.startswith("Recovery-Failure-Evidence: "))
        self.assertEqual(json.loads(evidence), json.loads(self.github.checks[RELEASE_SHA][0]["output"]["text"]))
        self.assertLessEqual(self.github.commit_timeouts[0], 15)

    def test_opt_out_preserves_promotions_but_disallows_a_prepared_correction(self):
        prepared = self.verify()
        with self.assertRaisesRegex(promotion.Rejected, "not enabled"):
            self.apply(prepared, enabled=False)
        with self.assertRaisesRegex(promotion.Skipped, "already pinned"):
            self.verify(enabled=False)
        self.assertEqual(self.github.write_attempts, 0)

    def test_no_fresh_paired_failure_never_updates_the_release(self):
        for observed, previous, reason in [
            (-181, -220, "two fresh"),
            (-20, -201, "two fresh"),
            (-20, None, "two fresh"),
            (-20, -20, "prior failure timestamp"),
            (1, -50, "future"),
            (-20, 1, "prior failure timestamp"),
        ]:
            with self.subTest(observed=observed, previous=previous):
                self.github.checks[RELEASE_SHA] = [
                    rollout_check(RELEASE_SHA, DIGEST, 23, "failure", observed=observed, previous=previous),
                ]
                with self.assertRaisesRegex(promotion.Rejected, reason):
                    self.verify()
        self.assertEqual(self.github.write_attempts, 0)

    def test_foreign_check_runs_are_ignored_but_duplicate_owned_checks_across_pages_block(self):
        owned, = self.github.checks[RELEASE_SHA]
        foreign = dict(owned, app={"id": REPORTER_APP_ID + 1}, output={"text": "not reporter evidence"})
        wrong_name = dict(owned, name="another-check")
        self.github.checks[RELEASE_SHA] = [foreign, wrong_name] * 50 + [owned]
        plan = self.verify()
        self.github.checks[RELEASE_SHA].insert(0, dict(owned, id=24))
        with self.assertRaisesRegex(promotion.Rejected, "Duplicate owned"):
            self.apply(plan)
        self.github.checks[RELEASE_SHA] = [foreign, wrong_name]
        with self.assertRaisesRegex(promotion.Rejected, "No conclusive owned"):
            self.verify()
        self.github.checks[RELEASE_SHA] = [foreign] * 1000 + [owned]
        with self.assertRaisesRegex(promotion.Rejected, "pagination limit"):
            self.verify()
        self.assertEqual(self.github.write_attempts, 0)

    def test_malformed_owned_check_or_evidence_blocks(self):
        owned, = self.github.checks[RELEASE_SHA]
        for field, value in [
            ("head_sha", HEALTHY_SHA), ("external_id", "wrong"), ("status", "in_progress"),
            ("id", "23"), ("conclusion", "cancelled"),
        ]:
            with self.subTest(field=field):
                self.github.checks[RELEASE_SHA] = [dict(owned, **{field: value})]
                with self.assertRaisesRegex(promotion.Rejected, "Malformed owned"):
                    self.verify()
        for field, value in [
            ("schema", True), ("application", "another-app"), ("release_sha", HEALTHY_SHA),
            ("chart_digest", OLD_DIGEST), ("image_repository", "ghcr.io/other/image"),
            ("image_digest", OLD_DIGEST), ("conclusion", "success"),
            ("reason", "Unknown"), ("generation", False), ("pod_uid", "wrong"),
        ]:
            with self.subTest(field=field):
                payload = json.loads(owned["output"]["text"])
                payload[field] = value
                self.github.checks[RELEASE_SHA] = [dict(owned, output={"text": json.dumps(payload)})]
                with self.assertRaisesRegex(promotion.Rejected, "rollout schema"):
                    self.verify()
        for text in ('{"schema":', '{"schema":2,"schema":1}'):
            with self.subTest(text=text):
                self.github.checks[RELEASE_SHA] = [dict(owned, output={"text": text})]
                with self.assertRaisesRegex(promotion.Rejected, "evidence"):
                    self.verify()
        self.assertEqual(self.github.write_attempts, 0)

    def test_missing_predecessor_or_success_evidence_requires_manual_recovery(self):
        current = self.github.history[RELEASE_SHA]
        self.github.history[RELEASE_SHA] = (None, *current[1:])
        with self.assertRaisesRegex(promotion.Rejected, "No verified healthy ancestor"):
            self.verify()
        self.github.history[RELEASE_SHA] = current
        self.github.checks[HEALTHY_SHA] = []
        with self.assertRaisesRegex(promotion.Rejected, "No verified healthy ancestor"):
            self.verify()
        self.assertEqual(self.github.write_attempts, 0)

    def test_legacy_or_unsigned_history_is_not_used_as_recovery_proof(self):
        for field in ("legacy", "unsigned"):
            for sha in (RELEASE_SHA, HEALTHY_SHA):
                with self.subTest(field=field, sha=sha), patch.object(self.github, field, {sha}):
                    with self.assertRaisesRegex(promotion.Rejected, "No signed, linear recovery history"):
                        self.verify()
        self.assertEqual(self.github.write_attempts, 0)

    def test_walks_actual_parents_past_an_unverified_release(self):
        middle = "6" * 40
        self.github.history[RELEASE_SHA] = (middle, FAILED_SOURCE, DIGEST)
        self.github.history[middle] = (HEALTHY_SHA, "5" * 40, "sha256:" + "3" * 64)
        self.apply(self.verify())
        self.assertEqual(self.github.pin, OLD_DIGEST)

    def test_final_read_rejects_a_changed_rollout_or_stale_report_before_submission(self):
        plan = self.verify()
        failed, = self.github.checks[RELEASE_SHA]
        replacements = [
            (rollout_check(RELEASE_SHA, DIGEST, 23, "success"), "check changed"),
            (dict(failed, conclusion="neutral"), "check changed"),
            (rollout_check(RELEASE_SHA, DIGEST, 24, "failure", previous=-80), "check changed"),
            (rollout_check(RELEASE_SHA, DIGEST, 23, "failure", observed=-181, previous=-220), "two fresh"),
        ]
        new_pod = deepcopy(failed)
        payload = json.loads(new_pod["output"]["text"])
        payload["pod_uid"] = "00000000-0000-0000-0000-000000000005"
        new_pod["output"]["text"] = json.dumps(payload)
        replacements.append((new_pod, "check changed"))
        for replacement, reason in replacements:
            with self.subTest(replacement=replacement):
                self.github.checks[RELEASE_SHA] = [replacement]
                with self.assertRaisesRegex(promotion.Rejected, reason):
                    self.apply(plan)
        self.github.checks[RELEASE_SHA] = [failed]
        with patch.object(promotion, "monotonic", side_effect=[0, 16]):
            with self.assertRaisesRegex(promotion.Rejected, "check took too long"):
                self.apply(plan)
        self.assertEqual(self.github.write_attempts, 0)

    def test_stale_plan_and_concurrent_cas_each_leave_the_moved_release_unchanged(self):
        plan = self.verify()
        with patch.object(self.github, "head", HEALTHY_SHA):
            with self.assertRaisesRegex(promotion.Rejected, "Release head changed"):
                self.apply(plan)
        self.github.concurrent_update = True
        with self.assertRaisesRegex(promotion.Rejected, "conditional commit.*no retry"):
            self.apply(plan)
        self.assertEqual(self.github.head, "7" * 40)
        self.assertEqual(self.github.write_attempts, 1)
        self.assertEqual(self.github.commits, [])

    def test_lost_mutation_response_does_not_repeat_a_written_correction(self):
        plan = self.verify()
        self.github.ambiguous_write = True
        with self.assertRaisesRegex(promotion.Rejected, "Could not confirm.*no retry"):
            self.apply(plan)
        self.assertEqual(self.github.head, CORRECTION_SHA)
        self.assertEqual(self.github.pin, OLD_DIGEST)
        with self.assertRaisesRegex(promotion.Rejected, "Release head changed"):
            self.apply(plan)
        self.assertEqual(self.github.write_attempts, 1)

    def test_duplicate_attempt_and_failed_correction_are_not_recoverable(self):
        plan = self.verify()
        self.assertEqual(self.apply(plan), CORRECTION_SHA)
        with self.assertRaisesRegex(promotion.Rejected, "Release head changed"):
            self.apply(plan)
        with self.assertRaisesRegex(promotion.Rejected, "not confirmed healthy"):
            self.verify()
        self.github.checks[CORRECTION_SHA] = [rollout_check(CORRECTION_SHA, OLD_DIGEST, 25, "failure", previous=-80)]
        for enabled in (True, False):
            with self.subTest(recovery_enabled=enabled), self.assertRaisesRegex(promotion.Rejected, "not confirmed healthy"):
                self.verify(enabled=enabled)
        self.assertEqual(self.github.write_attempts, 1)

    def test_next_promotion_requires_the_correction_health_and_both_source_fences(self):
        self.apply(self.verify())
        old_check, = self.github.checks[HEALTHY_SHA]
        self.github.checks[CORRECTION_SHA] = [old_check]
        with self.assertRaisesRegex(promotion.Rejected, "Malformed owned"):
            self.verify()
        self.github.checks[CORRECTION_SHA] = [rollout_check(CORRECTION_SHA, OLD_DIGEST, 25, "success", observed=-181)]
        with self.assertRaisesRegex(promotion.Rejected, "not confirmed healthy"):
            self.verify()
        self.github.checks[CORRECTION_SHA] = [rollout_check(CORRECTION_SHA, OLD_DIGEST, 25, "success")]
        for fence, message in [(PREVIOUS_SHA, "promoted source"), (FAILED_SOURCE, "rejected source")]:
            with self.subTest(fence=fence), patch.dict(self.github.source_comparisons, {(fence, SOURCE_SHA): "diverged"}):
                with self.assertRaisesRegex(promotion.Rejected, message):
                    self.verify()
        with patch.multiple(self.github, source=FAILED_SOURCE, build_source=FAILED_SOURCE):
            with self.assertRaisesRegex(promotion.Rejected, "rejected source cannot be promoted"):
                self.verify(enabled=False)
        self.github.next_release = "8" * 40
        plan = self.verify(enabled=False)
        self.assertEqual(self.apply(plan, enabled=False), self.github.next_release)
        self.assertEqual(self.github.pin, DIGEST)
        self.assertEqual(self.github.commits[-1]["expectedHeadOid"], CORRECTION_SHA)

    def test_new_failure_blocks_an_in_flight_promotion_plan_when_recovery_is_enabled(self):
        self.github.history[RELEASE_SHA] = (HEALTHY_SHA, FAILED_SOURCE, OLD_DIGEST)
        self.github.checks[RELEASE_SHA] = [rollout_check(RELEASE_SHA, OLD_DIGEST, 23, "success")]
        plan = self.verify()
        self.github.checks[RELEASE_SHA] = [rollout_check(RELEASE_SHA, OLD_DIGEST, 23, "failure", previous=-80)]
        with self.assertRaisesRegex(promotion.Rejected, "rollout failed before the promotion write"):
            self.apply(plan)
        self.assertEqual(self.github.write_attempts, 0)

    def test_neutral_correction_check_blocks_promotion_until_fresh_success(self):
        self.apply(self.verify())
        healthy = rollout_check(CORRECTION_SHA, OLD_DIGEST, 25, "success")
        self.github.checks[CORRECTION_SHA] = [healthy]
        plan = self.verify()
        self.github.checks[CORRECTION_SHA] = [dict(healthy, conclusion="neutral")]
        with self.assertRaisesRegex(promotion.Rejected, "not confirmed healthy"):
            self.verify()
        with self.assertRaisesRegex(promotion.Rejected, "not confirmed healthy"):
            self.apply(plan)
        self.assertEqual(self.github.write_attempts, 1)
        self.github.checks[CORRECTION_SHA] = [healthy]
        self.github.next_release = "8" * 40
        self.assertEqual(self.apply(self.verify()), self.github.next_release)

    def test_cli_hands_off_the_recovery_plan_and_annotates_the_written_correction(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "plan"
            output = Path(temp) / "output"
            env = {
                **PromotionTests.workflow_env(),
                "RECOVERY_ENABLED": "true",
                "REPORTER_APP_ID": str(REPORTER_APP_ID),
                "REPORTER_CHART_DIGEST": CHART_DIGEST,
                "GITHUB_ACTIONS": "true",
                "GITHUB_OUTPUT": str(output),
                "PROMOTION_WRITE_TOKEN": "write-token",
            }
            with patch.dict(os.environ, env, clear=True), redirect_stdout(io.StringIO()) as stdout:
                with patch.object(promotion.sys, "argv", ["writer", "verify", str(path)]):
                    self.assertEqual(promotion.main(), 0)
                self.assertEqual(output.read_text(), "ready=true\n")
                with patch.object(promotion.sys, "argv", ["writer", "write", str(path)]):
                    self.assertEqual(promotion.main(), 0)
                self.assertIn(f"::warning title=Argo CD sample release::Correction {CORRECTION_SHA}", stdout.getvalue())
                with patch.object(promotion.sys, "argv", ["writer", "verify", str(path)]):
                    with redirect_stderr(io.StringIO()) as stderr:
                        self.assertEqual(promotion.main(), 1)
                    self.assertIn("use manual recovery", stderr.getvalue())
                    self.assertIn("::error title=Argo CD sample release::", stdout.getvalue())


if __name__ == "__main__":
    unittest.main()
