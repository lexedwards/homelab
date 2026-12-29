import hashlib
import json
import os
from pathlib import Path
import unittest

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

from argo_cd_sample_promotion import Build, Release
from private_release import Producer, Rejected, verify, verify_pinned


REPO = "example/receiver"
IMAGE = f"ghcr.io/{REPO}"
CHART = f"{IMAGE}/charts/receiver"
SOURCE = f"https://github.com/{REPO}"
SHA = "a" * 40
WORKFLOW = ".github/workflows/ci.yml"
PRODUCER = Producer(REPO, "ci.yml", IMAGE)


class Registry:
    def __init__(self):
        self.objects = {}

    def store(self, repo, data):
        raw = data if isinstance(data, bytes) else json.dumps(data).encode()
        digest = "sha256:" + hashlib.sha256(raw).hexdigest()
        self.objects[f"{repo}@{digest}"] = raw
        return {"digest": digest, "size": len(raw)}

    def fetch(self, kind, ref):
        if kind == "descriptor":
            return json.dumps(self.descriptor).encode()
        return self.objects[ref]


class GitHub:
    def __init__(self):
        self.run = dict(id=123, run_attempt=2, workflow_id=17, path=WORKFLOW, head_sha=SHA,
                        head_branch="main", event="push", conclusion="success", status="completed",
                        repository={"full_name": REPO}, head_repository={"full_name": REPO})
        self.jobs = [dict(name=name, run_id=123, run_attempt=2, head_sha=SHA, conclusion="success",
                          labels=["ubuntu-24.04"], runner_group_name="GitHub Actions")
                     for name in ("check", "package", "eligible", "publish")]
        self.release = dict(tag_name="v1.0.0", target_commitish=SHA, draft=False, prerelease=False,
                            author={"login": "github-actions[bot]"})
        self.tag = dict(type="commit", sha=SHA)
        self.author = {"login": "github-actions[bot]"}
        self.head_ref = dict(ref="release-please--branches--main--components--receiver", repo={"full_name": REPO})
        self.tip = SHA
        self.ancestry = "ahead"

    def head(self, repo, branch):
        return self.tip

    def get(self, path, reason):
        route = path.split("?")[0].removeprefix(f"repos/{REPO}/")
        return {
            f"compare/{SHA}...{self.tip}": {"status": self.ancestry},
            "actions/workflows/ci.yml/runs": {"total_count": 1, "workflow_runs": [self.run]},
            "actions/runs/123": self.run,
            "actions/runs/123/attempts/2/jobs": {"total_count": len(self.jobs), "jobs": self.jobs},
            f"commits/{SHA}/pulls": [dict(number=9, user=self.author, head=self.head_ref,
                                         merged_at="2026-01-01T12:00:00Z", merge_commit_sha=SHA,
                                         base={"ref": "main", "repo": {"full_name": REPO}})],
            "releases/latest": self.release,
            "releases/tags/v1.0.0": self.release,
            "git/ref/tags/v1.0.0": {"object": self.tag},
            "contents/.release-please-manifest.json": {"content": "eyIuIjoiMS4wLjAifQ=="},
        }[route]


class PrivateRelease(unittest.TestCase):
    def setUp(self):
        self.github = GitHub()
        self.registry = Registry()
        self.key = Ed25519PrivateKey.generate()
        self.config = self.registry.store(IMAGE, dict(os="linux", architecture="amd64"))
        self.manifest = dict(mediaType="application/vnd.oci.image.manifest.v1+json",
                             config=self.config | {"mediaType": "application/vnd.oci.image.config.v1+json"})
        self.image = self.registry.store(IMAGE, self.manifest)["digest"]
        self.helm = dict(schemaVersion=2, mediaType=self.manifest["mediaType"],
                         config={"mediaType": "application/vnd.cncf.helm.config.v1+json"},
                         layers=[{"mediaType": "application/vnd.cncf.helm.chart.content.v1.tar+gzip"}])
        self.chart = self.registry.store(CHART, self.helm)["digest"]
        image = {"name": IMAGE, "digest": {"sha256": self.image[7:]}}
        chart = {"name": CHART, "digest": {"sha256": self.chart[7:]}}
        self.definition = {
            "buildType": f"{SOURCE}/blob/{SHA}/{WORKFLOW}",
            "externalParameters": {"repository": SOURCE, "ref": "refs/heads/main", "event": "push"},
            "resolvedDependencies": [{"uri": f"git+{SOURCE}@refs/heads/main", "digest": {"gitCommit": SHA}}],
        }
        self.metadata = {"invocationId": f"{SOURCE}/actions/runs/123/attempts/2"}
        self.sbom = dict(spdxVersion="SPDX-2.3", SPDXID="SPDXRef-DOCUMENT", dataLicense="CC0-1.0",
                         name="fixture", documentNamespace="https://example.invalid/document",
                         creationInfo={"created": "2026-01-01T12:00:00Z", "creators": ["Tool: fixture"]},
                         packages=[dict(name="receiver", SPDXID="SPDXRef-app", downloadLocation="NOASSERTION")])
        self.bundle = [
            dict(_type="https://in-toto.io/Statement/v1", predicateType="https://slsa.dev/provenance/v1",
                 subject=[image, chart], predicate={"buildDefinition": self.definition, "runDetails": {
                     "builder": {"id": f"{SOURCE}/{WORKFLOW}@refs/heads/main"}, "metadata": self.metadata}}),
            dict(_type="https://in-toto.io/Statement/v1", predicateType="https://spdx.dev/Document/v2.3",
                 subject=[image], predicate=self.sbom),
        ]

    def check(self, *, signing_key=None, pinned=None):
        raw = json.dumps(self.bundle).encode()
        layers = []
        for name, payload in [("release.json", raw), ("release.sig", (signing_key or self.key).sign(raw))]:
            layers.append(self.registry.store(IMAGE, payload) | {"annotations": {"org.opencontainers.image.title": name}})
        self.registry.objects[f"{IMAGE}:evidence-123-2"] = json.dumps({"layers": layers}).encode()
        args = (self.github, self.registry, PRODUCER, 17, CHART,
                self.key.public_key(), Path(os.environ["SPDX_SCHEMA"]))
        return verify(*args) if pinned is None else verify_pinned(*args, pinned)

    def test_unreleased_commits_do_not_hide_latest_release(self):
        self.github.tip = "f"*40
        release = Release("d"*40, self.image, SHA, Build(SHA, 123, 2), [], True, None)
        self.assertEqual(self.check(pinned=release)["image"], self.image)
        self.assertEqual(self.check()["sha"], SHA)
        for field, bad in (("signed", False), ("digest", self.chart), ("build", Build(SHA, 123, 1)),
                           ("source", "e"*40)):
            with self.subTest(field=field), self.assertRaises(Rejected):
                self.check(pinned=Release(**(vars(release) | {field: bad})))
        self.github.ancestry = "diverged"
        with self.assertRaises(Rejected):
            self.check(pinned=release)

    def test_verified_image_and_chart_are_distinct_outputs(self):
        self.assertEqual(self.check(), dict(sha=SHA, run=123, attempt=2, image=self.image, chart=self.chart))

    def test_untrusted_signer(self):
        with self.assertRaises(Rejected):
            self.check(signing_key=Ed25519PrivateKey.generate())

    def test_signed_but_mismatched_evidence(self):
        for target, key, bad in [
            (self.metadata, "invocationId", f"{SOURCE}/actions/runs/123/attempts/1"),
            (self.definition, "buildType", f"{SOURCE}/blob/{'c' * 40}/{WORKFLOW}"),
            (self.bundle[1], "subject", self.bundle[0]["subject"][1:]),
            (self.bundle[0]["subject"][1], "name", IMAGE),
            (self.sbom, "packages", [None]),
        ]:
            with self.subTest(key=key), self.assertRaises(Rejected):
                old, target[key] = target[key], bad
                try:
                    self.check()
                finally:
                    target[key] = old

    def test_wrong_workflow_partial_rerun_or_invalid_release(self):
        for target, key, bad in [
            (self.github.run, "workflow_id", 23), (self.github.run, "event", "pull_request"),
            (self.github.jobs[0], "run_attempt", 1), (self.github.jobs[3], "conclusion", "skipped"),
            (self.github.jobs[2], "runner_group_name", "self-hosted"),
            (self.github.author, "login", "owner"), (self.github.head_ref, "ref", "feature"),
            (self.github.release, "draft", True), (self.github.release, "prerelease", True),
            (self.github.release, "tag_name", "v2.0.0"), (self.github.tag, "sha", "c"*40),
        ]:
            with self.subTest(key=key), self.assertRaises(Rejected):
                old, target[key] = target[key], bad
                try:
                    self.check()
                finally:
                    target[key] = old

    def test_reject_substituted_registry_content(self):
        self.registry.objects[f"{IMAGE}@{self.image}"] += b" "
        with self.assertRaises(Rejected):
            self.check()

    def test_helm_can_omit_the_inline_manifest_type(self):
        del self.helm["mediaType"]
        self.registry.descriptor = self.registry.store(CHART, self.helm) | {"mediaType": self.manifest["mediaType"]}
        chart = self.registry.descriptor["digest"]
        self.bundle[0]["subject"][1]["digest"]["sha256"] = chart[7:]
        self.assertEqual(self.check()["chart"], chart)
        for key, bad in (("digest", self.image), ("size", 0), ("mediaType", "application/octet-stream")):
            with self.subTest(key=key), self.assertRaisesRegex(Rejected, "descriptor"):
                old, self.registry.descriptor[key] = self.registry.descriptor[key], bad
                try:
                    self.check()
                finally:
                    self.registry.descriptor[key] = old

    def test_reject_conflicting_chart_types_even_when_signed(self):
        for change in (dict(mediaType="application/vnd.oci.image.index.v1+json"),
                       dict(schemaVersion=1), dict(layers=[]),
                       dict(layers=[{"mediaType": "application/octet-stream"}])):
            with self.subTest(change=change), self.assertRaisesRegex(Rejected, "Helm chart"):
                chart = self.registry.store(CHART, self.helm | change)["digest"]
                self.bundle[0]["subject"][1]["digest"]["sha256"] = chart[7:]
                self.check()

    def test_wrong_platform_even_with_valid_signature(self):
        config = self.registry.store(IMAGE, dict(os="linux", architecture="arm64"))
        self.manifest["config"].update(config)
        image = self.registry.store(IMAGE, self.manifest)["digest"]
        self.bundle[0]["subject"][0]["digest"]["sha256"] = image[7:]
        with self.assertRaisesRegex(Rejected, "platform"):
            self.check()

    def test_tag_moved_during_registry_read(self):
        def fetch(kind, ref):
            self.github.tag["sha"] = "d" * 40
            return self.registry.objects[ref]

        self.registry.fetch = fetch
        with self.assertRaises(Rejected):
            self.check()

    def test_recheck_main_after_registry_read(self):
        def fetch(kind, ref):
            self.github.tip = "f" * 40
            self.github.ancestry = "diverged"
            return self.registry.objects[ref]

        self.registry.fetch = fetch
        with self.assertRaises(Rejected):
            self.check()
