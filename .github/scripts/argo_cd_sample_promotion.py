import argparse
import base64
from dataclasses import asdict, dataclass
import json
import os
from pathlib import Path
import re
import subprocess
import sys


MAIN = "refs/heads/main"
RELEASE = "release-pins"
PIN = "digests/argo-cd-sample.digest"
REPOSITORY = r"[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+"
SHA = r"[0-9a-f]{40}"
DIGEST = r"sha256:[0-9a-f]{64}"
PREDICATES = ("https://slsa.dev/provenance/v1", "https://spdx.dev/Document")
IMAGE_MANIFESTS = (
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
)
COMMIT = """
mutation($input: CreateCommitOnBranchInput!) {
  createCommitOnBranch(input: $input) { commit { oid } }
}
"""


class Rejected(Exception):
    pass


class Skipped(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Rejected(reason)


def validate(pattern, value, reason):
    require(isinstance(value, str) and re.fullmatch(pattern, value), reason)
    return value


@dataclass(frozen=True)
class Producer:
    repo: str
    workflow: str
    image: str

    def __post_init__(self):
        validate(REPOSITORY, self.repo, "Set the reviewed producer repository.")
        validate(r"[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\.ya?ml", self.workflow, "Set the reviewed producer workflow filename.")
        validate(r"ghcr\.io/[a-z0-9_-]+/[a-z0-9][a-z0-9._/-]*", self.image, "Set the reviewed GHCR image repository.")

    @property
    def workflow_path(self):
        return f".github/workflows/{self.workflow}"


@dataclass(frozen=True)
class Build:
    sha: str
    run: int
    attempt: int

    def __post_init__(self):
        validate(SHA, self.sha, "Invalid producer source SHA.")
        require(all(type(n) is int and n > 0 for n in (self.run, self.attempt)), "Invalid build run or attempt.")

    def uri(self, producer):
        return f"https://github.com/{producer.repo}/actions/runs/{self.run}/attempts/{self.attempt}"


@dataclass(frozen=True)
class Plan:
    release_head: str
    digest: str
    build: Build

    def __post_init__(self):
        validate(SHA, self.release_head, "Invalid expected release head.")
        validate(DIGEST, self.digest, "Invalid planned image digest.")

    @classmethod
    def load(cls, path):
        payload = json.loads(path.read_text())
        payload["build"] = Build(**payload["build"])
        return cls(**payload)


def command(args, reason, *, token=None, input=None):
    env = {
        key: value for key, value in os.environ.items()
        if key not in {
            "PROMOTION_READ_TOKEN", "PROMOTION_WRITE_TOKEN", "GH_TOKEN", "GITHUB_TOKEN",
            "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "GH_DEBUG",
        }
    }
    if token:
        env.update(GH_TOKEN=token, GH_PROMPT_DISABLED="1")
    try:
        result = subprocess.run(args, input=input, env=env, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        raise Rejected(reason) from None
    require(result.returncode == 0, reason)
    return result.stdout


class GitHub:
    def __init__(self, token):
        require(token, "Missing GitHub credential.")
        self.token = token

    def get(self, route, reason):
        return json.loads(command(["gh", "api", "--hostname", "github.com", route], reason, token=self.token))

    def head(self, repo, branch):
        reason = f"Missing or unexpected {repo} refs/heads/{branch}."
        ref = self.get(f"repos/{repo}/git/ref/heads/{branch}", reason)
        require(ref["ref"] == f"refs/heads/{branch}" and ref["object"]["type"] == "commit", reason)
        return validate(SHA, ref["object"]["sha"], reason)

    def release_head(self, target):
        reason = "Missing, unexpected or unprotected release-pins branch."
        branch = self.get(f"repos/{target}/branches/{RELEASE}", reason)
        require(branch["name"] == RELEASE and branch["protected"] is True, reason)
        return validate(SHA, branch["commit"]["sha"], reason)

    def attestations(self, producer, build, image, predicate):
        return json.loads(command([
            "gh", "attestation", "verify", f"oci://{image}",
            "--hostname", "github.com", "--repo", producer.repo,
            "--cert-identity", f"https://github.com/{producer.repo}/{producer.workflow_path}@{MAIN}",
            "--source-ref", MAIN, "--source-digest", build.sha,
            "--deny-self-hosted-runners", "--predicate-type", predicate, "--format", "json",
        ], f"Failed to verify {predicate} attestation.", token=self.token))

    def conditional_commit(self, change):
        reason = "GitHub refused the conditional commit; no retry. Verify the release head before rerunning."
        result = json.loads(command(
            ["gh", "api", "--hostname", "github.com", "graphql", "--input", "-"],
            reason, token=self.token, input=json.dumps({"query": COMMIT, "variables": {"input": change}}),
        ))
        require(not result.get("errors"), reason)
        return validate(SHA, result["data"]["createCommitOnBranch"]["commit"]["oid"], "Missing release commit OID.")


def successful_build(github, producer, source_sha):
    runs = github.get(
        f"repos/{producer.repo}/actions/workflows/{producer.workflow}/runs"
        f"?branch=main&event=push&head_sha={source_sha}&per_page=1",
        "Could not read the authoritative producer build.",
    )
    if runs["total_count"] == 0:
        raise Skipped("No push build for current producer main.")
    require(runs["total_count"] == 1, "More than one push build for current producer main.")
    run, = runs["workflow_runs"]
    require(
        run["head_sha"] == source_sha and run["head_branch"] == "main" and run["event"] == "push"
        and run["head_repository"]["full_name"] == run["repository"]["full_name"] == producer.repo
        and run["path"] in (producer.workflow_path, f"{producer.workflow_path}@{MAIN}"),
        "Unexpected producer build repository, workflow, event or source.",
    )
    if run["status"] != "completed":
        raise Skipped("The authoritative producer build is not complete.")
    require(run["conclusion"] == "success", "The authoritative producer build did not succeed.")
    return Build(source_sha, run["id"], run["run_attempt"])


def release_state(github, target, producer, head):
    reason = "Unexpected release-pins commit, tree or digest file."
    base = f"repos/{target}/git"
    commit = github.get(f"{base}/commits/{head}", reason)
    require(commit["sha"] == head, reason)
    tree_sha = validate(SHA, commit["tree"]["sha"], reason)
    tree = github.get(f"{base}/trees/{tree_sha}?recursive=1", reason)
    layout = {(entry["path"], entry["mode"], entry["type"]) for entry in tree["tree"]}
    require(
        tree["sha"] == tree_sha and tree["truncated"] is False and len(tree["tree"]) == 2
        and layout == {("digests", "040000", "tree"), (PIN, "100644", "blob")},
        reason,
    )
    entry = next(entry for entry in tree["tree"] if entry["path"] == PIN)
    blob_sha = validate(SHA, entry["sha"], reason)
    blob = github.get(f"{base}/blobs/{blob_sha}", reason)
    require(blob["sha"] == blob_sha and blob["encoding"] == "base64", reason)
    data = base64.b64decode(blob["content"].replace("\n", ""), validate=True).decode("ascii")
    validate(DIGEST + "\n", data, reason)
    digest = data[:-1]

    trailers = commit["message"].rstrip("\n").split("\n\n")[-1].splitlines()
    expected = {
        "Source-Repository: ": producer.repo,
        "Source-Ref: ": MAIN,
        "Promoted-Image: ": f"{producer.image}@{digest}",
    }
    reason = "Missing or inconsistent release-pins source metadata."
    for key, value in expected.items():
        require([line for line in trailers if line.startswith(key)] == [f"{key}{value}"], reason)
    source, = [line.removeprefix("Source-SHA: ") for line in trailers if line.startswith("Source-SHA: ")]
    return digest, validate(SHA, source, reason)


def verify_attestations(github, producer, build, digest):
    for predicate in PREDICATES:
        attestations = github.attestations(producer, build, f"{producer.image}@{digest}", predicate)
        for attestation in attestations:
            result = attestation["verificationResult"]
            certificate = result["signature"]["certificate"]["extensions"]
            if certificate.get("runInvocationURI") != build.uri(producer):
                continue
            statement = result["statement"]
            if statement["predicateType"] == predicate and any(
                item["name"] == producer.image and item["digest"].get("sha256") == digest[7:]
                for item in statement["subject"]
            ):
                break
        else:
            raise Rejected(f"No {predicate} attestation binds this GHCR image and digest to the successful build attempt.")


def require_reviewed_main(github, target, checkout_sha):
    validate(REPOSITORY, target, "Invalid release repository.")
    validate(SHA, checkout_sha, "Invalid verifier checkout SHA.")
    require(github.head(target, "main") == checkout_sha, "Reviewed verifier main changed; rerun on current main.")


def verify(github, target, producer, checkout_sha):
    require_reviewed_main(github, target, checkout_sha)
    build = successful_build(github, producer, github.head(producer.repo, "main"))
    head = github.release_head(target)
    current_digest, previous_sha = release_state(github, target, producer, head)
    digest = validate(DIGEST, command([
        "docker", "buildx", "imagetools", "inspect", f"{producer.image}:sha-{build.sha}",
        "--format", "{{.Manifest.Digest}}",
    ], "Could not resolve the producer's GHCR discovery tag.").strip(), "Invalid GHCR digest.")
    if digest == current_digest:
        raise Skipped("This image digest is already pinned.")
    require(previous_sha != build.sha, "This source SHA already promoted a different digest.")
    ancestry = github.get(
        f"repos/{producer.repo}/compare/{previous_sha}...{build.sha}",
        "Could not compare the promoted and candidate source commits.",
    )
    require(ancestry["status"] == "ahead", "This source SHA is not a descendant of the promoted source.")
    media_type, os_name, architecture = command([
        "docker", "buildx", "imagetools", "inspect", f"{producer.image}@{digest}",
        "--format", '{{printf "%s\\n%s\\n%s" .Manifest.MediaType .Image.OS .Image.Architecture}}',
    ], "Could not inspect the pinned image manifest and platform.").splitlines()
    require(media_type in IMAGE_MANIFESTS and (os_name, architecture) == ("linux", "amd64"),
            "Expected a single linux/amd64 image manifest, not an index.")
    verify_attestations(github, producer, build, digest)
    return Plan(head, digest, build)


def write(reader, writer, target, producer, checkout_sha, plan):
    require_reviewed_main(reader, target, checkout_sha)
    require(reader.release_head(target) == plan.release_head, "Release head changed; no write.")
    try:
        current_build = successful_build(reader, producer, plan.build.sha)
    except Skipped:
        raise Rejected("The producer build changed before the write.") from None
    require(current_build == plan.build, "The producer build attempt changed before the write.")
    require(reader.head(producer.repo, "main") == plan.build.sha, "Producer main changed; no write.")
    return writer.conditional_commit({
        "branch": {"repositoryNameWithOwner": target, "branchName": RELEASE},
        "expectedHeadOid": plan.release_head,
        "message": {
            "headline": "Promote argo-cd-sample image",
            "body": "\n".join([
                f"Source-Repository: {producer.repo}",
                f"Source-Ref: {MAIN}",
                f"Source-SHA: {plan.build.sha}",
                f"Source-Run: {plan.build.uri(producer)}",
                f"Promoted-Image: {producer.image}@{plan.digest}",
            ]),
        },
        "fileChanges": {"additions": [{
            "path": PIN, "contents": base64.b64encode(f"{plan.digest}\n".encode()).decode(),
        }]},
    })


def main():
    cli = argparse.ArgumentParser(description="Verify or write the argo-cd-sample release pin from reviewed main.")
    cli.add_argument("phase", choices=("verify", "write"))
    cli.add_argument("plan", type=Path, help="Same-job file for the validated promotion plan.")
    args = cli.parse_args()
    try:
        target = os.environ["PROMOTION_REPOSITORY"]
        require(
            os.environ.get("GITHUB_REPOSITORY") == target and os.environ.get("GITHUB_REF") == MAIN
            and os.environ.get("GITHUB_REF_PROTECTED") == "true"
            and os.environ.get("GITHUB_EVENT_NAME") in ("schedule", "workflow_dispatch")
            and os.environ.get("PROMOTION_ENABLED") == "true",
            "Promotion requires explicit activation and a run on protected main in the configured release repository.",
        )
        producer = Producer(*(os.environ[name] for name in ("PRODUCER_REPO", "PRODUCER_WORKFLOW", "PRODUCER_IMAGE")))
        reader = GitHub(os.environ["PROMOTION_READ_TOKEN"])
        checkout_sha = os.environ["GITHUB_SHA"]
        if args.phase == "verify":
            plan = verify(reader, target, producer, checkout_sha)
            args.plan.write_text(json.dumps(asdict(plan)))
            with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                output.write("ready=true\n")
            print(f"Verified {plan.digest} from source {plan.build.sha}.")
        else:
            plan = Plan.load(args.plan)
            oid = write(reader, GitHub(os.environ["PROMOTION_WRITE_TOKEN"]), target, producer, checkout_sha, plan)
            print(f"Promoted {plan.digest} in release commit {oid}.")
    except Skipped as error:
        print(f"No promotion: {error}")
    except Rejected as error:
        print(f"No promotion: {error}", file=sys.stderr)
        return 1
    except (KeyError, TypeError, ValueError, OSError, AttributeError):
        print("No promotion: missing or malformed promotion data.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
