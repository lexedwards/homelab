# Private Argo CD

The Kubernetes runtime optionally installs Argo CD for Git-based application
delivery. [ADR 018][adr] explains release ownership and recovery. This install
does not enrol applications, configure a repository credential or enable
notifications.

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
   controller. Nothing should be enrolled. Run a fresh plan with the same input
   and expect no changes.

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
as YAML or JSON.
Use the PEM with `--server-crt`; `--skip-test-tls` skips the CLI's separate
preflight probe, while the actual login checks the certificate.

```bash
argocd --config '<protected-session-file>' login 'localhost:<local-port>' \
  --username admin --server-crt '<verified-public-certificate-pem>' --skip-test-tls
```

On first install, use the `argocd-initial-admin-secret` password through secure
operator access. Rotate it with `argocd account update-password` using interactive
prompts, confirm the new password works and delete the initial Secret. Set the
`operator` password with `argocd account update-password --account operator`.
Keep each password in scoped OpenBao custody and use the `operator` login for
routine inspection. Confirm `argocd app list` succeeds when logged in and that
an unauthenticated request to `/api/v1/applications` is rejected. Log out and
close the port-forward when finished.

Rotate passwords using the same prompts and verify the new login before retiring
the old custody record. If the server certificate changes, obtain the new public
certificate from the Kubernetes API before reconnecting. Keep passwords and
session tokens out of command arguments and logs.

## Upgrade or remove

For an upgrade, verify the new chart and review its CRDs and rendered RBAC,
network policies and Services. Follow upstream's supported version sequence,
review the saved plan and repeat rollout and access checks after apply.

Before removing Argo CD, export the non-secret Application and AppProject
definitions and explicitly decide what happens to any enrolled resources.
Application finalizers can delete managed workloads. On an empty install,
review a separate change to remove the HelmChart and its destruction guard first.
Let RKE2 finish the uninstall. Review namespace and CRD removal separately:
deleting a CRD deletes its instances cluster-wide. Preserve external password
custody until removal has been verified. Do not uninstall with direct Helm or
delete under OpenTofu while another owner is still active.

[adr]: ../../docs/adrs/018-kubernetes-gitops.md
[pin]: platform/argo-cd/chart.json
[release]: https://github.com/argoproj/argo-helm/releases/tag/argo-cd-10.20.14
[provenance]: https://github.com/argoproj/argo-helm/tree/argo-cd-10.20.14#verifying-chart-provenance
