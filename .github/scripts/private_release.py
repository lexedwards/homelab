"""Verify the current reviewed producer build without writing a release pin."""

import argparse
import base64
from dataclasses import asdict
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryFile

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from cryptography.hazmat.primitives.serialization import load_pem_public_key
from jsonschema import Draft7Validator

from argo_cd_sample_promotion import (
    DIGEST, MAIN, PREDICATES, SHA, GitHub, Producer, Rejected, Skipped,
    require, require_descendant, successful_build, unique_object, validate,
)


SCHEMA_SHA = "239208b7ac287b3cf5d9a9af23f9d69863971102a5e1587a27a398b43490b89b"
MANIFEST = "application/vnd.oci.image.manifest.v1+json"
MAX_BYTES = 16 * 1024 * 1024


def latest_release(github, producer):
    release = github.get(f"repos/{producer.repo}/releases/latest", "Cannot read latest release.")
    return validate(SHA, release["target_commitish"], "Expected a release at an exact commit.")


def released_build(github, producer, workflow_id, *, pinned=None):
    repo = producer.repo
    tip = github.head(repo, "main")
    if pinned is None:
        sha = latest_release(github, producer)
    else:
        require(pinned.signed is True and pinned.build is not None and pinned.source == pinned.build.sha,
                "Expected an inspected signed release with build metadata.")
        sha = pinned.source
    if sha != tip:
        require_descendant(github, producer, sha, tip)
    build = successful_build(github, producer, sha)
    require(pinned is None or pinned.build == build, "Pinned build attempt changed.")

    def get(path):
        return github.get(f"repos/{repo}/{path}", "Cannot read producer release or run.")

    run = get(f"actions/runs/{build.run}")
    require(run["id"] == build.run and run["workflow_id"] == workflow_id and run["run_attempt"] == build.attempt
            and run["head_sha"] == sha and run["status"] == "completed" and run["conclusion"] == "success",
            "Wrong workflow or superseded build.")
    result = get(f"actions/runs/{build.run}/attempts/{build.attempt}/jobs?per_page=100")
    jobs = result["jobs"]
    require(result["total_count"] == len(jobs) == 4
            and {j["name"] for j in jobs} == {"check", "package", "eligible", "publish"}
            and all(j["run_id"] == build.run and j["run_attempt"] == build.attempt
                    and j["head_sha"] == sha and j["conclusion"] == "success"
                    and j["labels"] == ["ubuntu-24.04"] and j["runner_group_name"] == "GitHub Actions"
                    for j in jobs), "Missing successful GitHub-hosted jobs on this attempt.")

    pulls = get(f"commits/{sha}/pulls?per_page=100")
    merged = [p for p in pulls if p["merged_at"] and p["merge_commit_sha"] == sha
              and p["base"]["ref"] == "main" and p["base"]["repo"]["full_name"] == repo]
    require(len(pulls) < 100 and len(merged) == 1, "Cannot identify one merged pull request.")
    pr = merged[0]
    require(pr["user"]["login"] == "github-actions[bot]" and pr["head"]["repo"]["full_name"] == repo
            and pr["head"]["ref"].startswith("release-please--branches--main--components--"),
            "Expected a Release Please pull request.")
    file = get(f"contents/.release-please-manifest.json?ref={sha}")
    manifest = json.loads(base64.b64decode(file["content"]), object_pairs_hook=unique_object)
    tag = "v" + validate(r"[0-9]+\.[0-9]+\.[0-9]+", manifest["."], "Expected a stable version.")
    release = get("releases/latest" if pinned is None else f"releases/tags/{tag}")
    require(release["tag_name"] == tag and release["target_commitish"] == sha
            and release["author"]["login"] == "github-actions[bot]"
            and release["draft"] is False and release["prerelease"] is False,
            "Expected a published release at the manifest version.")
    ref = get(f"git/ref/tags/{tag}")["object"]
    require(ref["type"] == "commit" and ref["sha"] == sha, "Release tag moved.")
    return build


class Registry:
    def fetch(self, kind, ref):
        env = {key: os.environ[key] for key in ("HOME", "PATH", "DOCKER_CONFIG") if key in os.environ}
        args = ["manifest", "fetch", "--descriptor"] if kind == "descriptor" else [kind, "fetch", "--output", "-"]
        with TemporaryFile() as output:
            result = subprocess.run(
                ["prlimit", f"--fsize={MAX_BYTES}", "--", "oras", *args, ref],
                env=env, stdout=output, stderr=subprocess.DEVNULL, timeout=90,
            )
            require(result.returncode == 0, "Cannot fetch registry evidence.")
            output.seek(0)
            return output.read()


def content(registry, repo, digest, kind="blob"):
    validate(DIGEST, digest, "Invalid registry digest.")
    data = registry.fetch(kind, f"{repo}@{digest}")
    require(f"sha256:{hashlib.sha256(data).hexdigest()}" == digest, "Registry content digest mismatch.")
    return data


def evidence(registry, producer, build, key):
    tag = f"{producer.image}:evidence-{build.run}-{build.attempt}"
    layers = json.loads(registry.fetch("manifest", tag), object_pairs_hook=unique_object)["layers"]
    files = {layer["annotations"]["org.opencontainers.image.title"]: layer for layer in layers}
    require(len(layers) == 2 and set(files) == {"release.json", "release.sig"}, "Unexpected evidence files.")

    def read(name, limit):
        layer = files[name]
        require(0 < layer["size"] <= limit, "Invalid evidence size.")
        data = content(registry, producer.image, layer["digest"])
        require(len(data) == layer["size"], "Truncated evidence.")
        return data

    raw = read("release.json", MAX_BYTES)
    require(isinstance(key, Ed25519PublicKey), "Expected a pinned Ed25519 public key.")
    try:
        key.verify(read("release.sig", 64), raw)
    except InvalidSignature:
        raise Rejected("Invalid release signature.") from None
    return json.loads(raw, object_pairs_hook=unique_object)


def subjects(bundle, producer, build, chart, schema):
    provenance, inventory = bundle
    for statement, expected in zip(bundle, PREDICATES):
        require(statement["_type"] == "https://in-toto.io/Statement/v1"
                and statement["predicateType"] == expected, "Unexpected statement type.")

    image_subject, chart_subject = provenance["subject"]

    def digest(subject, expected):
        require(subject["name"] == expected and set(subject["digest"]) == {"sha256"}, "Unexpected subject.")
        return validate(DIGEST, f"sha256:{subject['digest']['sha256']}", "Invalid subject digest.")

    image = digest(image_subject, producer.image)
    package = digest(chart_subject, chart)
    require(image != package and inventory["subject"] == [image_subject], "Mismatched image or chart.")
    source = f"https://github.com/{producer.repo}"
    definition = provenance["predicate"]["buildDefinition"]
    details = provenance["predicate"]["runDetails"]
    require(definition["buildType"] == f"{source}/blob/{build.sha}/{producer.workflow_path}"
            and definition["externalParameters"] == {"repository": source, "ref": MAIN, "event": "push"}
            and definition["resolvedDependencies"] == [
                {"uri": f"git+{source}@{MAIN}", "digest": {"gitCommit": build.sha}}]
            and details["builder"]["id"] == f"{source}/{producer.workflow_path}@{MAIN}"
            and details["metadata"]["invocationId"] == build.uri(producer),
            "Provenance does not match the verified push attempt.")

    raw = schema.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == SCHEMA_SHA, "Unexpected SPDX schema.")
    sbom = inventory["predicate"]
    require(Draft7Validator(json.loads(raw)).is_valid(sbom) and sbom["spdxVersion"] == "SPDX-2.3"
            and sbom["SPDXID"] == "SPDXRef-DOCUMENT" and sbom.get("documentNamespace")
            and sbom.get("packages"), "Invalid SPDX 2.3 inventory.")
    return image, package


def verify(github, registry, producer, workflow_id, chart, key, schema):
    return _verify(github, registry, producer, workflow_id, chart, key, schema, None)


def verify_pinned(github, registry, producer, workflow_id, chart, key, schema, release):
    """Reverify an inspected pin, never select it as a new promotion candidate."""
    require(release is not None, "Missing release.")
    return _verify(github, registry, producer, workflow_id, chart, key, schema, release)


def _verify(github, registry, producer, workflow_id, chart, key, schema, pinned):
    build = released_build(github, producer, workflow_id, pinned=pinned)
    bundle = evidence(registry, producer, build, key)
    image, package = subjects(bundle, producer, build, chart, schema)
    require(pinned is None or image == pinned.digest, "Signed image differs from the release pin.")
    manifest = json.loads(content(registry, producer.image, image, "manifest"), object_pairs_hook=unique_object)
    require(manifest["mediaType"] == MANIFEST
            and manifest["config"]["mediaType"] == "application/vnd.oci.image.config.v1+json",
            "Expected a single OCI image manifest.")
    config = json.loads(content(registry, producer.image, manifest["config"]["digest"]), object_pairs_hook=unique_object)
    require(config["os"] == "linux" and config["architecture"] == "amd64", "Unsupported image platform.")
    raw = content(registry, chart, package, "manifest")
    helm = json.loads(raw, object_pairs_hook=unique_object)
    if "mediaType" not in helm:
        descriptor = json.loads(registry.fetch("descriptor", f"{chart}@{package}"), object_pairs_hook=unique_object)
        require(descriptor["digest"] == package and descriptor["size"] == len(raw)
                and descriptor["mediaType"] == MANIFEST, "Unexpected Helm chart descriptor.")
    require(helm.get("mediaType", MANIFEST) == MANIFEST and helm["schemaVersion"] == 2
            and helm["config"]["mediaType"] == "application/vnd.cncf.helm.config.v1+json"
            and isinstance(helm["layers"], list) and len(helm["layers"]) == 1
            and helm["layers"][0]["mediaType"] == "application/vnd.cncf.helm.chart.content.v1.tar+gzip",
            "Expected an OCI Helm chart.")
    require(released_build(github, producer, workflow_id, pinned=pinned) == build,
            "Producer changed during verification.")
    return {**asdict(build), "image": image, "chart": package}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("repo", "workflow", "image", "chart"):
        parser.add_argument(f"--{name}", required=True)
    parser.add_argument("--workflow-id", type=int, required=True)
    parser.add_argument("--key", type=Path, required=True)
    parser.add_argument("--schema", type=Path, required=True)
    args = parser.parse_args()
    try:
        producer = Producer(args.repo, args.workflow, args.image)
        validate(r"ghcr\.io/[a-z0-9_-]+/[a-z0-9][a-z0-9._/-]*", args.chart, "Invalid chart repository.")
        result = verify(GitHub(os.environ.get("PRODUCER_READ_TOKEN")), Registry(), producer,
                        args.workflow_id, args.chart, load_pem_public_key(args.key.read_bytes()), args.schema)
    except (Rejected, Skipped, OSError, ValueError, KeyError, IndexError, TypeError, RecursionError, subprocess.TimeoutExpired):
        sys.exit("No verified release. Check the producer run, tag, read grants and signed evidence.")
    print(json.dumps(result))


if __name__ == "__main__":
    main()
