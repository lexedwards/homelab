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
   default policy. Before use, run this check with each issued token as the
   active CLI credential and set `expected_policy` to its published policy name.
   The raw lookup response contains the bearer token. Never print or save it.

   ```bash
   (
     set +x
     set -o pipefail
     bao token lookup -format=json 2>/dev/null | jq -e --arg policy "$expected_policy" '
       .data |
       .policies == [$policy] and (.identity_policies // []) == [] and
       .renewable == false and
       (.ttl | type == "number" and . > 0 and . <= 900) and
       (.explicit_max_ttl | type == "number" and . > 0 and . <= 900)
     ' >/dev/null
   )
   ```

   Stop and revoke the token if this check fails. The role setting alone
   does not prove the effective cap. The [credential guide][credentials]
   explains writer custody.
4. Use the writer to create the exact KV-v2 record with field `api_token` and
   create-only CAS (`cas=0`). Supply the token over stdin. If the record already
   exists, stop rather than overwrite it or fall back to the admin identity.
5. Verify Kubernetes Secret encryption at rest. Use the reader to fetch
   `api_token` into memory. Require a successful read and a nonempty string
   before invoking Kubernetes; do not pipe an unchecked OpenBao read directly
   into Secret creation. Pass the verified value on stdin to create the
   `api-token` key in `envoy-gateway-system/gateway-cloudflare-dns01`. Do not
   save a Secret manifest or use client-side apply. Stop if that Secret
   already exists. Revoke both short-lived credentials after use.

If the KV write succeeds but Secret creation does not, keep the record.
Issue a fresh reader, verify the enrolled version, and retry only the
projection. If the Secret exists after an uncertain result, compare its
value to the record in memory and stop on a mismatch. Do not overwrite the
record or fall back to the admin identity.

### Rotate the DNS-01 credential

Cert-manager uses the stored Secret for renewal. Rotate it under separate
authorization, keeping the old Cloudflare token active until verification.

1. Verify that the current KV version and the owned Secret contain the same
   value. Record the KV version and the Secret's UID and `resourceVersion`,
   not the credential. Stop on a mismatch or unexpected owner.
2. Verify the replacement Cloudflare token. With a fresh writer, update the
   exact KV record using CAS against the observed version. With a fresh
   reader, verify the resulting version and nonempty field before using it.
3. Update only `data.api-token` in the existing Secret using JSON Patch.
   Test the observed UID and `resourceVersion` in the same patch. Keep the
   patch in memory and send it on stdin. Stop on a conflict; do not force an
   overwrite or recreate the Secret.
4. Check that the projected value matches the new record and verify a
   separately approved DNS-01 challenge before revoking the old Cloudflare
   token. Revoke the short-lived OpenBao tokens after use.

If only the KV record advanced, verify the exact new version and confirm the
Secret still holds the previous one before retrying projection. If the
projection advanced but verification fails, keep both tokens active. Restore
the former value through the same version-checked write and conditional patch
if rollback is required. Never restore a stale snapshot over new changes.

### Qualify staging issuance

Use two saved plans from the Kubernetes runtime. The second plan requires
the installed cert-manager CRDs and the separately enrolled token Secret.

1. Set `cert_manager_dns01_public_resolver` to an approved public
   DNS-over-HTTPS endpoint in ignored inputs. This changes only
   cert-manager's DNS-01 self-checks. Leave CoreDNS and client DNS unchanged.
   Review and apply the plan only if it updates the existing cert-manager
   `HelmChart` and does not request a certificate. Verify both recursive
   nameserver flags in the replacement controller and wait for it to be Ready.
   From the controller's network context or a disposable probe subject to
   the same egress rules, check that the resolver is reachable and returns
   the public DNS view for the challenge name.
2. Confirm the credential Secret exists in `envoy-gateway-system`. Check for
   existing staging Issuer, Certificate, account key and TLS Secret names.
   Check the public challenge name for existing TXT or CNAME records. Stop
   on an ownership conflict instead of adopting or deleting anything.
3. Under approval for staging DNS-01 writes, set
   `gateway_dns01_staging.hostname` to the single approved test hostname.
   Inspect the second plan. It should add only the namespaced
   `gateway-cloudflare-staging` Issuer and `gateway-check-staging`
   Certificate. The Issuer selects only that name and uses Let's Encrypt's
   staging endpoint. It does not create a public address record.
4. Verify the Issuer and Certificate are Ready. Inspect the leaf certificate
   from `gateway-check-staging-tls` for the approved name and staging
   issuer, without printing the private key. Confirm the public challenge
   TXT record disappears. Do not attach this untrusted certificate to a
   client listener.
5. After the test, withdraw and clean up the staging request as described
   below. Request separate approval before production issuance.

#### Withdraw or abort staging issuance

If issuance fails or stalls, do not create a second request. Set
`gateway_dns01_staging.request_certificate = false` without changing the
hostname. Apply a reviewed runtime plan that removes only the Certificate.
Keep the Issuer, staging account key, DNS token, resolver and cert-manager
controller available while cert-manager removes the owned Challenge and its
TXT record. Do not strip a finalizer or delete a whole TXT recordset.

Confirm the owned Challenges are gone and the public DNS view no longer
returns the test's TXT value. If cleanup stalls, stop and diagnose it with
those dependencies in place. Only then set `gateway_dns01_staging = null`
to remove the Issuer in a separate plan. Remove only the generated staging
account and TLS Secrets after confirming there are no consumers. Retain the
dedicated DNS token.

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
