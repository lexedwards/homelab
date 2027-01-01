import copy
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime
import importlib.util
import io
import json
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
FIRST = "2026-12-27T10:04:00Z"
NEXT = "2026-12-27T10:06:00Z"
LATER = "2026-12-27T10:08:00Z"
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
        self.grant = {"token": "secret-installation-token", "permissions": {"checks": "write", "metadata": "read"},
                      "repositories": [{"full_name": REPO}]}

    def __call__(self, method, path, token, body=None, expected=200):
        self.requests.append((method, path, body))
        self.tokens.append(token)
        if path == "/app/installations/456/access_tokens":
            return self.grant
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


class ReporterFixture(unittest.TestCase):
    def setUp(self):
        self.config = reporter.Config.from_env(ENV)
        self.kube = Kubernetes()
        self.github = GitHub()
        self.app = self.kube.objects[APP_PATH]
        self.deployment = self.kube.objects[DEPLOYMENT_PATH]
        self.sets = self.kube.objects[RS_PATH]["items"]
        self.pods = self.kube.objects[POD_PATH]["items"]
        self.now = FIRST

    def run_report(self, github=None):
        clock = datetime.fromisoformat(self.now.replace("Z", "+00:00")).timestamp()
        with patch.object(reporter.time, "time", return_value=clock):
            return reporter.run(self.config, self.kube, github or self.github, lambda _: "secret-app-jwt")

    def evidence(self):
        [run] = self.github.runs
        return json.loads(run["output"]["text"])

    def assert_no_check_write(self):
        self.assertFalse(any(path.startswith(RUNS_PATH) for _, path, _ in self.github.requests))


class ReporterTest(ReporterFixture):
    def test_broad_or_wrong_grants_are_revoked_before_use(self):
        for change in ({"permissions": {"checks": "write", "contents": "write"}},
                       {"repositories": [{"full_name": "other/homelab"}]},
                       {"repositories": [{"full_name": REPO}, {"full_name": "example/other"}]}):
            with self.subTest(change=change), patch.dict(self.github.grant, change):
                self.github.requests.clear()
                with self.assertRaises(reporter.DependencyError):
                    self.run_report()
                self.assertEqual([r[0] for r in self.github.requests], ["POST", "DELETE"])
                self.assertEqual(self.github.requests[-1][1], "/installation/token")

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
        self.assert_no_check_write()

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
                self.assert_no_check_write()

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

    def test_success_has_flat_versioned_evidence(self):
        self.assertEqual("success", self.run_report())
        self.assertEqual({
            "schema": 1, "application": NAME, "image_repository": IMAGE_REPO,
            "release_sha": RELEASE_SHA, "chart_digest": CHART_DIGEST, "image_digest": IMAGE_DIGEST,
            "operation_finished": "2026-12-27T10:02:00Z", "application_uid": UIDS[0],
            "deployment_uid": UIDS[1], "generation": 7, "replicaset_uid": UIDS[2], "pod_uid": UIDS[3],
            "conclusion": "success", "reason": "RunningManifestVerified", "observed_at": FIRST,
            "previous_failure_at": None,
        }, self.evidence())

    def test_success_heartbeat_preserves_the_single_check_and_has_no_failure_timestamp(self):
        self.assertEqual("success", self.run_report())
        first = self.evidence()
        self.now = NEXT
        self.assertEqual("success", self.run_report())
        self.assertEqual(dict(first, observed_at=NEXT), self.evidence())

    def test_matching_failure_heartbeats_once_per_fresh_second(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())
        first = self.evidence()
        self.assertEqual(("ProgressDeadlineExceeded", FIRST, None),
                         (first["reason"], first["observed_at"], first["previous_failure_at"]))
        self.assertEqual("failure", self.run_report())
        self.assertEqual(first, self.evidence())
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.github.requests))

        self.now = NEXT
        self.assertEqual("failure", self.run_report())
        self.assertEqual(dict(first, observed_at=NEXT, previous_failure_at=FIRST), self.evidence())
        self.now = LATER
        self.assertEqual("failure", self.run_report())
        self.assertEqual(dict(first, observed_at=LATER, previous_failure_at=NEXT), self.evidence())

        self.now = NEXT
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual(LATER, self.evidence()["observed_at"])

    def test_different_failure_pod_starts_new_continuity(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())
        self.pods[0]["metadata"]["uid"] = "aaaa0000-0000-0000-0000-000000000009"
        self.now = NEXT
        self.assertEqual("failure", self.run_report())
        self.assertEqual(self.pods[0]["metadata"]["uid"], self.evidence()["pod_uid"])
        self.assertIsNone(self.evidence()["previous_failure_at"])

    def test_legacy_failure_is_replaced_but_never_used_for_continuity(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())
        self.github.runs[0]["output"].pop("text")
        self.now = NEXT
        self.assertEqual("failure", self.run_report())
        self.assertEqual(NEXT, self.evidence()["observed_at"])
        self.assertIsNone(self.evidence()["previous_failure_at"])

    def test_missing_candidate_supersedes_same_release_failure_and_resets_continuity(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())
        pod = self.pods.pop()
        self.now = NEXT
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual("neutral", self.github.runs[0]["conclusion"])
        neutral = self.evidence()
        self.assertEqual((RELEASE_SHA, NEXT, "Inconclusive", None),
                         (neutral["release_sha"], neutral["observed_at"], neutral["reason"], neutral["pod_uid"]))
        self.assertTrue(all(neutral[key] is None for key in
                            ("image_digest", "operation_finished", "deployment_uid", "generation", "replicaset_uid")))
        self.assertIsNone(neutral["previous_failure_at"])
        self.pods.append(pod)
        self.now = LATER
        self.assertEqual("failure", self.run_report())
        self.assertIsNone(self.evidence()["previous_failure_at"])

    def test_unknown_release_leaves_old_failure_unrefreshed(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())
        prior = self.evidence()
        self.github.requests.clear()
        self.app["status"]["sync"].pop("revisions")
        self.now = NEXT
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual([], self.github.requests)
        self.assertEqual(prior, self.evidence())

    def test_same_second_missing_evidence_can_clear_but_not_refresh_failure(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())
        self.pods.clear()
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual(("neutral", FIRST, None), tuple(self.evidence()[field] for field in
                         ("conclusion", "observed_at", "previous_failure_at")))

    def actionable_failure(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())
        self.now = NEXT
        self.assertEqual("failure", self.run_report())
        self.assertEqual(FIRST, self.evidence()["previous_failure_at"])

    def test_same_second_contradictory_evidence_invalidates_failure(self):
        for recovered in (True, False):
            with self.subTest(recovered=recovered):
                self.setUp()
                self.actionable_failure()
                if recovered:
                    self.kube.objects = cluster()
                else:
                    self.pods[0]["metadata"]["uid"] = "aaaa0000-0000-0000-0000-000000000009"
                self.assertEqual("inconclusive", self.run_report())
                self.assertEqual(("neutral", NEXT, None), tuple(self.evidence()[field] for field in
                                 ("conclusion", "observed_at", "previous_failure_at")))

    def test_refreshed_application_retains_known_release_for_invalidation(self):
        self.actionable_failure()
        self.kube.objects = cluster()
        self.now = LATER
        application_reads = 0

        def refreshing_kube(method, path):
            nonlocal application_reads
            value = self.kube(method, path)
            if path == APP_PATH:
                application_reads += 1
                value["metadata"]["resourceVersion"] = str(application_reads)
            return value

        clock = datetime.fromisoformat(self.now.replace("Z", "+00:00")).timestamp()
        with patch.object(reporter.time, "time", return_value=clock):
            self.assertEqual("inconclusive", reporter.run(self.config, refreshing_kube, self.github,
                                                         lambda _: "secret-app-jwt"))
        self.assertEqual(("neutral", LATER, None), tuple(self.evidence()[field] for field in
                         ("conclusion", "observed_at", "previous_failure_at")))

    def test_failure_heartbeat_requires_reobserving_after_check_lookup(self):
        self.degrade_candidate()
        self.assertEqual("failure", self.run_report())

        def remove_candidate_during_lookup(method, path, token, body=None, expected=200):
            if "/commits/" in path:
                self.pods.clear()
            return self.github(method, path, token, body, expected)

        self.now = NEXT
        self.assertEqual("inconclusive", self.run_report(remove_candidate_during_lookup))
        self.assertEqual(("neutral", NEXT, None), tuple(self.evidence()[field] for field in
                         ("conclusion", "observed_at", "previous_failure_at")))

    def test_missing_or_same_second_contradictory_observation_clears_success(self):
        for same_second in (False, True):
            with self.subTest(same_second=same_second):
                self.setUp()
                self.assertEqual("success", self.run_report())
                if same_second:
                    self.degrade_candidate()
                else:
                    self.pods.clear()
                    self.now = NEXT
                self.assertEqual("inconclusive", self.run_report())
                self.assertEqual("neutral", self.github.runs[0]["conclusion"])
                self.kube.objects = cluster()
                self.now = LATER
                self.assertEqual("success", self.run_report())

    def test_application_replacement_clears_failure_during_either_read_window(self):
        for change_during_lookup in (False, True):
            with self.subTest(change_during_lookup=change_during_lookup):
                self.setUp()
                self.actionable_failure()
                self.kube.objects = cluster()
                application = self.kube.objects[APP_PATH]
                self.now = LATER
                app_reads = 0
                new_uid = "aaaa0000-0000-0000-0000-000000000009"

                def replacing_kube(method, path):
                    nonlocal app_reads
                    if path == APP_PATH:
                        app_reads += 1
                        if app_reads == 2 and not change_during_lookup:
                            application["metadata"]["uid"] = new_uid
                    return self.kube(method, path)

                def replacing_github(method, path, token, body=None, expected=200):
                    if change_during_lookup and "/commits/" in path:
                        application["metadata"]["uid"] = new_uid
                    return self.github(method, path, token, body, expected)

                clock = datetime.fromisoformat(self.now.replace("Z", "+00:00")).timestamp()
                with patch.object(reporter.time, "time", return_value=clock):
                    self.assertEqual("inconclusive", reporter.run(self.config, replacing_kube, replacing_github,
                                                                 lambda _: "secret-app-jwt"))
                self.assertEqual(("neutral", new_uid, None), tuple(self.evidence()[field] for field in
                                 ("conclusion", "application_uid", "previous_failure_at")))

    def test_clock_regression_clears_contradicted_failure_without_renewing_evidence(self):
        self.actionable_failure()
        self.now = FIRST
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual(NEXT, self.evidence()["observed_at"])
        self.kube.objects = cluster()
        self.assertEqual("inconclusive", self.run_report())
        self.assertEqual(("neutral", NEXT, None), tuple(self.evidence()[field] for field in
                         ("conclusion", "observed_at", "previous_failure_at")))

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
        self.assert_no_check_write()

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
                self.assert_no_check_write()

    def test_scaled_down_history_does_not_prevent_confirmation(self):
        self.add_old_replicaset(0)
        self.assertEqual("success", self.run_report())

    def test_ambiguous_observations_do_not_publish_a_check(self):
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
                self.assert_no_check_write()

    def test_retries_do_not_create_duplicate_check_runs(self):
        self.assertEqual("success", self.run_report())
        self.assertEqual("success", self.run_report())
        self.assertEqual(1, len(self.github.runs))
        self.assertFalse(any(method == "PATCH" for method, _, _ in self.github.requests))
        self.deployment["metadata"]["generation"] = self.deployment["status"]["observedGeneration"] = 8
        self.now = NEXT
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
            self.run_report(lose_response)
        self.assertEqual("success", self.run_report())
        self.assertEqual(1, len(self.github.runs))

    def test_kubernetes_missing_resource_is_not_a_failed_rollout(self):
        self.kube.objects[DEPLOYMENT_PATH] = reporter.ResponseError(404)
        self.assertEqual("inconclusive", self.run_report())
        self.assert_no_check_write()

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


class TalosReporterTest(ReporterFixture):
    def setUp(self):
        super().setUp()
        values = {"databaseHost": "db.example.invalid", "installationIds": ["123"],
                  "otlpEndpoint": "http://collector.example.invalid:4318"}
        self.config = reporter.Config.from_env(dict(ENV, GITOPS_APPLICATION="talos",
                                                    GITOPS_HELM_VALUES=json.dumps(values)))
        self.kube.objects = json.loads(json.dumps(cluster()).replace(NAME, "talos").replace('"pause"', '"talos"'))
        objects = self.kube.objects
        self.app = objects[APP_PATH.replace(NAME, "talos")]
        self.deployment = objects[DEPLOYMENT_PATH.replace(NAME, "talos")]
        instance = "app.kubernetes.io/instance"
        for path in RS_PATH, POD_PATH:
            old = path.replace(NAME, "talos")
            objects[old.replace("%2Fname", "%2Finstance")] = objects.pop(old)
        self.rs = objects[RS_PATH.replace(NAME, "talos").replace("%2Fname", "%2Finstance")]["items"][0]
        self.pod = objects[POD_PATH.replace(NAME, "talos").replace("%2Fname", "%2Finstance")]["items"][0]
        for obj in self.deployment, self.rs:
            labels = obj["spec"]["selector"]["matchLabels"]
            labels[instance] = labels.pop("app.kubernetes.io/name")
            obj["spec"]["template"]["metadata"]["labels"][instance] = "talos"
        self.pod["metadata"]["labels"][instance] = "talos"
        for spec in (self.deployment["spec"]["template"]["spec"], self.rs["spec"]["template"]["spec"],
                     self.pod["spec"]):
            spec.update(serviceAccountName="talos-runtime", automountServiceAccountToken=False)
            spec["nodeSelector"] = {"kubernetes.io/arch": "amd64", "kubernetes.io/os": "linux",
                                    "homelab.io/role": "worker",
                                    "homelab.node-restriction.kubernetes.io/secrets-ready": "true"}
            spec["containers"][0]["ports"] = [{"name": "http", "containerPort": 8080, "protocol": "TCP"}]
            spec["containers"][0]["readinessProbe"] = {
                "httpGet": {"path": "/readyz", "port": "http", "scheme": "HTTP"},
                "periodSeconds": 5, "timeoutSeconds": 2, "failureThreshold": 1, "successThreshold": 1,
            }
            spec["containers"][0]["env"] = [
                {"name": "TALOS_INSTALLATIONS", "value": "123"},
                {"name": "TALOS_DATABASE_URL", "value": "postgres://talos@db.example.invalid:5432/talos?sslrootcert=/run/talos/ca.pem"},
                {"name": "TALOS_LISTEN", "value": "0.0.0.0:8080"},
                {"name": "TALOS_DATABASE_PASSWORD_FILE", "value": "/run/talos/database-password"},
                {"name": "TALOS_WEBHOOK_SECRET_FILE", "value": "/run/talos/webhook-secret"},
                {"name": "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT", "value": "http://collector.example.invalid:4318/v1/traces"},
            ]
            spec["containers"][0]["volumeMounts"] = [{"name": "files", "mountPath": "/run/talos", "readOnly": True}]
            spec["volumes"] = [{"name": "files", "csi": {"driver": "secrets-store.csi.k8s.io",
                                "readOnly": True, "volumeAttributes": {"secretProviderClass": "talos-files"}}}]
        status = self.app["status"]
        self.result = status["operationState"]["syncResult"]
        for target in self.app["spec"], status["sync"]["comparedTo"], self.result:
            target["sources"][0]["helm"] = {
                "releaseName": "talos", "valuesObject": values,
                "fileParameters": [{"name": "imageDigest", "path": "$release/digests/talos-sentinel.digest"}],
            }
        self.result["resources"].insert(0, dict(kind="Service", version="v1", name="talos",
            namespace="talos", status="Synced", syncPhase="Sync"))
        self.service = {
            "kind": "Service", "apiVersion": "v1",
            "metadata": metadata("talos", "aaaa0000-0000-0000-0000-000000000005", "talos",
                                 annotations={"argocd.argoproj.io/tracking-id": "talos:/Service:talos/talos"}),
            "spec": {"type": "ClusterIP", "clusterIP": "192.0.2.3", "selector": {instance: "talos"},
                     "ports": [{"name": "http", "port": 8080, "targetPort": "http", "protocol": "TCP"}]},
        }
        objects["/api/v1/namespaces/talos/services/talos"] = self.service

    def test_explicit_placement_matches_the_workload(self):
        values = self.app["spec"]["sources"][0]["helm"]["valuesObject"]
        values["nodeSelector"] = {"homelab.io/role": "worker",
                                  "homelab.node-restriction.kubernetes.io/secrets-ready": "true"}
        self.config = reporter.Config.from_env(dict(ENV, GITOPS_APPLICATION="talos",
                                                    GITOPS_HELM_VALUES=json.dumps(values)))
        self.assertEqual(self.run_report(), "success")

    def test_private_check_matches_exact_release_and_redacts_settings(self):
        self.assertEqual(self.run_report(), "success")
        [check] = self.github.runs
        self.assertEqual(check["name"], "talos-rollout")
        self.assertEqual(check["external_id"], f"talos:{RELEASE_SHA}")
        self.assertEqual(check["head_sha"], RELEASE_SHA)
        evidence = self.evidence()
        self.assertEqual(evidence["application"], "talos")
        self.assertEqual(evidence["chart_digest"], CHART_DIGEST)
        self.assertEqual(evidence["image_digest"], IMAGE_DIGEST)
        self.assertNotIn("db.example.invalid", repr(check))
        self.assertNotIn("collector.example.invalid", repr(check))
        self.assertEqual(self.github.requests[0][2]["permissions"], {"checks": "write"})

    def test_mismatched_rollout_cannot_publish(self):
        for change in (
            lambda: self.service["spec"].update(type="NodePort"),
            lambda: self.service["spec"].pop("clusterIP"),
            lambda: self.service["spec"].update(selector={"app.kubernetes.io/name": "talos"}),
            lambda: self.service["metadata"].update(annotations={}),
            lambda: self.result["resources"].pop(0),
            lambda: self.result["sources"][0]["helm"].update(valuesObject={}),
            lambda: self.result["revisions"].reverse(),
            lambda: self.pod["spec"].update(serviceAccountName="default"),
            lambda: self.pod["spec"].pop("nodeSelector"),
            lambda: self.rs["spec"]["template"]["spec"]["nodeSelector"].pop("homelab.io/role"),
            lambda: self.deployment["spec"]["template"]["spec"]["nodeSelector"].update({"kubernetes.io/arch": "arm64"}),
            lambda: self.pod["spec"]["containers"][0].pop("readinessProbe"),
            lambda: self.pod["spec"]["containers"][0]["readinessProbe"]["httpGet"].update(path="/livez"),
            lambda: self.pod["spec"]["containers"][0]["readinessProbe"]["httpGet"].update(host="other"),
            lambda: self.pod["spec"]["containers"][0]["env"][0].update(value="456"),
            lambda: self.pod["spec"]["containers"][0]["env"][-1].update(value="http://other.invalid:4318/v1/traces"),
            lambda: self.pod["spec"]["containers"][0]["env"].pop(),
            lambda: self.pod["spec"]["containers"][0]["env"].append({"name": "OTEL_EXPORTER_OTLP_ENDPOINT", "value": "other"}),
            lambda: self.rs["spec"]["template"]["spec"]["containers"][0]["env"][1].update(value="postgres://other"),
            lambda: self.deployment["spec"]["template"]["spec"]["containers"][0].update(command=["other"]),
            lambda: self.pod["spec"]["volumes"][0]["csi"]["volumeAttributes"].update(secretProviderClass="other"),
            lambda: self.pod["spec"]["containers"][0]["ports"][0].update(containerPort=8081),
            lambda: self.pod["metadata"]["labels"].pop("app.kubernetes.io/name"),
            lambda: self.pod["metadata"]["ownerReferences"][0].update(uid=UIDS[1]),
            lambda: self.pod["status"]["containerStatuses"][0].update(imageID="sha256:" + "f"*64),
            lambda: self.deployment["status"].update(observedGeneration=6),
        ):
            with self.subTest(line=change.__code__.co_firstlineno):
                self.setUp()
                change()
                self.assertEqual(self.run_report(), "inconclusive")
                self.assert_no_check_write()

    def test_automated_self_heal_requires_matching_resources_and_image_evidence(self):
        operation = self.app["status"]["operationState"]["operation"]
        operation["initiatedBy"] = {"automated": True}
        deployment = {"group": "apps", "kind": "Deployment", "name": "talos"}
        service = {"kind": "Service", "name": "talos"}
        sync = operation["sync"]
        sync.update(sources=self.result["sources"], resources=[deployment, service])
        self.assertEqual(self.run_report(), "success")
        sync["resources"] = [dict(service, group="", namespace="talos"), deployment]
        self.result["resources"].reverse()
        self.assertEqual(self.run_report(), "success")
        sync["resources"] = [service]
        self.assertEqual(self.run_report(), "inconclusive")
        sync["resources"] = [deployment, service]
        self.result["resources"].pop()
        self.assertEqual(self.run_report(), "inconclusive")
        sync["resources"] = [deployment]
        self.now = NEXT
        self.assertEqual(self.run_report(), "success")

    def test_only_repeated_deadline_failure_establishes_continuity(self):
        self.app["status"]["health"]["status"] = "Degraded"
        self.deployment["status"].update(conditions=[
            {"type": "Progressing", "status": "False", "reason": "ProgressDeadlineExceeded"},
        ], readyReplicas=0, availableReplicas=0)
        self.rs["status"].update(readyReplicas=0, availableReplicas=0)
        self.pod["status"] = {"phase": "Pending", "conditions": [{"type": "Ready", "status": "False"}],
                              "containerStatuses": [{"name": "talos", "state": {"waiting": {}}, "ready": False}]}
        self.assertEqual(self.run_report(), "failure")
        self.assertIsNone(self.evidence()["previous_failure_at"])
        self.now = NEXT
        self.assertEqual(self.run_report(), "failure")
        self.assertEqual(self.evidence()["previous_failure_at"], FIRST)
        self.now = LATER
        self.service["spec"]["selector"] = {}
        self.assertEqual(self.run_report(), "inconclusive")
        self.assertEqual(self.evidence()["conclusion"], "neutral")


if __name__ == "__main__":
    unittest.main()
