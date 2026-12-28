import argparse
import base64
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from time import monotonic


MAIN = "refs/heads/main"
RELEASE = "release-pins"
PIN = "digests/argo-cd-sample.digest"
REPOSITORY = r"[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+"
SHA = r"[0-9a-f]{40}"
DIGEST = r"sha256:[0-9a-f]{64}"
UID = r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}"
TIME = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
APPLICATION = "argo-cd-sample"
CHECK = "argocd-sample-rollout"
RESTORE = "Restore argo-cd-sample image"
FAILURE_WINDOW = timedelta(minutes=3)
SUBMIT_WINDOW = 15
HISTORY_LIMIT = 20
PREDICATES = ("https://slsa.dev/provenance/v1", "https://spdx.dev/Document/v2.3")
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
        if "recovery" in payload:
            return RecoveryPlan(**payload["recovery"])
        payload["build"] = Build(**payload["build"])
        return cls(**payload)


@dataclass(frozen=True)
class RecoveryPlan:
    release_head: str
    restore_head: str
    healthy_check_id: int
    failure_check_id: int
    failure_tuple: dict


@dataclass(frozen=True)
class Release:
    sha: str
    digest: str
    source: str
    build: Build | None
    parents: list
    signed: bool
    rejected_source: str | None

    def recovery_parent(self):
        require(self.signed and self.build is not None and len(self.parents) <= 1,
                "No signed, linear recovery history with verified build metadata; use manual recovery.")
        return self.parents[0] if self.parents else None


def utc_now():
    return datetime.now(timezone.utc)


def timestamp(value, *, fractions=False):
    suffix = r"(?:\.[0-9]{1,9})?" if fractions else ""
    validate(TIME + suffix + "Z", value, "Invalid rollout evidence timestamp.")
    return datetime.fromisoformat(value)


def unique_object(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "Duplicate fields in reporter evidence.")
    return result


@dataclass(frozen=True)
class RolloutCheck:
    id: int
    payload: dict

    @property
    def healthy(self):
        return self.payload["conclusion"] == "success"

    @property
    def failure_tuple(self):
        return {key: value for key, value in self.payload.items() if key not in ("observed_at", "previous_failure_at")}

    def require_fresh_failure(self):
        reason = "No two fresh, matching ProgressDeadlineExceeded observations; no automatic correction."
        require(not self.healthy and self.payload["previous_failure_at"] is not None, reason)
        observed = timestamp(self.payload["observed_at"])
        previous = timestamp(self.payload["previous_failure_at"])
        require(timedelta(0) <= utc_now() - observed <= FAILURE_WINDOW
                 and timedelta(0) < observed - previous <= FAILURE_WINDOW, reason)

    def confirms_fresh_success(self):
        return self.healthy and timedelta(0) <= utc_now() - timestamp(self.payload["observed_at"]) <= FAILURE_WINDOW


@dataclass(frozen=True)
class Reporter:
    app_id: int
    chart_digest: str
    application: str = APPLICATION

    def __post_init__(self):
        require(type(self.app_id) is int and 0 < self.app_id < 10**20, "Set the reviewed numeric reporter App ID.")
        validate(DIGEST, self.chart_digest, "Set the reviewed reporter chart digest.")
        require(self.application in (APPLICATION, "talos"), "Unsupported rollout application.")

    def check(self, github, target, producer, release):
        name = CHECK if self.application == APPLICATION else "talos-rollout"
        route = (f"repos/{target}/commits/{release.sha}/check-runs?check_name={name}"
                 f"&app_id={self.app_id}&filter=all&per_page=100")
        owned = []
        for page in range(1, 11):
            runs = github.get(f"{route}&page={page}", "Could not list the reporter Check Runs.")["check_runs"]
            require(isinstance(runs, list) and len(runs) <= 100, "Malformed reporter Check Run list.")
            for run in runs:
                app = run.get("app")
                if app is None:
                    continue
                require(isinstance(app, dict) and type(app.get("id")) is int, "Malformed Check Run App identity.")
                if app["id"] == self.app_id:
                    require(isinstance(run.get("name"), str), "Malformed owned reporter Check Run name.")
                    if run["name"] == name:
                        owned.append(run)
            if len(runs) < 100:
                break
        else:
            raise Rejected("Reporter Check Run pagination limit reached; investigate the release SHA.")
        require(len(owned) <= 1, "Duplicate owned reporter Check Runs; investigate the release SHA.")
        if not owned:
            return None
        run, = owned
        require(run.get("head_sha") == release.sha and run.get("external_id") == f"{self.application}:{release.sha}"
                 and run.get("status") == "completed" and type(run.get("id")) is int and run["id"] > 0
                 and run.get("conclusion") in ("success", "failure", "neutral"),
                 "Malformed owned reporter Check Run.")
        if run["conclusion"] == "neutral":
            return None
        text = run["output"]["text"]
        require(isinstance(text, str) and len(text) <= 16384, "Missing or oversized reporter evidence.")
        try:
            payload = json.loads(text, object_pairs_hook=unique_object)
        except (ValueError, RecursionError):
            raise Rejected("Malformed reporter evidence JSON.") from None
        identity = {
            "schema": 1, "application": self.application, "release_sha": release.sha, "chart_digest": self.chart_digest,
            "image_repository": producer.image, "image_digest": release.digest, "conclusion": run["conclusion"],
            "reason": "RunningManifestVerified" if run["conclusion"] == "success" else "ProgressDeadlineExceeded",
        }
        uids = ("application_uid", "deployment_uid", "replicaset_uid", "pod_uid")
        reason = "Reporter evidence does not match the reviewed chart, release and rollout schema."
        require(isinstance(payload, dict)
                and set(payload) == set(identity) | {*uids, "generation", "operation_finished", "observed_at", "previous_failure_at"}
                and type(payload["schema"]) is int and all(payload[key] == value for key, value in identity.items())
                and type(payload["generation"]) is int and 0 < payload["generation"] < 2**63, reason)
        for key in uids:
            validate(UID, payload[key], reason)
        finished = timestamp(payload["operation_finished"], fractions=True)
        observed = timestamp(payload["observed_at"])
        previous = payload["previous_failure_at"]
        require(finished <= observed <= utc_now(), "Reporter evidence has future or inconsistent timestamps.")
        if previous is not None:
            require(run["conclusion"] == "failure" and finished <= timestamp(previous) < observed,
                    "Invalid prior failure timestamp.")
        return RolloutCheck(run["id"], payload)


def command(args, reason, *, token=None, input=None, timeout=120):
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
        result = subprocess.run(args, input=input, env=env, capture_output=True, text=True, timeout=timeout)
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

    def conditional_commit(self, change, *, timeout=120):
        reason = "Could not confirm GitHub's conditional commit; no retry. Verify the release head before rerunning."
        result = json.loads(command(
            ["gh", "api", "--hostname", "github.com", "graphql", "--input", "-"],
            reason, token=self.token, input=json.dumps({"query": COMMIT, "variables": {"input": change}}), timeout=timeout,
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


def release_state(github, target, producer, head, *, pin=PIN, expected_message=None, restore=RESTORE):
    reason = "Unexpected release-pins commit, tree or digest file."
    base = f"repos/{target}/git"
    commit = github.get(f"{base}/commits/{head}", reason)
    require(commit["sha"] == head, reason)
    tree_sha = validate(SHA, commit["tree"]["sha"], reason)
    tree = github.get(f"{base}/trees/{tree_sha}?recursive=1", reason)
    layout = {(entry["path"], entry["mode"], entry["type"]) for entry in tree["tree"]}
    require(
        tree["sha"] == tree_sha and tree["truncated"] is False and len(tree["tree"]) == 2
        and layout == {("digests", "040000", "tree"), (pin, "100644", "blob")},
        reason,
    )
    entry = next(entry for entry in tree["tree"] if entry["path"] == pin)
    blob_sha = validate(SHA, entry["sha"], reason)
    blob = github.get(f"{base}/blobs/{blob_sha}", reason)
    require(blob["sha"] == blob_sha and blob["encoding"] == "base64", reason)
    data = base64.b64decode(blob["content"].replace("\n", ""), validate=True).decode("ascii")
    validate(DIGEST + "\n", data, reason)
    digest = data[:-1]

    message = commit["message"].rstrip("\n")
    require(expected_message is None or message == expected_message, "Unexpected release commit message.")
    trailers = message.split("\n\n")[-1].splitlines()
    expected = {
        "Source-Repository: ": producer.repo,
        "Source-Ref: ": MAIN,
        "Promoted-Image: ": f"{producer.image}@{digest}",
    }
    reason = "Missing or inconsistent release-pins source metadata."
    for key, value in expected.items():
        require([line for line in trailers if line.startswith(key)] == [f"{key}{value}"], reason)
    source, = [line.removeprefix("Source-SHA: ") for line in trailers if line.startswith("Source-SHA: ")]
    validate(SHA, source, reason)
    runs = [line.removeprefix("Source-Run: ") for line in trailers if line.startswith("Source-Run: ")]
    build = None
    if runs:
        require(len(runs) == 1, reason)
        run = re.fullmatch(rf"https://github\.com/{re.escape(producer.repo)}/actions/runs/([1-9][0-9]*)"
                           r"/attempts/([1-9][0-9]*)", runs[0])
        require(run is not None, reason)
        build = Build(source, *map(int, run.groups()))
    verification = commit.get("verification") or {}
    signed = verification.get("verified") is True and verification.get("reason") == "valid"
    require(isinstance(commit["parents"], list), reason)
    parents = [validate(SHA, item["sha"], reason) for item in commit["parents"]]
    rejected = None
    if message.splitlines()[0] == restore or any(line.startswith("Recovery-") for line in trailers):
        reason = "Unexpected correction metadata or parent; use manual recovery."
        for key in ("Failed-Release", "Rejected-Source", "Restored-Release"):
            values = [line.split(": ", 1)[1] for line in trailers if line.startswith(f"Recovery-{key}: ")]
            require(len(values) == 1, reason)
            value = validate(SHA, values[0], reason)
            if key == "Failed-Release":
                require(parents == [value], reason)
            elif key == "Rejected-Source":
                rejected = value
        require(message.splitlines()[0] == restore and build is not None and signed, reason)
    return Release(head, digest, source, build, parents, signed, rejected)


def require_descendant(github, producer, previous, candidate, *, rejected=False):
    if rejected:
        require(previous != candidate, "The rejected source cannot be promoted again.")
        reason = "This source SHA is not a descendant of the rejected source."
    else:
        require(previous != candidate, "This source SHA already promoted a different digest.")
        reason = "This source SHA is not a descendant of the promoted source."
    ancestry = github.get(
        f"repos/{producer.repo}/compare/{previous}...{candidate}",
        "Could not compare the release source fence and candidate source commits.",
    )
    require(ancestry["status"] == "ahead", reason)


def healthy_ancestor(github, target, producer, reporter, failed):
    parent = failed.recovery_parent()
    for _ in range(HISTORY_LIMIT):
        if not parent:
            break
        candidate = release_state(github, target, producer, parent)
        parent = candidate.recovery_parent()
        check = reporter.check(github, target, producer, candidate)
        if check is not None and check.healthy:
            require(candidate.digest != failed.digest, "The last healthy release has the failed digest; use manual recovery.")
            require_descendant(github, producer, candidate.source, failed.source)
            if candidate.rejected_source:
                require_descendant(github, producer, candidate.rejected_source, failed.source, rejected=True)
            return candidate, check.id
        require(candidate.rejected_source is None, "An earlier correction lacks a healthy Check Run; use manual recovery.")
    raise Rejected("No verified healthy ancestor in bounded release history; use manual recovery.")


def current_check(github, target, producer, reporter, release, recovery_enabled):
    if not recovery_enabled and release.rejected_source is None:
        return None
    require(reporter is not None, "Set reviewed reporter pins before verifying a release correction.")
    check = reporter.check(github, target, producer, release)
    if release.rejected_source is not None:
        require(check is not None and check.confirms_fresh_success(),
                "Correction is not confirmed healthy on its own SHA; use manual recovery if it failed.")
    require(check is not None, "No conclusive owned rollout Check Run for the current release; inspect the reporter.")
    return check


def verify_attestations(github, producer, build, digest):
    for predicate in PREDICATES:
        attestations = github.attestations(producer, build, f"{producer.image}@{digest}", predicate)
        for attestation in attestations:
            result = attestation["verificationResult"]
            certificate = result["signature"]["certificate"]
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


def verify(github, target, producer, checkout_sha, *, evidence=None, recovery_enabled=False):
    require_reviewed_main(github, target, checkout_sha)
    head = github.release_head(target)
    current = release_state(github, target, producer, head)
    check = current_check(github, target, producer, evidence, current, recovery_enabled)
    if check is not None and not check.healthy:
        check.require_fresh_failure()
        restore, check_id = healthy_ancestor(github, target, producer, evidence, current)
        return RecoveryPlan(head, restore.sha, check_id, check.id, check.failure_tuple)

    build = successful_build(github, producer, github.head(producer.repo, "main"))
    digest = validate(DIGEST, command([
        "docker", "buildx", "imagetools", "inspect", f"{producer.image}:sha-{build.sha}",
        "--format", "{{.Manifest.Digest}}",
    ], "Could not resolve the producer's GHCR discovery tag.").strip(), "Invalid GHCR digest.")
    if digest == current.digest:
        raise Skipped("This image digest is already pinned.")
    require_descendant(github, producer, current.source, build.sha)
    if current.rejected_source:
        require_descendant(github, producer, current.rejected_source, build.sha, rejected=True)
    media_type, os_name, architecture = command([
        "docker", "buildx", "imagetools", "inspect", f"{producer.image}@{digest}",
        "--format", '{{printf "%s\\n%s\\n%s" .Manifest.MediaType .Image.OS .Image.Architecture}}',
    ], "Could not inspect the pinned image manifest and platform.").splitlines()
    require(media_type in IMAGE_MANIFESTS and (os_name, architecture) == ("linux", "amd64"),
            "Expected a single linux/amd64 image manifest, not an index.")
    verify_attestations(github, producer, build, digest)
    return Plan(head, digest, build)


def pin_change(target, expected_head, producer, build, digest, headline, metadata=(), *, pin=PIN):
    return {
        "branch": {"repositoryNameWithOwner": target, "branchName": RELEASE},
        "expectedHeadOid": expected_head,
        "message": {
            "headline": headline,
            "body": "\n".join([
                f"Source-Repository: {producer.repo}",
                f"Source-Ref: {MAIN}",
                f"Source-SHA: {build.sha}",
                f"Source-Run: {build.uri(producer)}",
                f"Promoted-Image: {producer.image}@{digest}",
                *metadata,
            ]),
        },
        "fileChanges": {"additions": [{
            "path": pin, "contents": base64.b64encode(f"{digest}\n".encode()).decode(),
        }]},
    }


def write_recovery(reader, writer, target, producer, checkout_sha, reporter, current, plan):
    require(reporter is not None, "Set the reviewed reporter identity before attempting correction.")
    require(current.rejected_source is None, "A correction cannot be corrected automatically; use manual recovery.")
    restore, check_id = healthy_ancestor(reader, target, producer, reporter, current)
    require((restore.sha, check_id) == (plan.restore_head, plan.healthy_check_id),
            "Healthy predecessor evidence changed; no write.")

    require_reviewed_main(reader, target, checkout_sha)
    started = monotonic()
    failure = reporter.check(reader, target, producer, current)
    require(failure is not None and failure.id == plan.failure_check_id and failure.failure_tuple == plan.failure_tuple,
            "Current rollout check changed or disappeared; no write.")
    change = pin_change(target, current.sha, producer, restore.build, restore.digest, RESTORE, (
        f"Recovery-Failed-Release: {current.sha}",
        f"Recovery-Rejected-Source: {current.source}",
        f"Recovery-Restored-Release: {restore.sha}",
        f"Recovery-Reporter-App: {reporter.app_id}",
        f"Recovery-Failure-Check: {failure.id}",
        f"Recovery-Healthy-Check: {check_id}",
        f"Recovery-Failure-Evidence: {json.dumps(failure.payload, sort_keys=True, separators=(',', ':'))}",
    ))
    failure.require_fresh_failure()
    remaining = SUBMIT_WINDOW - (monotonic() - started)
    require(remaining > 0, "Final recovery check took too long; no write.")
    return writer.conditional_commit(change, timeout=remaining)


def write(reader, writer, target, producer, checkout_sha, plan, *, evidence=None, recovery_enabled=False):
    require_reviewed_main(reader, target, checkout_sha)
    require(reader.release_head(target) == plan.release_head, "Release head changed; no write.")
    current = release_state(reader, target, producer, plan.release_head)
    if isinstance(plan, RecoveryPlan):
        require(recovery_enabled, "Automatic recovery is not enabled.")
        return write_recovery(reader, writer, target, producer, checkout_sha, evidence, current, plan)
    try:
        current_build = successful_build(reader, producer, plan.build.sha)
    except Skipped:
        raise Rejected("The producer build changed before the write.") from None
    require(current_build == plan.build, "The producer build attempt changed before the write.")
    require(reader.head(producer.repo, "main") == plan.build.sha, "Producer main changed; no write.")
    if current.rejected_source:
        require_descendant(reader, producer, current.source, plan.build.sha)
        require_descendant(reader, producer, current.rejected_source, plan.build.sha, rejected=True)
    check = current_check(reader, target, producer, evidence, current, recovery_enabled)
    require(check is None or check.healthy, "The current rollout failed before the promotion write.")
    return writer.conditional_commit(pin_change(
        target, plan.release_head, producer, plan.build, plan.digest, "Promote argo-cd-sample image",
    ))


def operator_message(reason, *, error=False):
    print(reason, file=sys.stderr if error else sys.stdout)
    if os.environ.get("GITHUB_ACTIONS") == "true":
        level = "error" if error else "warning"
        print(f"::{level} title=Argo CD sample release::{reason}")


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
        recovery_enabled = os.environ.get("RECOVERY_ENABLED") == "true"
        reporter_id, chart = (os.environ.get(name, "") for name in ("REPORTER_APP_ID", "REPORTER_CHART_DIGEST"))
        evidence = None
        if recovery_enabled or reporter_id or chart:
            validate(r"[1-9][0-9]{0,19}", reporter_id, "Set the reviewed numeric reporter App ID.")
            evidence = Reporter(int(reporter_id), chart)
        reader = GitHub(os.environ["PROMOTION_READ_TOKEN"])
        checkout_sha = os.environ["GITHUB_SHA"]
        if args.phase == "verify":
            plan = verify(reader, target, producer, checkout_sha, evidence=evidence, recovery_enabled=recovery_enabled)
            payload = asdict(plan)
            if isinstance(plan, RecoveryPlan):
                payload = {"recovery": payload}
                print(f"Verified recovery from {plan.release_head} to the digest at {plan.restore_head}.")
            else:
                print(f"Verified {plan.digest} from source {plan.build.sha}.")
            args.plan.write_text(json.dumps(payload))
            with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                output.write("ready=true\n")
        else:
            plan = Plan.load(args.plan)
            oid = write(reader, GitHub(os.environ["PROMOTION_WRITE_TOKEN"]), target, producer, checkout_sha, plan,
                        evidence=evidence, recovery_enabled=recovery_enabled)
            if isinstance(plan, RecoveryPlan):
                operator_message(f"Correction {oid} restores the digest at {plan.restore_head}. "
                                 "Confirm the reporter's healthy Check Run on the correction SHA before the next promotion.")
            else:
                print(f"Promoted {plan.digest} in release commit {oid}.")
    except Skipped as error:
        print(f"No promotion: {error}")
    except (Rejected, KeyError, TypeError, ValueError, OSError, AttributeError, RecursionError) as error:
        reason = str(error) if isinstance(error, Rejected) else "Missing or malformed release data."
        operator_message(f"Release writer stopped: {reason} Inspect the release-pins tip and its reporter Check Runs "
                         "before rerunning; use manual recovery if the rollout or evidence remains ambiguous.", error=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
