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

Enroll the DNS-01 credential separately. The native solver reads a
Kubernetes Secret; the existing CSI platform does not sync Secrets.
Do not enable cluster-wide CSI sync or reuse another service's token.

The challenge self-check must see the public DNS view even when internal
DNS overrides the application suffix. DNS-01 publishes a challenge TXT
record, not a public address record. Keep the Gateway address in private DNS
and verify trusted HTTPS from LAN and tailnet clients before attaching an
application. See the [Gateway runbook][gateway].

### Enroll the DNS-01 credential

1. Use a dedicated Cloudflare token with DNS Edit and Zone Read for the
   approved zone only. Verify the token and its zone privately. Keep its value
   out of shell arguments, logs, OpenTofu and Git.
2. Set the exact `gateway_dns01_credential_path` in ignored runtime inputs.
   Review and apply a fresh canonical plan under separate authorization.
   This creates only the bounded OpenBao policies and roles. The runtime does
   not create the credential record or a Kubernetes Secret.
3. Privately export `gateway_dns01_credential_access` from the owning runtime
   root. Issue a writer and a separate reader from the named roles. For each
   token, request `ttl=900s`, `explicit_max_ttl=900s`, non-renewable and no
   default policy. Verify its returned policy and lifetime. The
   [credential guide][credentials] explains writer custody.
4. Use the writer to create the exact KV-v2 record with field `api_token` and
   create-only CAS (`cas=0`). Supply the token over stdin. If the record already
   exists, stop rather than overwrite it or fall back to the admin identity.
5. Verify Kubernetes Secret encryption at rest. Use the reader to copy only
   `api_token` into the `api-token` key in the `gateway-cloudflare-dns01`
   Secret in `envoy-gateway-system`. Use a pipe into create, not a saved Secret
   manifest or client-side apply. Stop if that Secret already exists. Revoke
   both short-lived credentials after use.

Cert-manager uses the stored Secret for renewal. The OpenBao record is the
source of truth; rotation must update the projection explicitly. An Issuer
and DNS-01 test remain separate from enrolling the token.

## Upgrade and removal

Review compatible versions and reverify the chart pin and signature before
upgrades. Keep RKE2 Helm as the only lifecycle owner. Retain CRDs until all
their consumers are removed; deleting a CRD also deletes its resources.
Do not delete the namespace or Helm release to retry a failed webhook.

[pin]: platform/cert-manager/chart.json
[support]: https://cert-manager.io/docs/releases/
[helm]: https://cert-manager.io/docs/installation/helm/
[gateway]: GATEWAY.md
[credentials]: ../../modules/openbao-deployment-access/README.md#protected-credential-operations
