# Kubernetes certificate management

The Kubernetes runtime optionally installs cert-manager and its CRDs through
RKE2 Helm. The controller, webhook, CA injector, and startup check run on
workers in a restricted namespace. The chart disables certificate creation
from Ingress and Gateway annotations. This install stage creates no Issuer
or application Certificate and uses no Cloudflare credentials.

## Prepare the controller

The [pinned chart][pin] matches the signed official OCI artifact. The
cert-manager 1.21 release is [tested on Kubernetes 1.36][support].

1. From the [vendor Helm instructions][helm], obtain the published signing
   keyring. Verify the OCI chart with `helm pull --verify`, then confirm its
   archive checksum matches the pin. Keep the archive in a protected directory
   and leave it unchanged through plan and apply.
2. Run `make validate` from `services/kubernetes/runtime`. For inspection,
   render the verified archive:

   ```bash
   helm template cert-manager '<verified-cert-manager-archive>' \
     --namespace cert-manager --kube-version 1.36.6 \
     --values ../platform/cert-manager/values.yaml
   ```

   Expect six cert-manager CRDs with retention annotations, worker-only
   workloads, and internal Services. Do not add Gateway API CRDs or release
   any other component's CRDs through this chart.
3. Under separate rollout approval, use the canonical `main` runtime root
   and its existing state. Check that the cert-manager namespace, CRDs,
   webhook configurations, releases, native `HelmChart`, and matching
   `kube-system/cert-manager` `HelmChartConfig` do not already exist. RKE2
   can merge a matching config outside the saved plan. Stop on a conflict
   rather than adopting an existing installation.
4. Set `cert_manager_chart_archive` to the absolute path to the verified
   archive in ignored runtime inputs. The runtime checks its checksum. Review
   a fresh saved plan. It should add only the namespace and native `HelmChart`.
   Apply the unchanged plan after repeating the ownership checks.
5. Verify the six CRDs are Established, the RKE2 Helm install and startup
   check succeeded, and all three Deployments are Available. Verify the
   webhook works before creating an Issuer. The webhook's internal certificate
   is not a client HTTPS certificate.

## Prepare private HTTPS

Issue a certificate for one approved test hostname before attaching n8n or
choosing a production wildcard policy. Use an explicit Certificate and a
namespaced Issuer. Qualify DNS-01 with the ACME staging server before
requesting a publicly trusted certificate. Production issuance exposes the
name in public certificate transparency logs.

Provide a dedicated Cloudflare credential scoped to the approved zone and
deliver it from OpenBao without committing the value or writing it to
OpenTofu state. The native DNS-01 solver reads a Kubernetes Secret; the
existing CSI platform does not sync Secrets. Choose and review a scoped
delivery path before enrolling a token. Do not enable cluster-wide CSI sync
or reuse another service's credential to get this install working.

The challenge self-check must see the public DNS view even when internal
DNS overrides the application suffix. DNS-01 publishes a challenge TXT
record, not a public address record. Keep the Gateway address in private DNS
and verify trusted HTTPS from LAN and tailnet clients before attaching an
application. See the [Gateway runbook][gateway].

## Upgrade and removal

Review compatible versions and reverify the chart pin and signature before
upgrades. Keep RKE2 Helm as the only lifecycle owner. Retain CRDs until all
their consumers are removed; deleting a CRD also deletes its resources.
Do not delete the namespace or Helm release to retry a failed webhook.

[pin]: platform/cert-manager/chart.json
[support]: https://cert-manager.io/docs/releases/
[helm]: https://cert-manager.io/docs/installation/helm/
[gateway]: GATEWAY.md
