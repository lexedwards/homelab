#!/usr/bin/env python3
"""Report one observed rollout; do not write Git or Kubernetes.

Run with python3 -I -B report-release.py, no arguments. Requires OpenSSL, the
system HTTPS trust store, the projected Kubernetes token/CA, and a mounted
GitHub App key. The release writer must admit only linux/amd64 image manifests,
not indexes. Run a single reporter at a time per repository and App.

Exit 0: a check was published/unchanged, or no check was warranted.
Exit 1: configuration, authorization, transport or publication failed.
Only fixed outcome text goes to stderr; stdout stays empty.

Check output.text holds schema-1 rollout evidence. Consumers must require a
fresh, conclusive observation: no exact release identity means no update.
"""

import base64
from dataclasses import asdict, dataclass, fields as dataclass_fields
from datetime import datetime, timezone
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


SAMPLE = "argo-cd-sample"
TRACKING = "argocd.argoproj.io/tracking-id"
REVISION = "deployment.kubernetes.io/revision"
TALOS_WORKERS = {
    "homelab.io/role": "worker",
    "homelab.node-restriction.kubernetes.io/secrets-ready": "true",
}
RELEASE_REF = "refs/heads/release-pins"
SERVICE_ACCOUNT = Path("/var/run/secrets/kubernetes.io/serviceaccount")
DIGEST = r"sha256:[0-9a-f]{64}"
SHA = r"[0-9a-f]{40}"
UID = r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}"
SEGMENT = r"[a-z0-9]+(?:[._-][a-z0-9]+)*"
REGISTRY_PATH = rf"{SEGMENT}(?:/{SEGMENT})+"
SECOND = r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
TIME = rf"{SECOND}(?:\.[0-9]{{1,9}})?Z"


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
    name: str = SAMPLE

    @property
    def check(self):
        return "talos-rollout" if self.name == "talos" else "argocd-sample-rollout"

    @property
    def selector(self):
        return "app.kubernetes.io/instance" if self.name == "talos" else "app.kubernetes.io/name"

    @property
    def container(self):
        return "talos" if self.name == "talos" else "pause"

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
        name = env.get("GITOPS_APPLICATION", SAMPLE)
        if name == "talos":
            values = json.loads(env["GITOPS_HELM_VALUES"])
            if not isinstance(values, dict) or set(values) - {"nodeSelector"} != {"databaseHost", "installationIds", "otlpEndpoint"}:
                raise ValueError
            if "nodeSelector" in values and values["nodeSelector"] != TALOS_WORKERS:
                raise ValueError
            endpoint = values["otlpEndpoint"]
            if not (matches(r"http://[a-z0-9.-]{1,253}:4318", endpoint)
                    and all(matches(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                            for label in endpoint.removeprefix("http://").removesuffix(":4318").split("."))):
                raise ValueError
            ids = values["installationIds"]
            if not (matches(r"[a-z0-9][a-z0-9.-]*", values["databaseHost"]) and isinstance(ids, list)
                    and ids and all(matches(r"[1-9][0-9]{0,17}", i) for i in ids) and len(set(ids)) == len(ids)):
                raise ValueError
            helm = {"releaseName": name, "valuesObject": values}
            pin = "talos-sentinel"
        elif name == SAMPLE:
            helm = {"valuesObject": {"imageRepository": image}}
            pin = SAMPLE
        else:
            raise ValueError
        helm["fileParameters"] = [{"name": "imageDigest", "path": f"$release/digests/{pin}.digest"}]
        sources = [
            {"repoURL": chart, "targetRevision": digest, "path": ".", "helm": helm},
            {"repoURL": f"https://github.com/{repo}.git", "targetRevision": RELEASE_REF, "ref": "release"},
        ]
        return cls(sources, digest, image, repo, int(app_id), int(installation_id), key_file, name)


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

    def human_output(self, name):
        success = self.conclusion == "success"
        subject = "Talos" if name == "talos" else "Sample"
        title = f"{subject} rollout is healthy" if success else f"{subject} rollout exceeded its progress deadline"
        reason = "Running manifest verified" if success else "ProgressDeadlineExceeded; intended manifest only"
        summary = (
            f"{reason}\n\n"
            f"- Application: `{name}` (`{self.application_uid}`)\n"
            f"- Release: `{self.release_sha}`\n"
            f"- Chart: `{self.chart_digest}`\n"
            f"- Image: `{self.image_digest}`\n"
            f"- Argo CD operation finished: `{self.operation_finished}`\n"
            f"- Deployment: `{self.deployment_uid}` generation `{self.generation}`\n"
            f"- ReplicaSet: `{self.replicaset_uid}`; Pod: `{self.pod_uid}`"
        )
        return {"title": title, "summary": summary}


@dataclass(frozen=True)
class ReleaseSnapshot:
    release_sha: str
    application_uid: str
    observation: Observation | None = None


def identity(obj, api_version, kind, namespace, name=None, *, typed_item=False):
    meta = obj["metadata"]
    supplied_type = (obj.get("apiVersion", api_version), obj.get("kind", kind)) if typed_item else (
        obj["apiVersion"], obj["kind"])
    require(supplied_type == (api_version, kind) and meta["namespace"] == namespace
            and matches(r"[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?", meta["name"])
            and (name is None or meta["name"] == name) and matches(UID, meta["uid"])
            and isinstance(meta["resourceVersion"], str) and meta["resourceVersion"]
            and not meta.get("deletionTimestamp"))
    return meta


def application_release(config, app):
    meta = identity(app, "argoproj.io/v1alpha1", "Application", "argocd", config.name)
    destination = {"server": "https://kubernetes.default.svc", "namespace": config.name}
    spec, status = app["spec"], app["status"]
    require(spec["project"] == config.name and spec["destination"] == destination and spec["sources"] == config.sources
            and not any(spec.get(field) for field in ("source", "sourceHydrator", "ignoreDifferences")))

    sync = status["sync"]
    revisions = sync["revisions"]
    require(sync["comparedTo"]["sources"] == config.sources
            and sync["comparedTo"]["destination"] == destination and not sync["comparedTo"].get("ignoreDifferences")
            and isinstance(revisions, list) and len(revisions) == 2 and revisions[0] == config.chart_digest
            and matches(SHA, revisions[1]))
    return ReleaseSnapshot(revisions[1], meta["uid"])


def application_target(config, app):
    status = app["status"]
    sync = status["sync"]
    revisions = sync["revisions"]
    require(sync["status"] == "Synced" and not app.get("operation") and not status.get("conditions"))
    health = status["health"]["status"]
    state = status["operationState"]
    phase = state["phase"]
    require((health, phase) in {("Healthy", "Succeeded"), ("Degraded", "Failed"), ("Degraded", "Succeeded")})
    started, finished = state["startedAt"], state["finishedAt"]
    require(matches(TIME, started) and matches(TIME, finished)
            and datetime.fromisoformat(started[:-1]) <= datetime.fromisoformat(finished[:-1]))

    request = state["operation"]
    operation = request["sync"]
    result = state["syncResult"]
    require(operation.get("sources", config.sources) == result["sources"] == config.sources
            and operation["revisions"] == result["revisions"] == revisions
            and not any(operation.get(field) for field in ("dryRun", "manifests", "source", "prune")))
    selected = operation.get("resources", [])
    require(isinstance(selected, list))
    if selected:
        deployment = {"group": "apps", "kind": "Deployment", "name": config.name}
        initiator = request["initiatedBy"]
        require(initiator["automated"] is True and not initiator.get("username")
                and operation.get("sources") == config.sources)
        normalized = [dict({"namespace": config.name, "group": ""}, **entry) for entry in selected]
        deployment["namespace"] = config.name
        service = {"namespace": "talos", "group": "", "kind": "Service", "name": "talos"}
        require(normalized == [deployment] or (config.name == "talos" and
                normalized in ([deployment, service], [service, deployment])))
    resources = result["resources"]
    if config.name == "talos" and len(selected) != 1:
        [service] = [r for r in resources if r["kind"] == "Service"]
        require(not service.get("group") and service["version"] == "v1" and service["name"] == "talos"
                and service["namespace"] == "talos" and service["status"] == "Synced"
                and service.get("syncPhase") == "Sync" and not service.get("hookType") and not service.get("images"))
        resources = [r for r in resources if r["kind"] != "Service"]
    [resource] = resources
    require(tuple(resource.get(key) for key in ("group", "version", "kind", "name", "namespace", "status"))
            == ("apps", "v1", "Deployment", config.name, config.name, "Synced")
            and resource.get("syncPhase") == "Sync" and not resource.get("hookType"))
    # Argo records the target object's images for a non-prune sync task.
    [image] = resource["images"]
    image_pattern = rf"{re.escape(config.image_repository)}@{DIGEST}"
    require(matches(image_pattern, image))
    return image, finished, health


def controller(meta, api_version, kind):
    [reference] = [ref for ref in meta["ownerReferences"] if ref.get("controller") is True]
    require((reference["apiVersion"], reference["kind"]) == (api_version, kind))
    return reference["uid"], reference["name"]


def talos_runtime(config, spec, container):
    require(spec["nodeSelector"] == {**TALOS_WORKERS, "kubernetes.io/arch": "amd64", "kubernetes.io/os": "linux"})
    require(spec["serviceAccountName"] == "talos-runtime" and spec["automountServiceAccountToken"] is False
            and not container.get("command") and not container.get("args") and not container.get("envFrom"))
    [port] = container["ports"]
    require(port["name"] == "http" and port["containerPort"] == 8080 and port.get("protocol", "TCP") == "TCP")
    probe = container["readinessProbe"]
    require(dict({"scheme": "HTTP"}, **probe["httpGet"]) == {"scheme": "HTTP", "path": "/readyz", "port": "http"}
            and probe["periodSeconds"] == 5 and probe["timeoutSeconds"] == 2 and probe["failureThreshold"] == 1
            and probe.get("successThreshold", 1) == 1 and not probe.get("initialDelaySeconds"))
    values = config.sources[0]["helm"]["valuesObject"]
    expected = {
        "TALOS_INSTALLATIONS": ",".join(values["installationIds"]),
        "TALOS_DATABASE_URL": f"postgres://talos@{values['databaseHost']}:5432/talos?sslrootcert=/run/talos/ca.pem",
        "TALOS_LISTEN": "0.0.0.0:8080",
        "TALOS_DATABASE_PASSWORD_FILE": "/run/talos/database-password",
        "TALOS_WEBHOOK_SECRET_FILE": "/run/talos/webhook-secret",
        "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": values["otlpEndpoint"] + "/v1/traces",
    }
    settings = [e for e in container["env"] if e["name"].startswith(("TALOS_", "OTEL_"))]
    require(len(settings) == len(expected) and {e["name"]: e["value"] for e in settings} == expected)
    require(container["volumeMounts"] == [{"name": "files", "mountPath": "/run/talos", "readOnly": True}]
            and spec["volumes"] == [{"name": "files", "csi": {"driver": "secrets-store.csi.k8s.io",
                "readOnly": True, "volumeAttributes": {"secretProviderClass": "talos-files"}}}])


def one_image(config, spec):
    [container] = spec["containers"]
    require(not spec.get("initContainers") and not spec.get("ephemeralContainers") and container["name"] == config.container)
    if config.name == "talos":
        talos_runtime(config, spec, container)
    return container["image"]


def generation(meta, status):
    value = meta["generation"]
    require(type(value) is int and 0 < value < 2**63 and count(status["observedGeneration"], value))
    return value


def items(document, version, kind):
    require(document["apiVersion"] == version and document["kind"] == kind
            and not document["metadata"].get("continue") and isinstance(document["items"], list))
    return document["items"]


def replica_counts(status, replicas, ready):
    return (count(status.get("replicas", 0), replicas) and count(status.get("terminatingReplicas", 0), 0)
            and all(count(status.get(key, 0), ready) for key in ("readyReplicas", "availableReplicas")))


def pod_matches(config, pod, labels, image, *, ready):
    if config.name == "talos":
        require(pod["metadata"]["labels"]["app.kubernetes.io/name"] == "talos")
    require(all(pod["metadata"]["labels"].get(key) == value for key, value in labels.items())
            and one_image(config, pod["spec"]) == image)
    status = pod["status"]
    [ready_condition] = [c["status"] for c in status["conditions"] if c["type"] == "Ready"]
    [container] = status["containerStatuses"]
    require(container["name"] == config.container and container["ready"] is ready
            and ready_condition == ("True" if ready else "False"))
    image_id = container.get("imageID", "")
    matches_manifest = image_id in (image, f"docker-pullable://{image}", f"containerd://{image}")
    state = container["state"]
    if ready:
        require(status["phase"] == "Running" and container["started"] is True and set(state) == {"running"}
                and matches(TIME, state["running"]["startedAt"]) and matches_manifest)
    else:
        [state_name] = state
        require(status["phase"] in ("Pending", "Running") and state_name in ("waiting", "running", "terminated")
                and isinstance(state[state_name], dict)
                and (matches_manifest or (image_id == "" and state_name == "waiting")))


def rollout(config, deployment, replicasets, pods, image, health):
    name = config.name
    deploy = identity(deployment, "apps/v1", "Deployment", name, name)
    status, spec = deployment["status"], deployment["spec"]
    current_generation = generation(deploy, status)
    annotations = deploy["annotations"]
    revision = annotations[REVISION]
    labels = {config.selector: name}
    failure = health == "Degraded"
    require(annotations[TRACKING] == f"{name}:apps/Deployment:{name}/{name}"
            and matches(r"[1-9][0-9]*", revision) and not spec.get("paused") and count(spec["replicas"], 1)
            and spec["selector"] == {"matchLabels": labels} and count(status.get("updatedReplicas"), 1)
            and one_image(config, spec["template"]["spec"]) == image)
    if failure:
        [progress] = [c for c in status["conditions"] if c["type"] == "Progressing"]
        require(progress["status"] == "False" and progress["reason"] == "ProgressDeadlineExceeded")

    active = {}
    target = None
    known = set()
    for rs in replicasets:
        meta = identity(rs, "apps/v1", "ReplicaSet", name, typed_item=True)
        key = (meta["uid"], meta["name"])
        require(meta["uid"] not in known and controller(meta, "apps/v1", "Deployment") == (deploy["uid"], name))
        known.add(meta["uid"])
        rs_spec, rs_status = rs["spec"], rs["status"]
        generation(meta, rs_status)
        rs_revision = meta["annotations"][REVISION]
        require(matches(r"[1-9][0-9]*", rs_revision) and int(rs_revision) <= int(revision))
        candidate = rs_revision == revision
        if not candidate and count(rs_spec["replicas"], 0):
            require(replica_counts(rs_status, 0, 0))
            continue

        rs_image = one_image(config, rs_spec["template"]["spec"])
        if candidate:
            require(target is None and rs_image == image)
            target = key
        else:
            repo = image.split("@", 1)[0]
            require(failure and rs_image != image and matches(rf"{re.escape(repo)}@{DIGEST}", rs_image))
        pod_hash = meta["labels"]["pod-template-hash"]
        require(matches(r"[a-z0-9]+", pod_hash))
        hashed_labels = dict(labels, **{"pod-template-hash": pod_hash})
        ready = not (candidate and failure)
        require(rs_spec["selector"] == {"matchLabels": hashed_labels}
                and count(rs_spec["replicas"], 1) and replica_counts(rs_status, 1, int(ready))
                and all(record[0] != hashed_labels for record in active.values()))
        active[key] = (hashed_labels, rs_image, ready)

    total = len(active)
    require(target is not None and 1 <= total <= (2 if failure else 1) and len(pods) == total
            and replica_counts(status, total, total - int(failure)))
    target_pod_uid = None
    seen_pods = set()
    for pod in pods:
        meta = identity(pod, "v1", "Pod", name, typed_item=True)
        require(meta["uid"] not in seen_pods)
        seen_pods.add(meta["uid"])
        key = controller(meta, "apps/v1", "ReplicaSet")
        hashed_labels, rs_image, ready = active.pop(key)
        pod_matches(config, pod, hashed_labels, rs_image, ready=ready)
        if key == target:
            target_pod_uid = meta["uid"]
    require(target_pod_uid is not None)
    return deploy["uid"], current_generation, target[0], target_pod_uid, "failure" if failure else "success"


def unchanged(kube, path, previous):
    try:
        current = kube("GET", path).get("metadata")
    except ResponseError as error:
        if error.status == 404:
            return False
        raise
    return isinstance(current, dict) and all(current.get(key) == previous[key] for key in ("uid", "resourceVersion"))


def talos_service(service):
    meta = identity(service, "v1", "Service", "talos", "talos")
    spec = service["spec"]
    [port] = spec["ports"]
    require(meta["annotations"][TRACKING] == "talos:/Service:talos/talos"
            and spec["type"] == "ClusterIP" and not spec.get("externalIPs") and spec["clusterIP"]
            and spec["clusterIP"] != "None" and not spec.get("publishNotReadyAddresses")
            and spec["selector"] == {"app.kubernetes.io/instance": "talos"}
            and port["name"] == "http" and port["port"] == 8080 and port["targetPort"] == "http"
            and port["protocol"] == "TCP")
    return meta


def observe(config, kube):
    release = None
    name = config.name
    app_path = f"/apis/argoproj.io/v1alpha1/namespaces/argocd/applications/{name}"
    apps = f"/apis/apps/v1/namespaces/{name}"
    deployment_path = f"{apps}/deployments/{name}"
    selector = "?" + urlencode({"labelSelector": f"{config.selector}={name}"})
    service_path = "/api/v1/namespaces/talos/services/talos"
    try:
        app = kube("GET", app_path)
        release = application_release(config, app)
        image, finished, health = application_target(config, app)
        if name == "talos":
            service = talos_service(kube("GET", service_path))
        deployment = kube("GET", deployment_path)
        replicasets = items(kube("GET", f"{apps}/replicasets{selector}"), "apps/v1", "ReplicaSetList")
        pods = items(kube("GET", f"/api/v1/namespaces/{name}/pods{selector}"), "v1", "PodList")
        workload = rollout(config, deployment, replicasets, pods, image, health)
        # Bracket the separate workload reads with checks for concurrent changes.
        try:
            latest = kube("GET", app_path)
            latest_release = application_release(config, latest)
        except ResponseError as error:
            if error.status != 404:
                raise
            return None
        except (EvidenceError, AttributeError, KeyError, TypeError, ValueError):
            return None
        if latest_release.release_sha != release.release_sha:
            return None
        if (latest_release.application_uid != release.application_uid
                or latest["metadata"]["resourceVersion"] != app["metadata"]["resourceVersion"]
                or not unchanged(kube, deployment_path, deployment["metadata"])
                or (name == "talos" and not unchanged(kube, service_path, service))):
            return latest_release
        observation = Observation(release.release_sha, config.chart_digest, image.split("@", 1)[1], finished,
                                  release.application_uid, *workload)
        return ReleaseSnapshot(release.release_sha, release.application_uid, observation)
    except ResponseError as error:
        if error.status != 404:
            raise
    except (EvidenceError, AttributeError, KeyError, TypeError, ValueError):
        pass
    return release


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
    return lambda method, path: https_json("kubernetes.default.svc.cluster.local", context, method, path, token)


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


def check_runs(config, github, token, release_sha):
    path = f"/repos/{config.github_repository}/commits/{release_sha}/check-runs"
    for page in range(1, 11):
        params = urlencode({"check_name": config.check, "app_id": config.app_id, "filter": "all", "per_page": 100, "page": page})
        runs = github("GET", f"{path}?{params}", token)["check_runs"]
        if not isinstance(runs, list) or len(runs) > 100:
            raise DependencyError
        for run in runs:
            if run["name"] != config.check or run.get("app") is None:
                continue
            app_id = run["app"]["id"]
            if type(app_id) is not int or app_id <= 0:
                raise DependencyError
            if app_id != config.app_id:
                continue
            if (run.get("head_sha") != release_sha or run.get("external_id") != f"{config.name}:{release_sha}"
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


def evidence_for(config, release, observation):
    if observation is not None:
        reason = "ProgressDeadlineExceeded" if observation.conclusion == "failure" else "RunningManifestVerified"
        values = asdict(observation)
    else:
        reason = "Inconclusive"
        values = dict.fromkeys(field.name for field in dataclass_fields(Observation))
        values.update(release_sha=release.release_sha, chart_digest=config.chart_digest,
                      application_uid=release.application_uid, conclusion="neutral")
    return dict(values, schema=1, application=config.name, image_repository=config.image_repository, reason=reason)


def utc_second(value):
    if matches(rf"{SECOND}Z", value):
        try:
            return datetime.fromisoformat(value[:-1]).replace(tzinfo=timezone.utc)
        except ValueError:
            pass
    return None


def prior_evidence(run, release_sha):
    try:
        value = json.loads(run["output"]["text"])
    except (KeyError, TypeError, ValueError):
        return {}
    if (isinstance(value, dict) and count(value.get("schema"), 1) and value.get("release_sha") == release_sha
            and run.get("status") == "completed" and value.get("conclusion") == run.get("conclusion")
            and value.get("conclusion") in ("success", "failure", "neutral") and utc_second(value.get("observed_at"))):
        return value
    return {}


def matching_evidence(prior, semantic):
    observed = utc_second(prior.get("observed_at"))
    previous = prior.get("previous_failure_at")
    prior_failure = utc_second(previous)
    return (observed is not None and "previous_failure_at" in prior
            and (previous is None or (prior_failure is not None and prior_failure < observed
                                      and semantic["conclusion"] == "failure"))
            and all(type(prior.get(key)) is type(value) and prior.get(key) == value for key, value in semantic.items()))


def publish(config, kube, github, token, release):
    existing = list(check_runs(config, github, token, release.release_sha))
    if len(existing) > 1:
        raise DependencyError
    old = existing[0] if existing else {}
    latest = observe(config, kube)
    if latest is None or latest.release_sha != release.release_sha:
        return "inconclusive"
    observation = latest.observation if latest == release else None

    semantic = evidence_for(config, latest, observation)
    prior = prior_evidence(old, release.release_sha)
    before = utc_second(prior.get("observed_at"))
    now = datetime.fromtimestamp(int(time.time()), timezone.utc)
    same = matching_evidence(prior, semantic)
    if observation is not None:
        if before is not None and now <= before and same:
            return observation.conclusion if now == before else "inconclusive"
        operation_finished = datetime.fromisoformat(observation.operation_finished[:-1]).replace(tzinfo=timezone.utc)
        if (before is not None and now <= before) or now < operation_finished:
            observation = None
            semantic = evidence_for(config, latest, observation)
            same = False
    if observation is None:
        if old.get("conclusion") not in ("success", "failure"):
            return "inconclusive"
        if before is not None:
            now = max(now, before)

    previous_failure = prior["observed_at"] if same and semantic["conclusion"] == "failure" else None
    evidence = dict(semantic, observed_at=now.isoformat(timespec="seconds").replace("+00:00", "Z"),
                    previous_failure_at=previous_failure)
    output = observation.human_output(config.name) if observation is not None else {
        "title": "Rollout could not be confirmed",
        "summary": "Current rollout evidence is inconclusive for this release.",
    }
    fields = {"name": config.check, "external_id": f"{config.name}:{release.release_sha}", "status": "completed",
              "conclusion": semantic["conclusion"],
              "output": dict(output, text=json.dumps(evidence, sort_keys=True, separators=(",", ":")))}
    path = f"/repos/{config.github_repository}/check-runs"
    if existing:
        result = github("PATCH", f"{path}/{old['id']}", token, fields)
    else:
        result = github("POST", path, token, dict(fields, head_sha=release.release_sha), expected=201)
    if (result.get("head_sha") != release.release_sha or not count(result["app"]["id"], config.app_id)
            or (existing and not count(result.get("id"), old["id"]))
            or not same_check(result, fields)):
        raise DependencyError
    return observation.conclusion if observation is not None else "inconclusive"


def run(config, kube, github, sign):
    release = observe(config, kube)
    if release is None:
        return "inconclusive"

    repo = config.github_repository.split("/")[1]
    permissions = {"checks": "write"}
    grant = github("POST", f"/app/installations/{config.installation_id}/access_tokens", sign(config),
                   {"repositories": [repo], "permissions": permissions}, expected=201)
    token = grant["token"]
    try:
        if (grant.get("permissions") not in (permissions, permissions | {"metadata": "read"})
                or [item["full_name"] for item in grant.get("repositories", [])] != [config.github_repository]):
            raise DependencyError
        return publish(config, kube, github, token, release)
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
