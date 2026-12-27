import base64
from contextlib import redirect_stderr, redirect_stdout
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
SBOM = "https://spdx.dev/Document"


class GitHubFixture:
    def __init__(self):
        self.homelab = HOMELAB_SHA
        self.head = RELEASE_SHA
        self.source = SOURCE_SHA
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
        self.write_attempts = 0
        self.commits = []

    def run(self, args, *, env, input=None, **kwargs):
        assert "PROMOTION_READ_TOKEN" not in env and "PROMOTION_WRITE_TOKEN" not in env
        if args[:3] == ["docker", "buildx", "imagetools"]:
            assert "GH_TOKEN" not in env
            if args[4] == f"{IMAGE}@{DIGEST}":
                return self.response(args, f"{self.image_media_type}\n{self.image_platform}", raw=True)
            assert args[4] == f"{IMAGE}:sha-{SOURCE_SHA}"
            return self.response(args, DIGEST, raw=True)
        if args[:3] == ["gh", "attestation", "verify"]:
            assert env["GH_TOKEN"] == "read-token"
            assert args[3] == f"oci://{IMAGE}@{DIGEST}"
            for flag, value in {
                "--repo": REPO,
                "--source-ref": "refs/heads/main",
                "--source-digest": SOURCE_SHA,
                "--cert-identity": f"https://github.com/{REPO}/.github/workflows/{WORKFLOW}@refs/heads/main",
            }.items():
                assert args[args.index(flag) + 1] == value
            predicate = args[args.index("--predicate-type") + 1]
            if self.reject_attestation and predicate == SBOM:
                return subprocess.CompletedProcess(args, 1, "", "::error::untrusted remote text")
            return self.response(args, [{
                "verificationResult": {
                    "signature": {"certificate": {"extensions": {"runInvocationURI": self.invocation}}},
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
            self.head = "9" * 40
            return self.response(args, {"data": {"createCommitOnBranch": {"commit": {"oid": self.head}}}})
        assert env["GH_TOKEN"] == "read-token"
        if route == f"repos/{TARGET}/git/ref/heads/main":
            return self.ref(args, "refs/heads/main", self.homelab)
        if route == f"repos/{REPO}/git/ref/heads/main":
            return self.ref(args, "refs/heads/main", self.source)
        if route == f"repos/{REPO}/actions/workflows/{WORKFLOW}/runs?branch=main&event=push&head_sha={SOURCE_SHA}&per_page=1":
            return self.response(args, {"total_count": 1, "workflow_runs": [{
                "id": 123,
                "run_attempt": self.attempt,
                "repository": {"full_name": REPO},
                "head_repository": {"full_name": REPO},
                "head_branch": "main",
                "head_sha": SOURCE_SHA,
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


if __name__ == "__main__":
    unittest.main()
