import copy
from contextlib import redirect_stderr, redirect_stdout
import importlib.util
import io
from pathlib import Path
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("report_release", Path(__file__).with_name("report-release.py"))
reporter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reporter)

NAME = "argo-cd-sample"
RELEASE_SHA = "a" * 40
CHART_DIGEST = "sha256:" + "b" * 64
IMAGE_DIGEST = "sha256:" + "c" * 64
IMAGE_REPO = "ghcr.io/example/sample-image"
IMAGE = f"{IMAGE_REPO}@{IMAGE_DIGEST}"
CHART_URL = "oci://ghcr.io/example/sample-chart"
RELEASE_REF = "refs/heads/release-pins"
REPO = "example/homelab"
CHECK = "argocd-sample-rollout"
EXTERNAL_ID = f"argo-cd-sample:{RELEASE_SHA}"
APP_PATH = "/apis/argoproj.io/v1alpha1/namespaces/argocd/applications/argo-cd-sample"
DEPLOYMENT_PATH = "/apis/apps/v1/namespaces/argo-cd-sample/deployments/argo-cd-sample"
RS_PATH = "/apis/apps/v1/namespaces/argo-cd-sample/replicasets?labelSelector=app.kubernetes.io%2Fname%3Dargo-cd-sample"
POD_PATH = "/api/v1/namespaces/argo-cd-sample/pods?labelSelector=app.kubernetes.io%2Fname%3Dargo-cd-sample"
RUNS_PATH = f"/repos/{REPO}/check-runs"
ENV = {
    "GITOPS_CHART_REPOSITORY": CHART_URL,
    "GITOPS_CHART_DIGEST": CHART_DIGEST,
    "GITOPS_IMAGE_REPOSITORY": IMAGE_REPO,
    "GITOPS_GITHUB_REPOSITORY": REPO,
    "GITOPS_GITHUB_APP_ID": "123",
    "GITOPS_GITHUB_INSTALLATION_ID": "456",
    "GITOPS_GITHUB_APP_KEY_FILE": "/mounted/reporter.pem",
}
UIDS = (
    "aaaa0000-0000-0000-0000-000000000001",
    "aaaa0000-0000-0000-0000-000000000002",
    "aaaa0000-0000-0000-0000-000000000003",
    "aaaa0000-0000-0000-0000-000000000004",
)


def metadata(name, uid, namespace=NAME, **extra):
    return dict(name=name, namespace=namespace, uid=uid, resourceVersion="97", **extra)


def owned(kind, api_version, name, uid):
    return [{"kind": kind, "apiVersion": api_version, "name": name, "uid": uid, "controller": True}]


def cluster():
    source = {
        "repoURL": CHART_URL,
        "targetRevision": CHART_DIGEST,
        "path": ".",
        "helm": {
            "fileParameters": [{"name": "imageDigest", "path": "$release/digests/argo-cd-sample.digest"}],
            "valuesObject": {"imageRepository": IMAGE_REPO},
        },
    }
    git = {"repoURL": f"https://github.com/{REPO}.git", "targetRevision": RELEASE_REF, "ref": "release"}
    destination = {"server": "https://kubernetes.default.svc", "namespace": NAME}
    sources = [source, git]
    revisions = [CHART_DIGEST, RELEASE_SHA]
    resource = dict(group="apps", version="v1", kind="Deployment", name=NAME, namespace=NAME, status="Synced")
    app = {
        "apiVersion": "argoproj.io/v1alpha1",
        "kind": "Application",
        "metadata": metadata(NAME, UIDS[0], "argocd"),
        "spec": {"destination": destination, "project": NAME, "sources": sources},
        "status": {
            "health": {"status": "Healthy"},
            "sync": {"status": "Synced", "revisions": list(revisions), "comparedTo": {
                "sources": copy.deepcopy(sources), "destination": dict(destination),
            }},
            "operationState": {
                "phase": "Succeeded",
                "startedAt": "2026-12-27T10:00:00Z",
                "finishedAt": "2026-12-27T10:02:00Z",
                "operation": {"initiatedBy": {"username": "operator"}, "sync": {"revisions": list(revisions)}},
                "syncResult": {
                    "revisions": list(revisions), "sources": copy.deepcopy(sources),
                    "resources": [dict(resource, images=[IMAGE], hookPhase="Running", syncPhase="Sync")],
                },
            },
        },
    }
    labels = {"app.kubernetes.io/name": NAME}
    hashed_labels = dict(labels, **{"pod-template-hash": "5b8ccfcb7b"})
    revision = {"deployment.kubernetes.io/revision": "4"}
    containers = [{"name": "pause", "image": IMAGE}]
    ready = dict(replicas=1, readyReplicas=1, availableReplicas=1)
    deployment = {
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": metadata(NAME, UIDS[1], generation=7, annotations=dict(revision, **{
            "argocd.argoproj.io/tracking-id": "argo-cd-sample:apps/Deployment:argo-cd-sample/argo-cd-sample",
        })),
        "spec": {"replicas": 1, "selector": {"matchLabels": labels}, "template": {
            "metadata": {"labels": labels}, "spec": {"containers": containers},
        }},
        "status": dict(ready, observedGeneration=7, updatedReplicas=1),
    }
    rs_name = f"{NAME}-5b8ccfcb7b"
    rs = {
        "apiVersion": "apps/v1",
        "kind": "ReplicaSet",
        "metadata": metadata(rs_name, UIDS[2], labels=hashed_labels, generation=3, annotations=dict(revision),
                             ownerReferences=owned("Deployment", "apps/v1", NAME, UIDS[1])),
        "spec": {"replicas": 1, "selector": {"matchLabels": hashed_labels}, "template": {
            "metadata": {"labels": hashed_labels}, "spec": {"containers": copy.deepcopy(containers)},
        }},
        "status": dict(ready, observedGeneration=3),
    }
    pod = {
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": metadata(f"{rs_name}-abcde", UIDS[3], labels=dict(hashed_labels),
                             ownerReferences=owned("ReplicaSet", "apps/v1", rs_name, UIDS[2])),
        "spec": {"containers": copy.deepcopy(containers), "nodeName": "private-node"},
        "status": {"phase": "Running", "conditions": [{"type": "Ready", "status": "True"}],
                   "containerStatuses": [{"name": "pause", "ready": True, "started": True,
                                          "state": {"running": {"startedAt": "2026-12-27T10:01:30Z"}},
                                          "imageID": f"docker-pullable://{IMAGE}"}]},
    }
    return {
        APP_PATH: app,
        DEPLOYMENT_PATH: deployment,
        RS_PATH: {"apiVersion": "apps/v1", "kind": "ReplicaSetList", "metadata": {}, "items": [rs]},
        POD_PATH: {"apiVersion": "v1", "kind": "PodList", "metadata": {}, "items": [pod]},
    }


class Kubernetes:
    def __init__(self):
        self.objects = cluster()
        self.requests = []

    def __call__(self, method, path):
        self.requests.append((method, path))
        document = self.objects[path]
        if isinstance(document, Exception):
            raise document
        return copy.deepcopy(document)


class GitHub:
    def __init__(self):
        self.runs = []
        self.requests = []
        self.tokens = []

    def __call__(self, method, path, token, body=None, expected=200):
        self.requests.append((method, path, body))
        self.tokens.append(token)
        if path == "/app/installations/456/access_tokens":
            return {"token": "secret-installation-token"}
        if path == "/installation/token":
            return None
        if path.startswith(f"/repos/{REPO}/commits/{RELEASE_SHA}/check-runs?"):
            return {"check_runs": copy.deepcopy(self.runs)}
        if method == "POST" and path == RUNS_PATH:
            run = dict(body, app={"id": 123}, id=987)
            self.runs.append(run)
            return copy.deepcopy(run)
        if method == "PATCH" and path == f"{RUNS_PATH}/987":
            self.runs[0].update(body)
            return copy.deepcopy(self.runs[0])
        raise AssertionError((method, path))


class ReporterTest(unittest.TestCase):
    def setUp(self):
        self.config = reporter.Config.from_env(ENV)
        self.kube = Kubernetes()
        self.github = GitHub()
        self.app = self.kube.objects[APP_PATH]
        self.deployment = self.kube.objects[DEPLOYMENT_PATH]
        self.sets = self.kube.objects[RS_PATH]["items"]
        self.pods = self.kube.objects[POD_PATH]["items"]

    def run_report(self):
        return reporter.run(self.config, self.kube, self.github, lambda _: "secret-app-jwt")

    def test_healthy_rollout_publishes_the_exact_commit_using_only_scoped_checks(self):
        self.assertEqual("success", self.run_report())
        [run] = self.github.runs
        self.assertEqual((RELEASE_SHA, CHECK, EXTERNAL_ID, "completed", "success"),
                         tuple(run[key] for key in ("head_sha", "name", "external_id", "status", "conclusion")))
        self.assertIn(CHART_DIGEST, run["output"]["summary"])
        self.assertIn(IMAGE_DIGEST, run["output"]["summary"])
        self.assertIn(UIDS[1], run["output"]["summary"])
        self.assertIn("7", run["output"]["summary"])
        self.assertEqual({"repositories": ["homelab"], "permissions": {"checks": "write"}},
                         self.github.requests[0][2])
        self.assertEqual(("DELETE", "/installation/token", None), self.github.requests[-1])
        self.assertNotIn("private-node", repr(run))
        self.assertTrue(set(self.kube.requests) <= {("GET", path) for path in cluster()})

    def test_typed_lists_supply_missing_item_type_metadata(self):
        for item in (self.sets[0], self.pods[0]):
            del item["apiVersion"], item["kind"]
        self.assertEqual("success", self.run_report())

    def test_typed_lists_reject_contradictory_item_type_metadata(self):
        del self.sets[0]["kind"]
        self.pods[0]["kind"] = "Service"
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual([], self.github.requests)

    def test_kubernetes_tls_uses_the_policy_allowed_fqdn(self):
        with patch.object(reporter.ssl, "SSLContext") as tls, patch.object(reporter, "https_json") as request, \
                patch.object(Path, "read_text", return_value="projected-token\n"):
            reporter.kubernetes_client()("GET", APP_PATH)
            tls.assert_called_once_with(reporter.ssl.PROTOCOL_TLS_CLIENT)
            tls.return_value.load_verify_locations.assert_called_once_with(
                cafile="/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")
            request.assert_called_once_with("kubernetes.default.svc.cluster.local", tls.return_value,
                                            "GET", APP_PATH, "projected-token")

    def selective_operation(self):
        operation = self.app["status"]["operationState"]["operation"]
        operation["initiatedBy"] = {"automated": True}
        operation["sync"].update(
            sources=copy.deepcopy(self.app["spec"]["sources"]), autoHealAttemptsCount=1,
            resources=[{"group": "apps", "kind": "Deployment", "name": NAME}],
        )
        return operation

    def test_exact_controller_self_heal_can_confirm_the_rollout(self):
        self.selective_operation()
        self.assertEqual("success", self.run_report())

    def test_manual_or_mismatched_selective_operations_are_inconclusive(self):
        for changed in ("manual", "claimed automation", "wrong resource", "wrong namespace", "extra resource",
                        "wrong source", "old revision"):
            with self.subTest(changed=changed):
                self.setUp()
                operation = self.selective_operation()
                sync = operation["sync"]
                if changed == "manual":
                    operation["initiatedBy"] = {"username": "operator"}
                elif changed == "claimed automation":
                    operation["initiatedBy"]["username"] = "operator"
                elif changed == "wrong resource":
                    sync["resources"][0]["name"] = "other"
                elif changed == "wrong namespace":
                    sync["resources"][0]["namespace"] = "other"
                elif changed == "extra resource":
                    sync["resources"].append(dict(sync["resources"][0], name="other"))
                elif changed == "wrong source":
                    sync["sources"].reverse()
                elif changed == "old revision":
                    sync["revisions"][1] = "d" * 40
                self.assertEqual("inconclusive", self.run_report())
                self.assertEqual([], self.github.requests)

    def degrade_candidate(self):
        self.app["status"]["health"]["status"] = "Degraded"
        op = self.app["status"]["operationState"]
        op["phase"] = "Failed"
        op["syncResult"]["resources"][0]["hookPhase"] = "Failed"
        self.deployment["status"].update(conditions=[
            {"type": "Progressing", "status": "False", "reason": "ProgressDeadlineExceeded",
             "message": "private kube diagnostic"},
        ], readyReplicas=0, availableReplicas=0)
        self.sets[0]["status"].update(readyReplicas=0, availableReplicas=0)
        self.pods[0]["status"] = {"phase": "Pending", "conditions": [{"type": "Ready", "status": "False"}],
                                  "containerStatuses": [{"name": "pause", "state": {"waiting": {}},
                                                         "ready": False, "imageID": ""}]}

    def test_current_progress_deadline_failure_is_distinct_from_inconclusive(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())
        self.assertEqual("failure", self.github.runs[0]["conclusion"])
        self.assertIn("ProgressDeadlineExceeded", repr(self.github.runs[0]["output"]))
        self.assertNotIn("private kube diagnostic", repr(self.github.runs[0]))

    def add_old_replicaset(self, replicas):
        old = copy.deepcopy(self.sets[0])
        old["metadata"].update(name=f"{NAME}-old", uid="aaaa0000-0000-0000-0000-000000000005")
        old["metadata"]["annotations"]["deployment.kubernetes.io/revision"] = "3"
        old["spec"]["replicas"] = replicas
        old["status"].update(replicas=replicas, readyReplicas=replicas, availableReplicas=replicas)
        self.sets.append(old)

    def surge_rollout(self, *, degraded=True):
        self.add_old_replicaset(1)
        old = self.sets[1]
        old_image = f"{IMAGE_REPO}@sha256:" + "d" * 64
        old["spec"]["template"]["spec"]["containers"][0]["image"] = old_image
        for labels in (old["metadata"]["labels"], old["spec"]["selector"]["matchLabels"],
                       old["spec"]["template"]["metadata"]["labels"]):
            labels["pod-template-hash"] = "abc123"
        pod = copy.deepcopy(self.pods[0])
        pod["metadata"].update(name=f"{NAME}-old-pod", uid="aaaa0000-0000-0000-0000-000000000006",
                               labels=dict(old["metadata"]["labels"]), ownerReferences=owned(
                                   "ReplicaSet", "apps/v1", old["metadata"]["name"], old["metadata"]["uid"]))
        pod["spec"]["containers"][0]["image"] = old_image
        pod["status"]["containerStatuses"][0]["imageID"] = old_image
        self.pods.append(pod)
        if degraded:
            self.degrade_candidate()
        ready = 1 if degraded else 2
        self.deployment["status"].update(replicas=2, readyReplicas=ready, availableReplicas=ready)
        return pod

    def test_progress_deadline_can_confirm_failed_candidate_while_old_pod_is_available(self):
        old_pod = self.surge_rollout()
        self.pods.reverse()
        self.assertEqual("failure", self.run_report())
        [run] = self.github.runs
        self.assertIn(UIDS[3], run["output"]["summary"])
        self.assertNotIn(old_pod["metadata"]["uid"], run["output"]["summary"])

    def test_ready_candidate_does_not_confirm_success_while_old_pod_is_active(self):
        self.surge_rollout(degraded=False)
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual([], self.github.requests)

    def test_surge_failure_is_not_conclusive_with_mixed_identity(self):
        for changed in ("missing target", "wrong target digest", "running target missing digest",
                        "unknown old owner", "wrong old template hash", "stale generation", "candidate still progressing"):
            with self.subTest(changed=changed):
                self.setUp()
                old_pod = self.surge_rollout()
                target = self.pods[0]
                if changed == "missing target":
                    self.pods.remove(target)
                elif changed == "wrong target digest":
                    target["status"]["containerStatuses"][0]["imageID"] = old_pod["spec"]["containers"][0]["image"]
                elif changed == "running target missing digest":
                    target["status"]["phase"] = "Running"
                    target["status"]["containerStatuses"][0]["state"] = {
                        "running": {"startedAt": "2026-12-27T10:01:30Z"},
                    }
                elif changed == "unknown old owner":
                    old_pod["metadata"]["ownerReferences"][0]["uid"] = UIDS[0]
                elif changed == "wrong old template hash":
                    old_pod["metadata"]["labels"]["pod-template-hash"] = "unknown"
                elif changed == "stale generation":
                    self.deployment["status"]["observedGeneration"] = 6
                elif changed == "candidate still progressing":
                    self.deployment["status"]["conditions"][0]["reason"] = "ReplicaSetUpdated"
                self.assertEqual("inconclusive", self.run_report())
                self.assertEqual([], self.github.requests)

    def test_scaled_down_history_does_not_prevent_confirmation(self):
        self.add_old_replicaset(0)
        self.assertEqual("success", self.run_report())

    def test_ambiguous_observations_do_not_authenticate_or_publish(self):
        variants = {
            "no pods": lambda: self.pods.clear(),
            "old generation": lambda: self.deployment["status"].update(observedGeneration=6),
            "old ReplicaSet": lambda: self.sets[0]["metadata"]["annotations"].update(
                {"deployment.kubernetes.io/revision": "3"}),
            "old ReplicaSet still active": lambda: self.add_old_replicaset(1),
            "pending replacement": lambda: self.pods[0]["metadata"].update(deletionTimestamp="now"),
            "multiple rollout pods": lambda: self.pods.append(copy.deepcopy(self.pods[0])),
            "different Pod owner": lambda: self.pods[0]["metadata"]["ownerReferences"][0].update(uid=UIDS[0]),
            "truncated list": lambda: self.kube.objects[RS_PATH]["metadata"].update({"continue": "next"}),
            "no running start time": lambda: self.pods[0]["status"]["containerStatuses"][0]["state"].update(
                running={}),
            "runtime unqualified digest": lambda: self.pods[0]["status"]["containerStatuses"][0].update(
                imageID=IMAGE_DIGEST),
            "runtime different full digest": lambda: self.pods[0]["status"]["containerStatuses"][0].update(
                imageID=f"{IMAGE_REPO}@sha256:" + "c" * 63 + "d"),
            "different render": lambda: self.app["status"]["operationState"]["syncResult"]["resources"][0].update(
                images=[f"{IMAGE_REPO}@{CHART_DIGEST}"]),
            "old operation revision": lambda: self.app["status"]["operationState"]["syncResult"]["revisions"].__setitem__(
                1, "d" * 40),
            "out-of-order revision": lambda: self.app["status"]["sync"]["revisions"].reverse(),
            "moving Git source has a render path": lambda: self.app["spec"]["sources"][1].update(path="."),
            "historical chart source differs": lambda: self.app["status"]["operationState"]["syncResult"]["sources"][
                0]["helm"].update(parameters=[{"name": "imageDigest", "value": CHART_DIGEST}]),
            "wrong destination": lambda: self.app["spec"]["destination"].update(namespace="default"),
            "current operation absent": lambda: self.app["status"].pop("operationState"),
        }
        for description, change in variants.items():
            with self.subTest(description=description):
                self.setUp()
                change()
                self.assertEqual("inconclusive", self.run_report())
                self.assertEqual([], self.github.requests)

    def test_retries_do_not_create_duplicate_check_runs(self):
        self.assertEqual("success", self.run_report())
        self.assertEqual("success", self.run_report())
        self.assertEqual(1, len(self.github.runs))
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.github.requests))
        self.deployment["metadata"]["generation"] = self.deployment["status"]["observedGeneration"] = 8
        self.assertEqual("success", self.run_report())
        self.assertEqual(1, len(self.github.runs))
        self.assertTrue(any(method == "PATCH" for method, _, _ in self.github.requests))

    def test_existing_ambiguous_app_owned_runs_are_never_mutated(self):
        self.assertEqual("success", self.run_report())
        self.github.runs.append(dict(self.github.runs[0], id=988))
        self.github.requests.clear()
        with self.assertRaises(reporter.DependencyError):
            self.run_report()
        self.assertFalse(any(path.startswith(RUNS_PATH) for _, path, _ in self.github.requests))

    def test_foreign_check_is_not_evidence_and_is_never_changed(self):
        self.github.runs.append({"name": CHECK, "head_sha": RELEASE_SHA, "external_id": EXTERNAL_ID,
                                 "id": 999, "app": {"id": 100}})
        self.assertEqual("success", self.run_report())
        [foreign, ours] = self.github.runs
        self.assertNotIn("conclusion", foreign)
        self.assertEqual({"id": 123}, ours["app"])

    def test_retry_after_lost_create_response_does_not_create_another_check(self):
        github = self.github

        def lose_response(method, path, token, body=None, expected=200):
            result = github(method, path, token, body, expected)
            if method == "POST" and path == RUNS_PATH:
                raise OSError("create response lost")
            return result

        with self.assertRaises(OSError):
            reporter.run(self.config, self.kube, lose_response, lambda _: "secret-app-jwt")
        self.assertEqual("success", self.run_report())
        self.assertEqual(1, len(self.github.runs))

    def test_kubernetes_missing_resource_is_not_a_failed_rollout(self):
        self.kube.objects[DEPLOYMENT_PATH] = reporter.ResponseError(404)
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual([], self.github.requests)

    def test_kubernetes_permission_failure_is_not_a_failed_rollout(self):
        self.kube.objects[DEPLOYMENT_PATH] = reporter.ResponseError(403)
        with self.assertRaises(reporter.DependencyError):
            self.run_report()
        self.assertEqual([], self.github.requests)

    def test_kubernetes_change_before_publication_prevents_check(self):
        github = self.github

        def switch_release(method, path, token, body=None, expected=200):
            if "/commits/" in path:
                self.app["status"]["sync"]["revisions"][1] = "d" * 40
            return github(method, path, token, body, expected)

        self.assertEqual("inconclusive", reporter.run(self.config, self.kube, switch_release,
                                                     lambda _: "secret-app-jwt"))
        self.assertEqual([], self.github.runs)

    def test_dependency_and_configuration_errors_do_not_disclose_values(self):
        secret = "private-key-response-or-bearer-token"
        for target, side_effect in (
            ("kubernetes_client", OSError(secret)),
            ("github_client", OSError(secret)),
            ("app_jwt", OSError(secret)),
        ):
            with self.subTest(target=target), patch.dict(reporter.os.environ, ENV, clear=True), \
                    patch.object(reporter, "kubernetes_client", return_value=self.kube), \
                    patch.object(reporter, "github_client", return_value=self.github), \
                    patch.object(reporter, target, side_effect=side_effect), \
                    redirect_stdout(io.StringIO()) as stdout, redirect_stderr(io.StringIO()) as stderr:
                self.assertEqual(1, reporter.main([]))
                self.assertEqual("", stdout.getvalue())
                self.assertNotIn(secret, stderr.getvalue())
                self.assertEqual([], self.github.runs)
        with patch.dict(reporter.os.environ, {"GITOPS_CHART_REPOSITORY": secret}, clear=True), \
                redirect_stderr(io.StringIO()) as stderr:
            self.assertEqual(1, reporter.main([]))
            self.assertNotIn(secret, stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
