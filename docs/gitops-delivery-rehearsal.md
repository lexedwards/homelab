# Rehearse GitOps delivery and prepare Talos onboarding

Use this runbook to trace the sample from a reviewed producer commit to a running
image, then recover a failed upgrade through Git. Use only an authorized
disposable fixture. This is not authorization to activate Homelab automation,
migrate a workload, deploy Talos Sentinel, or configure a webhook.

## Prepare the fixture

1. Record the Homelab source SHA and tool versions (RKE2, Argo CD, OpenTofu, Helm,
   GitHub CLI, Python and Kubernetes CLI). Check out that revision. From the
   repository root, run the existing checks:

   ```bash
   make -C services/kubernetes/runtime init
   make -C services/kubernetes/runtime validate
   make -C services/kubernetes argo-cd-sample-validate
   python3 -B -m unittest discover -s .github/scripts -p test_argo_cd_sample_promotion.py
   python3 -B -m unittest discover -s services/kubernetes/scripts/gitops -p test_report_release.py
   ```

   `init` fetches providers; it does not deploy. These checks do not qualify
   GitHub permissions, credentials, or the running cluster.
2. Reserve an isolated RKE2 cluster with schedulable capacity, separate state
   and exclusive use for the run. Agree on teardown and record initial owners,
   refs and workloads. Follow [Private Argo CD][argo] to verify the pinned
   upstream chart, inspect and apply the install, then plan again. Expect three
   Established CRDs, ready workloads, an empty default AppProject and no changes
   on the repeat plan. Over trusted TLS, anonymous listing is denied; the
   operator can list but cannot sync or change the default project. Do not
   enrol anything from a live cluster.
3. Set up a synthetic producer and a disposable delivery repository. Review
   fixture replacements for the workflow repository guards and producer/reporter
   literals, and for the runtime Git source and reporter Checks target in the
   [sample][sample] and [reporter][reporter] configuration. Keep the workflow's
   authorization checks. Use the layered rules, distinct writer and reporter
   Apps, and signed seed commit in [Sample promotion][promotion]. Verify that
   the writer can update only the release ref, cannot bypass PRs on `main`, and
   that the reporter cannot write pins. The release tree has only
   `digests/argo-cd-sample.digest` (mode `100644`, one lowercase SHA-256 digest
   and one LF); the signed seed has the documented source trailers.
4. Prepare four successive reviewed producer pushes: seed good, second good,
   broken, then next good. Each publishes a distinct single `linux/amd64`
   manifest with both attestations. Change the image contents or source revision
   label so identical good behavior does not yield identical digests. Make the
   broken process exit unless a synthetic test input is present; pass that
   input in its CI smoke test, not in the Deployment. Keep one chart digest
   throughout. For the retained-pod failure test use one replica, the sample's
   `pause` container name, `maxSurge: 1`, `maxUnavailable: 0`,
   `minReadySeconds: 8`, and `progressDeadlineSeconds: 30`. Review those as
   fixture-only chart settings and set the fixture Application retry limit to
   zero so the failed operation can settle. Do not land the next good producer
   push until the rejected-source check below is done.
5. Enrol the sample and switch to the [protected release ref][release-ref].
   Check source 1 is the reviewed OCI chart at its immutable digest and source
   2 is the protected Git ref with `ref: release` and no render path. Enable
   the [private reporter][reporting] and qualify the seed before enabling
   promotion and recovery in the disposable repository. The production-shaped
   fixture needs verified Git/registry access and the scoped OpenBao CSI mount.
   The [adapter path](#adapter-limits) is narrower evidence.

## Run and observe

Use only the fixture kubeconfig/context and repository targets. Trigger the
fixture workflow on its protected `main` with **Run workflow** (no inputs), or
record the scheduled run that did the work. Read the release ref and Check Run
through the authenticated GitHub API. After an ambiguous write, inspect the
actual head before attempting another run. Allow up to 10 minutes for each
fixture rollout and 5 minutes after a terminal rollout for reporter evidence;
allow up to the workflow's 15-minute timeout for each dispatched run. Stop on
timeout, wrong identity, unexpected head, or side effects outside the sample.
Pause the writer, cancel in-flight runs and capture the reason; do not relax
the evidence rules or edit the cluster to make recovery succeed.

With `FIXTURE_REPO` set to the disposable `OWNER/REPO`, `RELEASE` to the
exact SHA under test, and `FIXTURE_KUBECONFIG` to the fixture-only kubeconfig,
these reads show the handoff boundaries. Keep their output private.

```bash
gh api "repos/${FIXTURE_REPO:?}/git/ref/heads/release-pins" --jq '.object.sha'
gh api "repos/${FIXTURE_REPO:?}/commits/${RELEASE:?}" \
  --jq '{sha, parents: [.parents[].sha], verified: .commit.verification.verified,
    message: .commit.message, files: [.files[] | {path: .filename, status, patch}]}'
gh api "repos/${FIXTURE_REPO:?}/commits/${RELEASE:?}/check-runs" \
  --method GET -f check_name=argocd-sample-rollout -f filter=all --paginate
kubectl --kubeconfig "${FIXTURE_KUBECONFIG:?}" -n argocd \
  get application argo-cd-sample -o json
kubectl --kubeconfig "${FIXTURE_KUBECONFIG:?}" -n argo-cd-sample \
  get deployment argo-cd-sample -o json
kubectl --kubeconfig "${FIXTURE_KUBECONFIG:?}" -n argo-cd-sample \
  get rs,pod -l app.kubernetes.io/name=argo-cd-sample -o json
```

For each release, inspect these fields together:

- Signed Git commit, parent, pin and source trailers. Resolve the producer SHA,
  push run and attempt, and both statements for the exact image digest.
- Application `status.sync.revisions`, `status.operationState.operation.sync.revisions`
  and `status.operationState.syncResult.revisions`: all must be
  `[chart digest, exact release SHA]` for the expected sources. Inspect sync,
  health and operation phase; a Git push or `Synced` alone is not success.
- Deployment observed generation and Deployment → ReplicaSet → Pod ownership;
  compare the pin and the Pod's `status.containerStatuses[].imageID`, not just
  its spec. Compare the reporter's schema-1 `argocd-sample-rollout` Check Run
  with the exact SHA, trusted App ID, chart, image, workload identities and
  observation times.

| Phase | Action and expected observation |
| --- | --- |
| Seed and second good | Confirm the signed seed is `Synced` and `Healthy`, the operation succeeded, and the exact image manifest runs in a Ready Pod. Capture the trusted success check. Merge the distinct second good build and run promotion. Expect one signed child changing only the digest file, then the same rollout and Check Run assertions on the new SHA. Replay the successful build: no Git change. |
| Drift and denial | Follow [reconciliation checks][drift]: scale the sample from one replica to zero as the deliberate drift injection. Argo restores one and reports `Synced`/`Healthy` with the same chart/release revisions. Deny an out-of-scope destination and cluster-scoped object; prove the unrelated workload is unchanged. Do not use a manual sync to prove self-heal. |
| Broken upgrade | Merge the broken producer push and run promotion. Its CI and attestations must pass and the pin must advance normally. Expect `Synced`/`Degraded` on that exact revision and Deployment `Progressing=False`, reason `ProgressDeadlineExceeded`. Verify the candidate started the expected manifest and exited; an image pull error does not prove the intended failure. The prior Pod remains Ready with its prior digest. Capture two matching failure observations for that same rollout: latest no more than three minutes old at evaluation and no more than three minutes after the first. |
| Automatic correction | While the fresh failure is current, run the recovery-enabled workflow. Expect one signed child of the failed commit, restoring only the second-good digest and recording the failed, rejected-source and restored SHAs. The writer rechecks the evidence before the conditional write; it does not retry a changed head. Expect `Synced`/`Healthy`, one Ready Pod on the restored manifest, and a fresh trusted success check on the **correction SHA**. Do not patch a workload or invoke Helm rollback. A repeated run while the broken source is still producer `main` must not move the pin. |
| Next good | Merge the new good build, a descendant of both the restored and rejected source commits. With a fresh correction success check, run promotion. Expect one signed pin change and a trusted success check on the new SHA with the new manifest running. |

The in-cluster reporter runs every two minutes. Watch the authenticated check for the
paired failure fields before the recovery dispatch; the workflow re-reads them
within its final 15-second verification-to-submit budget. Do not substitute
cached or replayed observations for a fresh check.

Use the tracked tests to reproduce stale, missing, mismatched or duplicate
evidence, a changed release head, no verified predecessor, and a failed
correction. Record this as simulated evidence unless separately demonstrated
in the disposable fixture. For each case expect no unsafe write and an
actionable reason. Follow [manual recovery][manual] if the pin cannot safely
advance. Keep automation paused until health and source ancestry are confirmed.

On exit, pause fixture jobs and check the authorized teardown or baseline
restore. Verify the Application, AppProject, Deployment spec and readiness,
unrelated workloads, fixture Git refs and CRI records. Pod UIDs and controller
history can change. Remove temporary transports and retire fixture credentials
under the fixture owner's teardown plan.

### Adapter limits

The prior single-node, egress-blocked rehearsal used an authenticated read-only
Git mirror, a loopback OCI chart and preloaded exact image manifests. It copied
the real signed Git objects and checked parentage and pin bytes before moving
the guest ref. Copy the chart manifest, config and layer bytes by digest;
repackaging the same chart source can produce a different digest. Before
importing each image, check the manifest platform, attestation subjects and
exact run attempt using the [producer contract][producer-contract]. For a
historical replay, verify the recorded source and attempt even though the
producer's `main` has advanced. In the guest,
use `crictl inspecti "$IMAGE_REPOSITORY@$IMAGE_DIGEST"` to verify the exact
repository digest without ambiguous import aliases. After reconciliation,
compare it with the Pod's runtime `imageID`.

The Application's Git source points to the authenticated read-only mirror; the
reporter's Checks target is the disposable GitHub repository. To publish a
Check from the host, use the tracked reporter with the fixture's native
Kubernetes reads. Supply `FIXTURE_SOURCES` as a reviewed JSON file containing
the ordered OCI and Git sources, `CHART_DIGEST` and `IMAGE_REPOSITORY` from
that configuration, and `IMAGE_DIGEST`, `RELEASE` and `CONCLUSION` for the
expected rollout. Set `FIXTURE_REPORTER_APP_ID`,
`FIXTURE_REPORTER_INSTALLATION_ID` and `FIXTURE_REPORTER_KEY_FILE` to the
disposable reporter installation and its key path. Keep the key in a private
file. Confirm the kubeconfig context and App installation before running:

```bash
python3 -I -B - <<'PY'
import json
import os
from pathlib import Path
import runpy
import subprocess

env = os.environ
reporter = runpy.run_path("services/kubernetes/scripts/gitops/report-release.py")
config = reporter["Config"](
    sources=json.loads(Path(env["FIXTURE_SOURCES"]).read_text()),
    chart_digest=env["CHART_DIGEST"],
    image_repository=env["IMAGE_REPOSITORY"],
    github_repository=env["FIXTURE_REPO"],
    app_id=int(env["FIXTURE_REPORTER_APP_ID"]),
    installation_id=int(env["FIXTURE_REPORTER_INSTALLATION_ID"]),
    key_file=Path(env["FIXTURE_REPORTER_KEY_FILE"]),
)

def kube(method, path):
    assert method == "GET"
    return json.loads(subprocess.check_output([
        "kubectl", "--kubeconfig", env["FIXTURE_KUBECONFIG"], "get", "--raw", path,
    ]))

snapshot = reporter["observe"](config, kube)
expected = (env["RELEASE"], env["IMAGE_DIGEST"], env["CONCLUSION"])
assert snapshot and snapshot.observation
observed = snapshot.observation
assert (observed.release_sha, observed.image_digest, observed.conclusion) == expected
github = reporter["github_client"]()
published = reporter["run"](config, kube, github, reporter["app_jwt"])
assert published == env["CONCLUSION"]
PY
```

For a failure, run the reporter twice against the same settled rollout, in
distinct clock seconds. Read the single Check Run from the expected App,
verify its `external_id` is `argo-cd-sample:<release SHA>`, and compare the
parsed `output.text` with the current Kubernetes observations. Confirm the
timestamps before invoking the writer. For host-side verification and writes,
use the tracked [writer][writer] from the reviewed Homelab revision. The host
needs GitHub CLI, Docker Buildx with `imagetools inspect`, and a read-only
`PROMOTION_READ_TOKEN` for the fixture repositories. Set `PRODUCER_REPO`,
`PRODUCER_WORKFLOW` (filename only) and `PRODUCER_IMAGE` to the reviewed
fixture producer. Keep those inputs and `PROMOTION_READ_TOKEN` exported. In
the same shell, supply the fixture context that Actions normally sets:

```bash
umask 077
work=$(mktemp -d)
plan="$work/plan.json"
export GITHUB_OUTPUT="$work/output"
: > "$GITHUB_OUTPUT"
export PROMOTION_REPOSITORY="${FIXTURE_REPO:?}" GITHUB_REPOSITORY="$FIXTURE_REPO"
export GITHUB_REF=refs/heads/main GITHUB_EVENT_NAME=workflow_dispatch
GITHUB_SHA=$(gh api "repos/$FIXTURE_REPO/branches/main" --jq '.commit.sha')
GITHUB_REF_PROTECTED=$(gh api "repos/$FIXTURE_REPO/branches/main" --jq '.protected')
export GITHUB_SHA GITHUB_REF_PROTECTED
export PROMOTION_ENABLED=true RECOVERY_ENABLED=true
export REPORTER_APP_ID="${FIXTURE_REPORTER_APP_ID:?}" REPORTER_CHART_DIGEST="${CHART_DIGEST:?}"
writer=.github/scripts/argo_cd_sample_promotion.py
verify_status=0
env -u PROMOTION_WRITE_TOKEN python3 -I -B "$writer" verify "$plan" || verify_status=$?
```

`GITHUB_SHA` and `GITHUB_REF_PROTECTED` describe the actual disposable
repository's reviewed `main`; the context above does not dispatch a workflow.
Proceed only if verification exited zero and the new output contains
`ready=true`. Otherwise inspect the result and discard the plan. For a
verified write, mint a separate repository-scoped Contents installation token
from the fixture writer App and supply it as `FIXTURE_CONTENTS_TOKEN`:

```bash
test "$verify_status" -eq 0 && grep -Fxq 'ready=true' "$GITHUB_OUTPUT" &&
  PROMOTION_WRITE_TOKEN="${FIXTURE_CONTENTS_TOKEN:?}" python3 -I -B "$writer" write "$plan"
```

Revoke the Contents token, clear it from the shell, and remove the private
plan and output files. After an ambiguous result, check the authenticated
release head before starting a fresh verification. Record which operations
ran through the adapter instead of the workflow or CronJob.

Replaying a pre-staged correction verifies convergence only. To demonstrate
automatic recovery, capture the authenticated head before and after the writer
creates the correction. The adapter does not qualify
direct GHCR access, the in-cluster reporter's service account, CSI enrollment
or rotation, egress policy, canonical GitHub rules, or production readiness.

### Evidence template

Record the fixture alias, date/time, operator, source/tool revisions, topology,
test results, authorization checks, transport mode and teardown result. Keep
full IDs and raw reads in protected custody. In a shared record, use consistent
aliases and redacted SHA/digest prefixes; omit private repository/run URLs,
hostnames, paths, credential material and raw cluster output.

| Phase / UTC | Producer SHA, run alias/attempt, attestation result | Signed release SHA, parent, pin diff | Chart and desired/operation SHAs, sync/health | Runtime digest, rollout aliases/generation | App/Check alias, conclusion and observation times | Result / evidence gap |
| --- | --- | --- | --- | --- | --- | --- |
| Seed / second good / drift / broken / correction / rejected replay / next good | | | | | | |

The isolated results came from separate runs:

| Source | Isolated result |
| --- | --- |
| [ALE-88 / PR #122][pr-122] | Clean private install: CRDs Established, workloads ready, repeat plan unchanged, anonymous HTTP 401, and the operator could list but not sync or update the project. |
| [ALE-90 / PR #123][pr-123] | Replica drift self-healed at the same revision. Wrong destination, wrong namespace and cluster-scoped syncs were denied; unrelated identity, spec and readiness were unchanged. |
| [ALE-91 / PR #124][pr-124] | The normal writer promoted v4 as one signed pin change. A replay did not move the ref. Argo CD ran the exact v4 manifest and the reporter posted success. |
| [ALE-92 / PR #125][pr-125] | v5 crashed while v4 stayed Ready. Two matching failure observations led to one signed correction. Argo CD ran the restored image at the correction SHA, and v5 replay left the ref unchanged. In a separate run, fresh correction health allowed v6 to advance one pin. The fixture baseline was restored after both runs. |
| [ALE-93][qualification] | The healthy pair was replayed from the mirror on merged reporter `66a6e57`. Both exact revisions reached `Synced`/`Healthy` and received authenticated success checks. The public fixture ref stayed at v6; the guest baseline was restored. |

The recovery, forward release and healthy-pair replay used the exact same
test chart `sha256:fce706a3…`. Each producer entry below is a successful
reviewed push, attempt 1, with verified provenance and SPDX SBOM.

| Phase | Producer SHA | Signed release → pinned image | Native rollout and App-owned check |
| --- | --- | --- | --- |
| Healthy seed replay | `9007d705` | `710c0f5` → `sha256:59321054…` | `Synced`/`Healthy`; matching runtime digest and success. |
| Second healthy replay | `517e0827` | `6e8de97` → `sha256:d0fde5c6…` | `Synced`/`Healthy`; matching runtime digest and success. |
| Broken upgrade | `9461a692` | `e5e5c4c` → `sha256:4b4e2314…` | `Synced`/`Degraded`; exact candidate exited and timed out; two matching failure observations. |
| Correction | Restored `517e0827` | `28ab2105` → `sha256:d0fde5c6…` | `Synced`/`Healthy`; restored runtime digest and success on the new correction SHA. |
| Next good | `d1ab8ca5` | `560d1002` → `sha256:5c3b4503…` | `Synced`/`Healthy`; matching runtime digest and success. |

## Talos Sentinel owner handoff

For Talos, follow the [private release decision][private]. The [sample
decision][adr] still applies to the public rehearsal. Argo CD renders Helm;
it does not own Helm release history. A rollback of the image does not
restore data.

| Input | Talos maintainer supplies | Homelab operator configures or accepts |
| --- | --- | --- |
| Producer and review | Canonical repository, pinned workflow identity, reviewed `main` and required checks. Supply full source SHA and successful GitHub-hosted `push` run/attempt. | Pin the producer identity, verification key and reusable automation. Verify read-only access and run promotion from reviewed private delivery `main`. |
| Image and chart | Exact GHCR image name and manifest digest. Supply SLSA v1 provenance and SPDX 2.3 SBOM for that subject and digest from the same run attempt. Provide chart settings, resource inventory, digest-file input and upgrade compatibility. | Review chart source and deployment settings; select the packaged OCI chart by digest. Verify a signed healthy seed, single digest-file layout, and an independently authorized chart update path. |
| Secrets | Reference-only inventory: consumer, purpose, field/mount, lifetime and reload behavior. Do not supply workload secrets through Git or CI. | Keep the writer key in private delivery and the Checks-only reporter key in its CSI mount. Qualify rotation and denied access. Keep cluster credentials out of CI. |
| Identity and health | Workload/container names and selectors, replica model, readiness and terminal failure criteria, dependency timeouts and what counts as inconclusive. State when an older image is safe with current data. | Own destination, AppProject, RBAC/network grants and reporter App identity. Bind chart digest, release SHA, image and rollout identity to a trusted check. Qualify actual manifests and terminal behavior instead of inheriting the sample's rules. |
| Permissions and recovery | Own producer-side review, release repair, compatibility guidance and escalation contact. | Verify separate writer and reporter grants, signed history and conditional pin updates. Own pause, authenticated diagnosis, Git correction and recovery verification. Treat repository writers as trusted. |

Before advancing a pin, verify a reviewed compatibility decision for the
exact current and candidate images, selected chart and observed schema.
The candidate must support the starting schema and its migration path.
Both binaries must work throughout the rolling update and on the resulting
schema. Stop before writing if evidence is missing or stale, or if a
coordinated migration is required. Recheck compatibility before correction.

Before activation, qualify private pulls, eligible workers, [runtime
access](../services/talos/README.md), authenticated rollout health and
recovery across chart and schema changes. The sample rehearsal does not
prove live Talos delivery.

### Rehearse a private pin update

Run `python3 -B -m unittest discover -s .github/scripts -p test_private_pin.py`
from the repository root. The fixture simulates separate producer reads,
delivery reads and a single conditional Git write.

The [transaction library](../.github/scripts/private_pin.py) requires a
trusted private caller. Pin the independent seed SHA and the writer bot's
numeric user ID, which differs from the App and installation IDs. Pass the
reviewed delivery revision and the release tip observed during planning.
Serialize by release branch. Before issuing the writer token, the caller's
`authorize` function must verify fresh build evidence, current rollout
health and migration compatibility for the exact transition. Keep the
selected chart in reviewed policy.

If submission or read-back fails, pause automation. Inspect the remote
tip before retrying. A lost response can mean the commit already exists.
Confirm the GitHub signature, bot identity, single parent, source attempt
and exact one-file tree. If the tip moved unexpectedly, investigate its
history before resuming. Never force the branch back to the planned tip.

[argo]: ../services/kubernetes/ARGO-CD.md
[sample]: ../services/kubernetes/runtime/argo-cd-sample.tf
[reporter]: ../services/kubernetes/runtime/argo-cd-reporter.tf
[writer]: ../.github/scripts/argo_cd_sample_promotion.py
[promotion]: argo-cd-sample-promotion.md
[producer-contract]: argo-cd-sample-promotion.md#producer-contract
[release-ref]: ../services/kubernetes/ARGO-CD.md#use-the-protected-release-ref
[reporting]: ../services/kubernetes/ARGO-CD.md#report-the-running-release
[drift]: ../services/kubernetes/ARGO-CD.md#verify-reconciliation
[manual]: argo-cd-sample-promotion.md#investigate-or-recover-manually
[adr]: adrs/019-gitops-release-authority.md
[private]: adrs/020-private-release-authority.md
[pr-122]: https://github.com/lexedwards/homelab/pull/122
[pr-123]: https://github.com/lexedwards/homelab/pull/123
[pr-124]: https://github.com/lexedwards/homelab/pull/124
[pr-125]: https://github.com/lexedwards/homelab/pull/125
[qualification]: https://linear.app/lexedwards/issue/ALE-93/qualify-delivery-and-document-talos-onboarding
