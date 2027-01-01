# Private Argo CD

The Kubernetes runtime optionally installs Argo CD for Git-based application
delivery. [ADR 018][adr] explains release ownership and recovery.
[ADR 020][private] defines the private application exception. This install
leaves applications disabled by default. The optional sample uses a separate
enrolment step. Neither step provisions repository credentials or enables
notifications.

Use the [GitOps delivery rehearsal](../../docs/gitops-delivery-rehearsal.md)
to verify installation, promotion and recovery on a disposable fixture.

## Install

1. Obtain the chart archive and its `.prov` from the [pinned release][release].
   Follow [Argo Helm's provenance instructions][provenance] to obtain the
   maintainers' key. Compare its fingerprint with the upstream instructions
   and use `helm verify` with that keyring. Confirm the archive digest matches
   [the runtime pin][pin]. Keep the archive unchanged through plan and apply.
2. From `services/kubernetes/runtime`, inspect the actual controller render:

   ```bash
   helm template argocd '<verified-chart-archive>' --namespace argocd \
     --kube-version 1.36.6 --values ../platform/argo-cd/values.yaml
   ```

   Expect internal Services only, no cluster-wide RBAC grant, an empty default
   project and no active ApplicationSet controller. The runtime extracts and
   establishes the three Argo CD CRDs separately before Helm creates the project.
3. Under rollout approval, use the canonical runtime root and its existing
   state. Confirm there is no other owner for the Argo CD namespace, CRDs,
   Helm release or `kube-system/argocd` HelmChart. Check for a matching
   HelmChartConfig, which can override the saved plan's values. Stop on an
   ownership conflict.
4. Supply `cluster_api` and `argo_cd_chart_archive` through the ignored runtime
   inputs. Inspect a fresh saved plan and apply it unchanged. Expect one
   namespace, three CRDs and one native HelmChart. RKE2 owns Helm reconciliation
   and runs the workloads on eligible workers.
5. Check that the CRDs are Established and the native Helm install succeeds.
   Check rollout status for the server, repo-server, Redis and application
   controller. Inspect the installed `default` AppProject: it must have no
   allowed sources or destinations and must deny namespaced resources. Nothing
   should be enrolled. Run a fresh plan with the same input and expect no changes.

If the install Job exhausts its retry budget, inspect its conditions and logs
and fix the cause. Under rollout approval, check that the failed Job still
belongs to the `argocd` HelmChart, then delete that Job alone. The Helm controller
recreates it and keeps ownership of the release. Check the replacement Job and
workloads before proceeding; an empty OpenTofu plan does not prove readiness.

## Allow the Talos destination

Complete the platform install and [Talos runtime setup](../talos/README.md)
first. Confirm `resource.respectRBAC: strict` and check for other owners
of the local cluster registration. Argo CD uses one cluster Secret per
server. The runtime keeps the existing `argo-cd-sample` Secret name even
when only Talos uses it. An existing sample plan should show a state
address move without replacing that Secret.

With rollout approval, set `argo_cd_talos_enabled = true`. Review the
saved runtime plan. Expect a Role and RoleBinding in `talos` and a new
or updated credential-free registration for `https://kubernetes.default.svc`.
Confirm `clusterResources` is `false` and the namespace list contains only
`talos` and, if enabled, `argo-cd-sample`. When both are enabled, expect
only `list` and `watch` on Services added to the sample Role. The
[Argo CD cache](https://github.com/argoproj/argo-cd/blob/v3.6.7/gitops-engine/pkg/cache/cluster.go#L1041-L1102)
lists each permitted kind in every registered namespace. Asymmetric list
access can stop both applications from reconciling. Stop if the plan
grants Service writes in the sample or any cluster-wide access.

After applying, check the `argocd-application-controller` service account
in `argocd` can create and patch Deployments and Services in `talos`,
observe Pods and ReplicaSets, and cannot delete workloads or read Secrets
there. Deployment writes can run pods with namespace identities. Keep the
controller and Application editors trusted. Enrol the restricted AppProject
and Application separately from reviewed private delivery configuration.

Before disabling this destination, pause sync, verify no operation is in
progress and transfer or remove the private Application. Inspect the plan
for removal of Talos access only. Keep the registration while the sample
still uses it.

### Verify Talos rollout evidence

Run `python3 -B -m unittest discover -s services/kubernetes/scripts/gitops`
from the repository root. The fixtures simulate Kubernetes and GitHub.
The `talos` profile expects the reviewed chart, Git release source and
Helm settings. It reads the `talos` Application in `argocd`, the Deployment
and ClusterIP Service in `talos`, and ReplicaSets and Pods selected by
`app.kubernetes.io/instance=talos`.

Look for `talos-rollout` on the exact private release commit. Check the
reporter App ID, `talos:<release SHA>` external ID and fresh `output.text`
against the selected chart, pin and runtime identities. Success requires
the running manifest. A progress deadline failure identifies the intended
manifest, which may never have started. Require two matching fresh failure
observations before considering correction. A missing, stale or neutral
Check requires investigation. A Check alone does not authorise a write.

Use `Reporter` with `application="talos"` and the reviewed App ID and
chart digest. For an existing release, inspect the signed pin and pass
it to `private_release.verify_pinned`. This checks that its source still
belongs to producer `main`, that its recorded run attempt still qualifies
and that the signed image matches the pin. Missing or expired build
history stops automation. Use `verify` for a new candidate: it requires
the latest published stable release, even when `main` has advanced.
Both checks match the Release Please merge, manifest version, GitHub
release and tag to the signed build. Require independent review and CI
on the exact PR head before merge. Neither check selects a new deployment chart.

For private recovery, use `private_pin.correct` only after verifying both
builds, the failed rollout, the healthy parent and schema compatibility.
The transaction restores the direct parent's digest and records the
rejected source. A failed seed or failed correction requires manual
recovery. Inspect the branch after an uncertain write before retrying.

### Prepare the Talos reporter

Enable the Talos destination and verify the CSI platform first. Under
separate approval, configure the delivery GitHub App. The reporter
requests a Checks-write token for the delivery repository alone and
rejects extra permissions. A holder of the App key can still request
all installation permissions. Treat the reporter and anyone who can
change its workload as trusted delivery administrators.
Keep the public sample isolated from this installation. Use a dedicated
OpenBao record distinct from the sample and Gateway DNS credential.
OpenBao grants access to the entire record, even for a single CSI field.

Set `argo_cd_talos_reporter` in ignored runtime inputs. Copy the private
repository slug, untagged image and chart repositories, chart digest,
database hostname and ordered installation ID strings from the reviewed
delivery policy. Set `otlp_endpoint` to the policy's `otlpEndpoint` without
the trace path. The reporter checks the full trace URL on the workload.
Set `legacy_placement = true` only for the original chart that embeds
worker labels and rejects `nodeSelector`. Both modes check that the
Deployment, ReplicaSet and Pod select Linux amd64 workers with secret access.
Omit `oci://` from the chart repository. Pin a tool image
with Python 3.11 or later, OpenSSL and trusted CA certificates that the
worker can pull. Set `key_path` to the dedicated KV-v2 data path. Keep the
key itself out of OpenTofu. Leave `suspend` true.

Review the saved plan. Existing sample reporter addresses move from index
zero to `sample`. Stop if that replaces a sample resource or changes its
permissions. Expect a separate `talos-reporter` namespace and account,
outbound access only to DNS, the Kubernetes API and GitHub API, and a
read-only CSI mount. Verify the account can get only the named Application
in `argocd` and Deployment and Service in `talos`, and list Pods and
ReplicaSets in `talos`. It must not read Secrets or patch workloads.

After approved apply, use `argo_cd_talos_reporter_key_enrollment` to issue
a short-lived writer for the exact record. Enrol the key as `private_key`
through protected input. Under rollout approval, run a single Job from the
suspended CronJob and compare its Check with the observed rollout before
setting `suspend = false` in a separate plan. Keep promotion paused until
authenticated reporting is qualified. To stop reporting, suspend the
schedule and wait for active Jobs to finish. For rotation, verify a fresh
Job with the replacement key before revoking the old key.

## Enrol the sample

1. Complete the base install first. The sample plan needs the installed
   Application and AppProject CRDs to validate their schemas. If upgrading
   the base install, apply its chart values separately. Confirm that
   `argocd-cm` sets `resource.respectRBAC: strict` so the controller can skip
   kinds it cannot list without wider read permissions.
2. Under separate credential approval, register the exact Git URL from
   [`argo-cd-sample.tf`][sample-config] as an Opaque Secret in `argocd`.
   Label it `argocd.argoproj.io/secret-type: repository` and set its data fields
   `type` to `git`, `url` to that URL, and `project` to `argo-cd-sample`.
   Use a credential restricted to read-only access to that one repository.
   Keep it in protected custody outside Git and OpenTofu. Do not create a
   prefix-based `repo-creds` Secret or disable TLS verification.
3. Keep the platform enabled and set `argo_cd_sample_enabled = true` in
   the ignored runtime inputs. Review a fresh saved plan. Stop if it changes
   the base install, default project or another workload. The sample adds a
   namespace, a deny-all NetworkPolicy, a Role and its binding, a
   credential-free in-cluster destination record, an AppProject and an
   Application. Apply only the inspected plan.
4. Wait for `argo-cd-sample` to report **Synced** and **Healthy**. Confirm its
   revision is from the reviewed `main` branch and its Deployment image is
   pinned to the digest in [`release.digest`][sample-pin].

OpenTofu owns these enrolment and isolation objects. Argo CD renders the Helm
chart from Git and owns only the sample Deployment; it does not create a Helm
release. The project permits that one source, the in-cluster API and the
`argo-cd-sample` namespace, and only the namespaced Deployment kind. The
controller uses its mounted service account. The sample grant allows only
Deployment writes and read access to Pods and ReplicaSets in that namespace.
When Talos shares the registration, verify the controller can also list
and watch Services here but cannot create or patch them. Confirm both
Applications can refresh without cache or permission errors.
Use this namespace only for the sample. The sample has no application
credentials or listener, and its grant cannot write to another namespace.

### Verify reconciliation

Run the Helm render and invalid-digest checks without cluster credentials:

```bash
make -C services/kubernetes argo-cd-sample-validate
```

The chart accepts one lowercase `sha256` digest through `imageDigest`.
The Application passes the raw digest file with Helm's file parameter, not
as a values manifest. The registry and repository are fixed by the chart.

Use an approved **isolated fixture** for changes in the following checks:

1. Record the Application's Git revision, Synced/Healthy status and live
   Deployment image. Scale the sample Deployment to zero. Observe the changed
   replica field, then wait for it to return to one and the Application to
   report Synced/Healthy at the same revision.
2. Clone the Application only in the fixture and change its destination to a
   different namespace. Confirm Argo CD reports that the destination is not
   permitted. With the allowed destination restored, point a test Application
   at synthetic chart revisions that target a different namespace explicitly
   or emit a cluster-scoped object. Request sync for each revision as a fixture
   administrator. Confirm both operations fail and the forbidden changes
   are absent.
3. Compare an unrelated workload before and after the denied attempts. Its
   identity, spec and readiness must be unchanged. Use `kubectl auth can-i`
   with controller impersonation to confirm Kubernetes also denies Deployment
   writes in the unrelated namespace and the cluster-scoped write.

Self-heal corrects edits to managed fields without a new commit. Change
desired state in reviewed Git; manual cluster edits will not persist.
Automatic pruning is off, and the sync refuses a resource tracked by another
Application. No existing workload should be adopted.

### Use the protected release ref

See [ADR 019][release-authority] for the release write boundary. The default
sample reads the chart and initial pin from reviewed Git. To switch it to
automated releases, first review the GitHub rules and
verify the writer can update only the protected release ref. Bootstrap that
ref with one lowercase digest in `digests/argo-cd-sample.digest`. Confirm that
the reviewed GHCR chart and pinned image are readable from the target cluster
over verified TLS before switching.

Set `argo_cd_sample_release` in ignored runtime inputs. Supply the untagged
chart and image repositories and the reviewed chart's OCI digest. The plan
should replace the Application's single source with these ordered sources:

1. The reviewed OCI chart at its immutable digest. Its configuration fixes the
   image repository independently of the release ref.
2. The protected Homelab release ref, used only to read the digest file. This
   source has no application path and cannot supply additional manifests.

Argo CD reports those source revisions in that order. Verify the chart digest
and release commit in both the desired and operation result revisions before
treating the reported status as evidence about a release. Do not enable the
writer until the sample is healthy at its initial pin and the reporting path
is qualified.

### Report the running release

Install and verify the Secrets Store CSI platform and its OpenBao provider
before planning the reporter. The reporter needs a separate GitHub App
installed only on Homelab, with Checks write and no Contents write. Keep its
private key in a dedicated OpenBao KV-v2 record with field `private_key`.

Set `argo_cd_sample_reporter` through ignored runtime inputs. Use a reviewed
digest-pinned tool image containing Python 3 and OpenSSL. The runtime creates
an exact-record enrollment role and a read-only workload role. Use the
protected `argo_cd_reporter_key_enrollment` output to issue a short-lived
writer and enroll the key through protected input. Do not enter the key into
OpenTofu or create a Kubernetes Secret. If the record is not ready, the CSI
mount prevents the reporter from starting.

After rollout, verify the CronJob can read the specific Argo Application and
sample Deployment, and Pods and ReplicaSets only in the sample namespace.
Confirm the job's Check Run is attributed to the reporter App and is attached
to the release-ref commit. Compare its chart, release and image digests
against the Argo operation and running container identity. A missing report
is insufficient evidence to treat a release as failed.

Rotate the App key by enrolling its replacement in the same record. Verify a
subsequent job can publish a check before removing the old key from GitHub.

### Remove the sample

Review removal separately. Pause the GitHub writer and remove the reporter if
they are in use. Set `enabled = false` under `automated` in the
Application's OpenTofu declaration and apply that saved change before removing
workloads. Confirm `spec.syncPolicy.automated.enabled` is `false` and no sync is
in progress. The Application has no cascading deletion finalizer; the
controller does not have delete permission in the sample namespace.

Confirm the namespace contains only the disposable sample and no data or
unrelated workloads. Delete the sample Deployment and verify its Pods have
terminated while the deny-all policy is still in place. Remove the namespace
destruction guard in a reviewed change. Set `argo_cd_sample_enabled = false`
and clear `argo_cd_sample_release` in the same change. Inspect the saved plan and apply it only if
it removes the sample objects and leaves the base install unchanged. Verify
removal before deleting the dedicated repository Secret and revoking its
credential. To retain any workload, stop before namespace deletion and arrange
a separate ownership transfer.

## Access and rotate credentials

Use a Kubernetes identity allowed to port-forward in `argocd`. The namespace
denies ordinary inbound pod traffic to the server; there is no Gateway route,
Ingress or external Service.

```bash
kubectl --kubeconfig '<approved-kubeconfig>' -n argocd \
  port-forward --address localhost svc/argocd-server '<local-port>:https'
```

Use a matching Argo CD CLI and keep its session config in a private directory.
An authorised Kubernetes secret custodian extracts only the public
`tls.crt` field from `argocd/argocd-secret` over the verified Kubernetes API,
then passes that PEM to the operator:

```bash
(
  set -o pipefail
  umask 077
  kubectl --kubeconfig '<approved-kubeconfig>' -n argocd get secret argocd-secret \
    -o 'jsonpath={.data.tls\.crt}' | base64 --decode > '<verified-public-certificate-pem>'
)
```

Confirm the file contains a certificate before use. Do not export the Secret
as YAML or JSON. On Linux, set `SSL_CERT_FILE` for this CLI session only. Use
the same protected config and certificate for every command in the session:

```bash
local_argo() {
  SSL_CERT_FILE='<verified-public-certificate-pem>' \
    argocd --config '<protected-session-file>' "$@"
}

local_argo login 'localhost:<local-port>' --username admin
local_argo context
local_argo account get-user-info
```

On first install, use the `argocd-initial-admin-secret` password through secure
operator access. Verify the active endpoint is the port-forward and the identity
is `admin` before rotating credentials. Use `local_argo account update-password`
with interactive prompts, confirm the new password works and delete the initial
Secret. Set the `operator` password with
`local_argo account update-password --account operator`. Keep each password in
scoped OpenBao custody. Use `local_argo logout 'localhost:<local-port>'` to
revoke the admin session before logging in as `operator`.

As `operator`, confirm the application list succeeds and both permission checks
return `no`:

```bash
local_argo app list
local_argo account can-i sync applications '*'
local_argo account can-i update projects default
```

Verify that an unauthenticated request to `/api/v1/applications` is rejected
over trusted TLS. Log out and close the port-forward when finished.

Rotate passwords using the same prompts and verify the new login before retiring
the old custody record. If the server certificate changes, obtain the new public
certificate from the Kubernetes API before reconnecting. Keep passwords and
session tokens out of command arguments and logs.

## Upgrade or remove

For an upgrade, verify the new chart and review its CRDs and rendered RBAC,
network policies and Services. Follow upstream's supported version sequence,
review the saved plan and repeat rollout and access checks after apply.

Remove the sample first if it is enrolled. Before removing Argo CD, export the
non-secret Application and AppProject definitions and explicitly decide what
happens to any enrolled resources.
Application finalizers can delete managed workloads. On an empty install,
review a separate change to remove the HelmChart and its destruction guard first.
Let RKE2 finish the uninstall. Review namespace and CRD removal separately:
deleting a CRD deletes its instances cluster-wide. Preserve external password
custody until removal has been verified. Do not uninstall with direct Helm or
delete under OpenTofu while another owner is still active.

[adr]: ../../docs/adrs/018-kubernetes-gitops.md
[private]: ../../docs/adrs/020-private-release-authority.md
[release-authority]: ../../docs/adrs/019-gitops-release-authority.md
[pin]: platform/argo-cd/chart.json
[release]: https://github.com/argoproj/argo-helm/releases/tag/argo-cd-10.20.14
[provenance]: https://github.com/argoproj/argo-helm/tree/argo-cd-10.20.14#verifying-chart-provenance
[sample-config]: runtime/argo-cd-sample.tf
[sample-pin]: examples/argo-cd-sample/release.digest
