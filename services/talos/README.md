# Talos Sentinel runtime access

This root prepares the `talos` namespace for private intake. OpenTofu owns
the namespace, service account, network policies and OpenBao access. GitOps
owns the Deployment and ClusterIP Service. Applying this root starts no pods.
Use the [qualification runbook](QUALIFICATION.md) for an approved rollout.

## Prepare

1. Confirm the [CSI platform][csi], TokenReview role and secrets-ready
   Linux amd64 workers. Use the published authentication mount and API
   audience. Supply the OpenBao HTTPS origin without a trailing slash,
   credentials, path or query. The Kubernetes provider needs the installed CSI resource
   definition to plan. Confirm the [application collector][otlp] is ready.
2. Complete [PostgreSQL enrollment][db]. Use the certificate hostname for
   the reviewed chart value `databaseHost`. Verify that it resolves to
   the RFC 1918 address in `postgresql_ipv4` from each eligible worker and check the source address
   seen by PostgreSQL.
3. Copy `terraform.tfvars.example` to ignored `terraform.tfvars`. Use
   published connection metadata and one dedicated KV-v2 data API path.
   Keep `private_sender` null until the sender is approved. Restrict who
   can create pods, change labels or use service accounts in both namespaces.
   A pod creator can assume a workload identity or copy its labels.
4. Run `make init` and `make validate`. Tests use mock providers. They
   check planned rules, not enforcement on a running cluster.

## Enroll after authorization

Use canonical `main`, protected state, a trusted kubeconfig and an
administrative `VAULT_TOKEN`. Keep provider and shell tracing off. Check
for conflicting objects and policies first. For each approved root, run
`make plan`, inspect the saved plan privately and use `make apply` only
with that unchanged plan. Reconcile the Kubernetes runtime collector rule
and this root before enrolling the workload.

- Give `talos-pull` a read-only registry credential scoped to the image.
  The registry operator creates and rotates this namespaced pull Secret
  through a protected channel. OpenTofu references only its name. Verify
  an uncached pull on each eligible worker.
- Use the [enrollment procedure][enroll] with `value_enrollment`. Write
  `webhook_secret` and `ca_pem` together. Include the verified PostgreSQL
  CA certificate chain, never a private key. The writer can replace the
  record but cannot read it. OpenBao grants reads by record, so store no
  unrelated fields here. Keep recovery copies in independent custody.
- Use release name `talos`, account `talos-runtime` and class `talos-files`.
  The account has TokenReview permission for CSI authentication. Keep
  API token automount disabled. Mount the inline volume read-only at
  `/run/talos`, without `subPath` or Kubernetes Secret sync.

| File | Source | Reload |
| --- | --- | --- |
| `database-password` | `database/static-creds/talos`, field `password` | Wait for CSI refresh and verify a fresh connection |
| `ca.pem` | KV field `ca_pem` | Refresh files and roll the workload before retiring the old CA |
| `webhook-secret` | KV field `webhook_secret` | Pause deliveries, refresh files, replace all pods and coordinate the sender change |

If refresh fails, keep intake paused. Restore OpenBao and CSI access,
check the role binding and audience, then verify new mounts and fresh
database sessions. After a database restore, reconcile credentials with
the database operator before resuming. Redeliver missed events explicitly.

## Prepare the schema observer

Leave `observer` null to omit this access. To prepare it, verify Cilium
DNS policy support, the CSI platform and the [database grants][observer-db].
Set `database_host` to the reviewed PostgreSQL certificate hostname and
`kv_api_path` to a dedicated `kv/data/talos-observer/<record>` path.
Verify the hostname resolves to `postgresql_ipv4`. Keep promotion paused.

Review the plan for a separate restricted `talos-observer` namespace,
service account of the same name and `talos-observer-files` CSI class.
Restrict pod creation and account use to the trusted operator. After
approved apply, use `observer_enrollment` to write one complete record:

| Field | Mounted file |
| --- | --- |
| `app_key` | `app.pem` |
| `signing_key` | `observer.pem` |
| `ca_pem` | `ca.pem` |
| `pgpass` | `pgpass` |

Use the delivery App with a Checks-only token for the private repository.
Protect its key as a delivery administrator credential. Keep the observer's
evidence signing key independent of the App and the release signer. Supply only
the exact observer login in libpq password-file format. The CSI files are
read-only but group and world readable inside the mount. The private
workload must copy `pgpass` to a private memory-backed file with mode
`0600` before use. Replace the pod after password rotation. Enroll the
namespaced `talos-observer-pull` Secret with read access only to the
observer image. Keep API token automount disabled.

Before activation, verify DNS for the database and GitHub API, database
TLS and outbound GitHub Checks access. Verify denial of inbound traffic,
Kubernetes API access, unrelated destinations and access to the receiver
record. Confirm the receiver cannot mount observer files. To pause, stop
the private observer workload. The namespace has deletion protection.

## Qualify private access

Use disposable credentials and synthetic requests in an isolated environment.
Record outcomes only. Never print mounted contents, credentials or payloads.

1. As UID 65532, check that all three files are readable and not writable.
   Check a different account, namespace and wrong audience separately:
   each must fail to mount. Verify that the runtime cannot read another
   record, write values or administer rotation. Test password rotation
   with fresh connections and confirm the old password fails.
2. With `private_sender = null`, check that an ordinary pod cannot reach
   intake. To allow one sender, supply `namespace` and `application` in
   `private_sender`. The latter matches `app.kubernetes.io/name`. Approve
   the sender's egress separately. Verify a signed replay from that pair
   and denial with either label or namespace changed. Node probes and
   privileged port forwarding do not test pod isolation.
3. Verify DNS, verified database TLS and an OTLP/HTTP trace in Tempo.
   Check that another database host, OTLP/gRPC, direct OpenBao access
   and unrelated destinations fail. Verify an unrelated pod cannot send
   to the collector. Network policies are additive: inspect other grants
   and confirm Cilium enforcement before admitting traffic.

[csi]: ../kubernetes/SECRETS.md
[db]: ../postgresql/README.md#enroll-talos-sentinel
[observer-db]: ../postgresql/README.md#enroll-the-talos-schema-observer
[otlp]: ../kubernetes/OBSERVABILITY.md#application-otlp
[enroll]: ../../modules/openbao-deployment-access/README.md#protected-credential-operations
