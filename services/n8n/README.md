# n8n

n8n runs on RKE2 as one replica with an external Code-node runner and the
shared PostgreSQL database. This root owns the release, retained claim, network
policy, and n8n-specific OpenBao authorization. It does not install PostgreSQL,
Redis, a Gateway, or a public endpoint.

## Prepare

1. Confirm the Kubernetes API, [OpenBao CSI platform][csi], and a StorageClass
   with the `Retain` policy. The workload schedules only on workers that the
   platform labels `secrets-ready`. The application identity must be able to
   write to the volume. For NFS, check the [backend ownership guidance][nfs];
   do not relax root-squash or make the export world-writable to fix permissions.
2. Confirm the PostgreSQL `n8n` login owns only its application database and
   OpenBao serves its password at `database/static-creds/n8n`. Use the deployed
   PostgreSQL 19 server. Verify TLS and migrations before routing traffic; local
   acceptance does not change the upstream support policy.
3. Copy `terraform.tfvars.example` to ignored `terraform.tfvars`. Use published
   connection metadata, not another root's state. For PostgreSQL, supply the
   certificate hostname and the corresponding IPv4 destination. Verify the
   source PostgreSQL sees from each eligible worker.
4. Verify the [official chart][chart] publisher and download the archive to a
   protected directory. Keep it unchanged through plan and apply. The root also
   checks the archive against `chart.sha256`.

   ```bash
   cosign verify \
     ghcr.io/n8n-io/n8n-helm-chart/n8n@sha256:142b14d8cdcae9e1fd41d0004deed26f23a11da7c94e064439d594687840d5a1 \
     --certificate-identity 'https://github.com/n8n-io/n8n-hosting/.github/workflows/release.yml@refs/heads/main' \
     --certificate-oidc-issuer https://token.actions.githubusercontent.com
   helm pull oci://ghcr.io/n8n-io/n8n-helm-chart/n8n --version 2.0.0 \
     --destination '<protected-directory>'
   ```

5. Run local validation. Rendering requires Helm and Python 3 with PyYAML.
   `VALUES` optionally supplies a protected overlay for render inspection only.

   ```bash
   tofu init -backend=false
   make validate
   make render CHART='<path-to-n8n-2.0.0.tgz>'
   ```

## Deploy

Use canonical `main` and its protected state for separately authorized changes.
For each stage, run `make plan`, inspect the saved plan privately, and apply the
unchanged plan with `make apply`. Use the protected kubeconfig and inject
`VAULT_TOKEN` from the trusted administrative identity. The value writer cannot
plan or apply this root. Keep provider and shell tracing off.

1. Leave `launch = false` and `private_gateway = null`. Check for existing
   objects first; do not adopt a namespace, release, role, or claim implicitly.
   The first apply creates the namespace, service account, network policy,
   storage claim, and OpenBao definitions. It does not start n8n.
2. Use the [protected enrollment procedure][enrollment] with the root's
   `value_enrollment` output. Enroll one KV-v2 record with `encryption_key` and
   `runner_token`. Generate independent high-entropy values and keep the
   encryption key in independent recovery custody. Keep values out of arguments,
   history, Kubernetes Secrets, and OpenTofu. If the record or data already
   exists, stop and verify custody rather than regenerating the encryption key.
   Do not copy the PostgreSQL password to KV.
3. Set `chart_archive` to the verified archive path and `launch = true`. Keep
   the private route off for the initial checks. OpenTofu's Helm provider is
   the only release owner; it applies the official chart with `post-render.py`.
   Do not create another release through RKE2 or the Helm CLI.
4. Verify that the claim binds, both containers become Ready, and
   `/healthz/readiness` succeeds. Confirm verified PostgreSQL TLS and migrations
   from the workload side. Use loopback-only `kubectl port-forward` to the
   `n8n-main` Service for owner enrollment and a Code-node smoke test. The
   chart's Helm test checks liveness, not database readiness.
5. After the platform qualifies trusted HTTPS, follow
   [Attach private HTTPS](#attach-private-https). Leave the route off until then.

By default, egress permits cluster DNS, the PostgreSQL destination and the
private [application OTLP receiver][application-otlp].
Use `integration_https_cidrs` for approved HTTPS destinations. For a trusted
instance, `allow_unrestricted_egress = true` lets n8n reach any destination
and port, including private networks and telemetry endpoints. It does not
change ingress or expose the task broker. Plan and apply the NetworkPolicy
change only. Set the flag back to `false` to restore restricted egress.

If the first install fails readiness, Helm tries to remove only the failed
release and its release history. Check that it is gone before retrying. The
namespace, claim, and OpenBao access are not managed by Helm and stay in place.
PostgreSQL changes are not rolled back. Inspect migrations and fix the startup
failure before reviewing a fresh plan. If Helm could not finish cleanup, stop
and inspect release ownership rather than deleting Helm history or stored data
to force a retry.

## Enable workflow tracing

After the platform deploys the [application OTLP receiver][application-otlp]
and the n8n NetworkPolicy is applied, open **Settings > OpenTelemetry**. Enable
tracing and enter `http://observability-otlp.observability-system.svc.cluster.local:4318`
as the endpoint. Use **HTTP/protobuf** and keep the default trace path
(`/v1/traces`). Select **Send test trace** and confirm the span appears in Tempo
before saving. No unrestricted egress or warehouse credentials are needed.

## Attach private HTTPS

1. Wait for the [exact n8n listener][gateway] to be Programmed. Set
   `private_gateway` to that listener, its hostname, and the exact namespace
   and labels of the Envoy dataplane pods. A host-network or external proxy
   does not match the pod selector.
2. Review a saved plan that updates only the Helm release and n8n NetworkPolicy.
   The chart adds the HTTPRoute and uses its hostname for the editor and
   webhook URLs. This change can restart the n8n pod; leave the release version,
   storage, database, and OpenBao configuration unchanged.
3. Verify `Accepted` and `ResolvedRefs` on the route, readiness over HTTPS,
   and the HTTPS editor and webhook base URLs. Test against the reserved IP
   with the approved hostname and normal TLS verification before publishing
   DNS. Verify anonymous workflow access is denied and another namespace
   cannot connect directly to the backend.
4. From the separate `services/n8n/dns` root on canonical `main`, configure
   the approved private zone and reserved Gateway IP using ignored inputs.
   Supply `TECHNITIUM_API_TOKEN` with View, Modify, and Delete on the approved
   zone for publication and rollback. A record-only token can limit these
   permissions to that zone; no global administration is needed. Run `tofu init` and
   `tofu plan -out=deployment.tfplan`. Expect one private A record only.
   Check the authoritative private resolver for conflicts immediately before
   applying the saved plan. This root does not access Kubernetes, OpenBao, or
   other state. The DNS service owns the zone.
5. Verify normal DNS and trusted HTTPS from the LAN and a tailnet client on
   the qualified DNS path. If the tailnet relies on the internal exit node for
   private DNS, select it for this check. The private record does not make
   webhooks reachable to public callers.

To withdraw access, remove the private record through its DNS state, then
set `private_gateway = null` in the n8n root to remove the route and ingress
rule. Keep the application and its data in place. Follow the Gateway procedure
only if also withdrawing the platform listener and certificate.

## Data and operations

| Data | Owner and recovery |
| --- | --- |
| Workflows, account data, encrypted credentials, execution metadata | Shared PostgreSQL via pgBackRest |
| Filesystem payloads | Dedicated n8n claim on a retained volume; `Retain` is not a backup |
| Local settings | Ephemeral pod volume. n8n writes a copy of the encryption key here; the claim is mounted separately for payloads only |
| Credential encryption key | OpenBao and independent custody; restore the original key with the database |
| Runner token and database password | OpenBao; reconcile access separately from database restore |

The official chart supports an encryption-key file but expects Kubernetes
Secret references for the other two credentials. The release-local renderer
replaces those references with CSI delivery. The main container reads files;
the runner mounts only its token. The renderer rejects changes to the expected
workload or Secret references instead of falling back to Secret sync.

Verify a permitted polling workflow, an authenticated webhook with a denied
anonymous request, and a Code-node execution. Replace the pod and verify that
a saved workflow, credential, and payload persist and the credential decrypts.
Coordinate PostgreSQL password rotation with controlled pod replacement, then
verify a fresh TLS connection with the new password and denial of the old one.
A CSI refresh or a surviving connection does not prove reload.

Before upgrading, back up the database, original key, and payload volume.
Reverify the chart signature, archive pin, rendered mounts, and database
readiness. Helm may roll back Kubernetes resources on a failed upgrade, but
cannot undo migrations or restore volume contents. Check database compatibility
before returning the service to clients.
Do not delete the namespace or claim to retry a failed release. Recovery is
unverified until a drill restores the database, matching key, and payloads
together.

```mermaid
flowchart LR
    clients["Approved LAN / tailnet clients"] --> gateway["Private HTTPS Gateway"]
    gateway --> app["n8n main"]
    app <-->|"Pod-local broker"| runner["Code-node runner"]
    app -->|"Verified TLS"| pg[("Shared PostgreSQL")]
    app --> volume[("Retained payload volume")]
    bao["OpenBao"] -->|"CSI files"| app
    bao -->|"Runner token only"| runner
```

[chart]: https://docs.n8n.io/deploy/host-n8n/install-options/install-with-helm
[gateway]: ../kubernetes/GATEWAY.md#enable-the-n8n-listener
[application-otlp]: ../kubernetes/OBSERVABILITY.md#application-otlp
[csi]: ../kubernetes/SECRETS.md
[nfs]: ../kubernetes/NFS.md#ownership-and-access
[enrollment]: ../../modules/openbao-deployment-access/README.md#protected-credential-operations
