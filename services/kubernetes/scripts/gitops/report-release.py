#!/usr/bin/env python3
"""Report the observed sample rollout once; do not write Git or Kubernetes.

Run with python3 -I -B report-release.py, no arguments. Requires OpenSSL, the
system HTTPS trust store, the projected Kubernetes token/CA, and a mounted
GitHub App key. The release writer must admit only linux/amd64 image manifests,
not indexes. Run a single reporter at a time per repository and App.

Exit 0: a conclusive check was published/unchanged, or no check was warranted.
Exit 1: configuration, authorization, transport or publication failed.
Only fixed outcome text goes to stderr; stdout stays empty.
"""

import base64
from dataclasses import dataclass
from datetime import datetime
import http.client
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import sys
import time
from urllib.parse import urlencode


NAME = "argo-cd-sample"
CHECK = "argocd-sample-rollout"
LABEL = "app.kubernetes.io/name"
TRACKING = "argocd.argoproj.io/tracking-id"
REVISION = "deployment.kubernetes.io/revision"
APP_PATH = f"/apis/argoproj.io/v1alpha1/namespaces/argocd/applications/{NAME}"
DEPLOYMENT_PATH = f"/apis/apps/v1/namespaces/{NAME}/deployments/{NAME}"
RS_PATH = f"/apis/apps/v1/namespaces/{NAME}/replicasets"
POD_PATH = f"/api/v1/namespaces/{NAME}/pods"
SELECTOR = "?" + urlencode({"labelSelector": f"{LABEL}={NAME}"})
DESTINATION = {"server": "https://kubernetes.default.svc", "namespace": NAME}
RELEASE_REF = "refs/heads/release-pins"
PIN_PATH = "$release/digests/argo-cd-sample.digest"
SERVICE_ACCOUNT = Path("/var/run/secrets/kubernetes.io/serviceaccount")
DIGEST = r"sha256:[0-9a-f]{64}"
SHA = r"[0-9a-f]{40}"
UID = r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}"
SEGMENT = r"[a-z0-9]+(?:[._-][a-z0-9]+)*"
REGISTRY_PATH = rf"{SEGMENT}(?:/{SEGMENT})+"
TIME = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?Z"


class EvidenceError(Exception):
    pass


class DependencyError(Exception):
    pass


class ResponseError(DependencyError):
    def __init__(self, status):
        self.status = status


def matches(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def require(valid):
    if not valid:
        raise EvidenceError


def count(value, expected):
    return type(value) is int and value == expected


@dataclass(frozen=True)
class Config:
    sources: list
    chart_digest: str
    image_repository: str
    github_repository: str
    app_id: int
    installation_id: int
    key_file: Path

    @classmethod
    def from_env(cls, env):
        chart = env["GITOPS_CHART_REPOSITORY"]
        digest = env["GITOPS_CHART_DIGEST"]
        image = env["GITOPS_IMAGE_REPOSITORY"]
        repo = env["GITOPS_GITHUB_REPOSITORY"]
        app_id = env["GITOPS_GITHUB_APP_ID"]
        installation_id = env["GITOPS_GITHUB_INSTALLATION_ID"]
        key_file = Path(env["GITOPS_GITHUB_APP_KEY_FILE"])
        if not (matches(rf"oci://ghcr\.io/{REGISTRY_PATH}", chart) and matches(DIGEST, digest)
                and matches(rf"[a-z0-9]+(?:[.-][a-z0-9]+)+/{REGISTRY_PATH}", image)
                and matches(rf"{SEGMENT}/{SEGMENT}", repo)
                and all(matches(r"[1-9][0-9]{0,19}", value) for value in (app_id, installation_id))
                and key_file.is_absolute()):
            raise ValueError
        sources = [
            {"repoURL": chart, "targetRevision": digest, "path": ".",
             "helm": {"fileParameters": [{"name": "imageDigest", "path": PIN_PATH}],
                      "valuesObject": {"imageRepository": image}}},
            {"repoURL": f"https://github.com/{repo}.git", "targetRevision": RELEASE_REF, "ref": "release"},
        ]
        return cls(sources, digest, image, repo, int(app_id), int(installation_id), key_file)


@dataclass(frozen=True)
class Observation:
    release_sha: str
    chart_digest: str
    image_digest: str
    operation_finished: str
    application_uid: str
    deployment_uid: str
    generation: int
    replicaset_uid: str
    pod_uid: str
    conclusion: str

    def check(self):
        success = self.conclusion == "success"
        title = "Sample rollout is healthy" if success else "Sample rollout exceeded its progress deadline"
        reason = "Running manifest verified" if success else "ProgressDeadlineExceeded; intended manifest only"
        summary = (
            f"{reason}\n\n"
            f"- Application: `{NAME}` (`{self.application_uid}`)\n"
            f"- Release: `{self.release_sha}`\n"
            f"- Chart: `{self.chart_digest}`\n"
            f"- Image: `{self.image_digest}`\n"
            f"- Argo CD operation finished: `{self.operation_finished}`\n"
            f"- Deployment: `{self.deployment_uid}` generation `{self.generation}`\n"
            f"- ReplicaSet: `{self.replicaset_uid}`; Pod: `{self.pod_uid}`"
        )
        return {"name": CHECK, "external_id": f"{NAME}:{self.release_sha}", "status": "completed",
                "conclusion": self.conclusion, "output": {"title": title, "summary": summary}}


def identity(obj, api_version, kind, namespace, name=None):
    meta = obj["metadata"]
    require(obj["apiVersion"] == api_version and obj["kind"] == kind and meta["namespace"] == namespace
            and matches(r"[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?", meta["name"])
            and (name is None or meta["name"] == name) and matches(UID, meta["uid"])
            and isinstance(meta["resourceVersion"], str) and meta["resourceVersion"]
            and not meta.get("deletionTimestamp"))
    return meta


def application_target(config, app):
    meta = identity(app, "argoproj.io/v1alpha1", "Application", "argocd", NAME)
    spec, status = app["spec"], app["status"]
    require(spec["project"] == NAME and spec["destination"] == DESTINATION and spec["sources"] == config.sources
            and not any(spec.get(field) for field in ("source", "sourceHydrator", "ignoreDifferences"))
            and not app.get("operation") and not status.get("conditions"))

    sync = status["sync"]
    revisions = sync["revisions"]
    require(sync["status"] == "Synced" and sync["comparedTo"]["sources"] == config.sources
            and sync["comparedTo"]["destination"] == DESTINATION and not sync["comparedTo"].get("ignoreDifferences")
            and isinstance(revisions, list) and len(revisions) == 2 and revisions[0] == config.chart_digest
            and matches(SHA, revisions[1]))
    health = status["health"]["status"]
    state = status["operationState"]
    phase = state["phase"]
    require((health, phase) in {("Healthy", "Succeeded"), ("Degraded", "Failed"), ("Degraded", "Succeeded")})
    started, finished = state["startedAt"], state["finishedAt"]
    require(matches(TIME, started) and matches(TIME, finished)
            and datetime.fromisoformat(started[:-1]) <= datetime.fromisoformat(finished[:-1]))

    operation = state["operation"]["sync"]
    result = state["syncResult"]
    require(operation.get("sources", config.sources) == result["sources"] == config.sources
            and operation["revisions"] == result["revisions"] == revisions
            and not any(operation.get(field) for field in ("dryRun", "manifests", "source", "resources", "prune")))
    [resource] = result["resources"]
    require(tuple(resource.get(key) for key in ("group", "version", "kind", "name", "namespace", "status"))
            == ("apps", "v1", "Deployment", NAME, NAME, "Synced")
            and resource.get("syncPhase") == "Sync" and not resource.get("hookType"))
    # Argo records the target object's images for a non-prune sync task.
    [image] = resource["images"]
    image_pattern = rf"{re.escape(config.image_repository)}@{DIGEST}"
    require(matches(image_pattern, image))
    return meta, revisions[1], image, finished, health


def owner(meta, api_version, kind, expected):
    actual = [ref for ref in meta["ownerReferences"] if ref.get("controller") is True]
    require(len(actual) == 1 and tuple(actual[0].get(key) for key in ("apiVersion", "kind", "name", "uid"))
            == (api_version, kind, expected["name"], expected["uid"]))


def one_image(spec, image):
    [container] = spec["containers"]
    require(not spec.get("initContainers") and not spec.get("ephemeralContainers")
            and container["name"] == "pause" and container["image"] == image)


def generation(meta, status):
    value = meta["generation"]
    require(type(value) is int and 0 < value < 2**63 and count(status["observedGeneration"], value))
    return value


def items(document, version, kind):
    require(document["apiVersion"] == version and document["kind"] == kind
            and not document["metadata"].get("continue") and isinstance(document["items"], list))
    return document["items"]


def rollout(deployment, replicasets, pods, image, health):
    deploy = identity(deployment, "apps/v1", "Deployment", NAME, NAME)
    status, spec = deployment["status"], deployment["spec"]
    current_generation = generation(deploy, status)
    annotations = deploy["annotations"]
    revision = annotations[REVISION]
    labels = {LABEL: NAME}
    require(annotations[TRACKING] == f"{NAME}:apps/Deployment:{NAME}/{NAME}"
            and matches(r"[1-9][0-9]*", revision) and not spec.get("paused") and count(spec["replicas"], 1)
            and spec["selector"] == {"matchLabels": labels} and count(status.get("updatedReplicas"), 1)
            and count(status.get("replicas"), 1))
    one_image(spec["template"]["spec"], image)

    current_sets = []
    for rs in replicasets:
        meta = identity(rs, "apps/v1", "ReplicaSet", NAME)
        owner(meta, "apps/v1", "Deployment", deploy)
        rs_status = rs["status"]
        generation(meta, rs_status)
        if meta.get("annotations", {}).get(REVISION) == revision:
            current_sets.append((meta, rs))
        else:
            require(count(rs["spec"]["replicas"], 0) and all(count(rs_status.get(key, 0), 0)
                    for key in ("replicas", "readyReplicas", "availableReplicas", "terminatingReplicas")))

    [(rs_meta, current)] = current_sets
    rs_spec, rs_status = current["spec"], current["status"]
    pod_hash = rs_meta["labels"]["pod-template-hash"]
    require(matches(r"[a-z0-9]+", pod_hash))
    hashed_labels = dict(labels, **{"pod-template-hash": pod_hash})
    require(rs_spec["selector"] == {"matchLabels": hashed_labels}
            and count(rs_spec["replicas"], 1) and count(rs_status.get("replicas"), 1)
            and count(status.get("terminatingReplicas", 0), 0) and count(rs_status.get("terminatingReplicas", 0), 0))
    one_image(rs_spec["template"]["spec"], image)

    [pod] = pods
    pod_meta = identity(pod, "v1", "Pod", NAME)
    owner(pod_meta, "apps/v1", "ReplicaSet", rs_meta)
    require(all(pod_meta["labels"].get(key) == value for key, value in hashed_labels.items()))
    one_image(pod["spec"], image)
    pod_status = pod["status"]
    [ready_condition] = [c["status"] for c in pod_status["conditions"] if c["type"] == "Ready"]
    [container] = pod_status["containerStatuses"]
    require(container["name"] == "pause")
    image_id = container.get("imageID", "")
    matches_manifest = image_id in (image, f"docker-pullable://{image}", f"containerd://{image}")
    if health == "Healthy":
        state = container["state"]
        require(pod_status["phase"] == "Running" and ready_condition == "True" and container["ready"] is True
                and container["started"] is True and set(state) == {"running"}
                and matches(TIME, state["running"]["startedAt"]) and matches_manifest
                and all(count(s.get(key), 1) for s in (status, rs_status) for key in ("readyReplicas", "availableReplicas")))
        conclusion = "success"
    else:
        [progress] = [c for c in status["conditions"] if c["type"] == "Progressing"]
        require(progress["status"] == "False" and progress["reason"] == "ProgressDeadlineExceeded"
                and pod_status["phase"] in ("Pending", "Running") and ready_condition == "False"
                and container["ready"] is False and (image_id == "" or matches_manifest)
                and all(count(s.get(key, 0), 0) for s in (status, rs_status) for key in ("readyReplicas", "availableReplicas")))
        conclusion = "failure"
    return deploy["uid"], current_generation, rs_meta["uid"], pod_meta["uid"], conclusion


def observe(config, kube):
    try:
        app_meta, sha, image, finished, health = application_target(config, kube("GET", APP_PATH))
        deployment = kube("GET", DEPLOYMENT_PATH)
        replicasets = items(kube("GET", RS_PATH + SELECTOR), "apps/v1", "ReplicaSetList")
        pods = items(kube("GET", POD_PATH + SELECTOR), "v1", "PodList")
        workload = rollout(deployment, replicasets, pods, image, health)
        # Bracket the separate workload reads with checks for concurrent changes.
        for path, previous in ((DEPLOYMENT_PATH, deployment["metadata"]), (APP_PATH, app_meta)):
            current = kube("GET", path)["metadata"]
            require(all(current.get(key) == previous[key] for key in ("uid", "resourceVersion")))
        return Observation(sha, config.chart_digest, image.split("@", 1)[1], finished, app_meta["uid"], *workload)
    except ResponseError as error:
        if error.status != 404:
            raise
    except (EvidenceError, AttributeError, KeyError, TypeError, ValueError):
        pass
    return None


def https_json(host, context, method, path, token, body=None, expected=200):
    if not matches(r"[A-Za-z0-9_.-]+", token):
        raise DependencyError
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json", "User-Agent": "homelab-rollout-reporter"}
    if host == "api.github.com":
        headers.update({"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"})
    if body is not None:
        headers["Content-Type"] = "application/json"
        body = json.dumps(body).encode()
    connection = http.client.HTTPSConnection(host, context=context, timeout=10)
    try:
        connection.request(method, path, body=body, headers=headers)
        response = connection.getresponse()
        if response.status != expected:
            raise ResponseError(response.status)
        if expected == 204:
            return None
        limit = 2 * 1024 * 1024
        data = response.read(limit + 1)
        if len(data) > limit:
            raise DependencyError
        value = json.loads(data)
        if not isinstance(value, dict):
            raise DependencyError
        return value
    except (OSError, http.client.HTTPException, ValueError) as error:
        raise DependencyError from error
    finally:
        connection.close()


def kubernetes_client():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.load_verify_locations(cafile=str(SERVICE_ACCOUNT / "ca.crt"))
    token = (SERVICE_ACCOUNT / "token").read_text().strip()
    return lambda method, path: https_json("kubernetes.default.svc", context, method, path, token)


def github_client():
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.load_default_certs()
    return lambda method, path, token, body=None, expected=200: https_json(
        "api.github.com", context, method, path, token, body, expected)


def app_jwt(config):
    def encode(value):
        return base64.urlsafe_b64encode(value).rstrip(b"=")

    now = int(time.time())
    claims = {"iss": str(config.app_id), "iat": now - 60, "exp": now + 300}
    message = encode(b'{"alg":"RS256","typ":"JWT"}') + b"." + encode(json.dumps(claims).encode())
    signature = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", str(config.key_file), "-passin", "pass:"],
        input=message, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=10,
    ).stdout
    return (message + b"." + encode(signature)).decode("ascii")


def check_runs(config, github, token, observation):
    path = f"/repos/{config.github_repository}/commits/{observation.release_sha}/check-runs"
    for page in range(1, 11):
        params = urlencode({"check_name": CHECK, "app_id": config.app_id, "filter": "all", "per_page": 100, "page": page})
        runs = github("GET", f"{path}?{params}", token)["check_runs"]
        if not isinstance(runs, list) or len(runs) > 100:
            raise DependencyError
        for run in runs:
            if run["name"] == CHECK and (run.get("app") or {}).get("id") == config.app_id:
                if (run.get("head_sha") != observation.release_sha
                        or run.get("external_id") != f"{NAME}:{observation.release_sha}"
                        or type(run.get("id")) is not int or run["id"] <= 0):
                    raise DependencyError
                yield run
        if len(runs) < 100:
            return
    raise DependencyError


def same_check(run, fields):
    output = run.get("output") or {}
    return all(run.get(key) == value for key, value in fields.items() if key != "output") and all(
        output.get(key) == value for key, value in fields["output"].items())


def publish(config, kube, github, token, observation):
    existing = list(check_runs(config, github, token, observation))
    if len(existing) > 1:
        raise DependencyError
    fields = observation.check()
    if existing and same_check(existing[0], fields):
        return observation.conclusion
    if observe(config, kube) != observation:
        return "inconclusive"

    path = f"/repos/{config.github_repository}/check-runs"
    if existing:
        result = github("PATCH", f"{path}/{existing[0]['id']}", token, fields)
    else:
        result = github("POST", path, token, dict(fields, head_sha=observation.release_sha), expected=201)
    if (result.get("head_sha") != observation.release_sha or result["app"]["id"] != config.app_id
            or not same_check(result, fields)):
        raise DependencyError
    return observation.conclusion


def run(config, kube, github, sign):
    observation = observe(config, kube)
    if observation is None:
        return "inconclusive"

    repo = config.github_repository.split("/")[1]
    token = github("POST", f"/app/installations/{config.installation_id}/access_tokens", sign(config),
                   {"repositories": [repo], "permissions": {"checks": "write"}}, expected=201)["token"]
    try:
        return publish(config, kube, github, token, observation)
    finally:
        github("DELETE", "/installation/token", token, expected=204)


def main(argv):
    try:
        if argv:
            raise ValueError
        config = Config.from_env(os.environ)
    except (KeyError, ValueError):
        print("reporter: invalid configuration or arguments", file=sys.stderr)
        return 1
    try:
        outcome = run(config, kubernetes_client(), github_client(), app_jwt)
    except (DependencyError, OSError, subprocess.SubprocessError, KeyError, ValueError, AttributeError, TypeError):
        print("reporter: dependency or publication failed", file=sys.stderr)
        return 1
    print(f"reporter: {outcome}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
