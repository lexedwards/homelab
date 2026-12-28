# Kubernetes API runtime

This OpenTofu root owns post-boot platform configuration, independently of
[infrastructure](../infrastructure/README.md). Its API providers must never be a
dependency of VM recovery planning.

## Shared connection

Supply `cluster_api` with a protected administrator `kubeconfig_path` and the
reviewed stable `api_host`. For worker prerequisites, also supply `ssh_user` and
the full `workers` cohort. The latter fields come from infrastructure's privately
exported `runtime_connection`; inspect that export before use. There is no
remote-state read and no authentication fallback tied to workload-secret enablement.

Each feature is independently optional:

| Input | Owned configuration |
| --- | --- |
| `observability` | Pinned monitoring chart, bounded policies and a private [application OTLP Service](../OBSERVABILITY.md#application-otlp); exports telemetry to the warehouse |
| `secrets_platform` | CSI/provider charts, verified worker SELinux preparation/readiness labels, TokenReview role and OpenBao Kubernetes auth |
| `private_dns_forwarding` | Native CoreDNS conditional forwarding for one exact private suffix |
| `envoy_gateway` | Pinned Envoy Gateway controller and Envoy-only CRDs; no external listener |
| `private_gateway` | Envoy GatewayClass, proxy and private [HTTPS listeners](../GATEWAY.md#enable-the-n8n-listener) |
| `cert_manager_chart_archive` | [cert-manager controller and its CRDs](../CERTIFICATES.md); no issuer or application certificate |
| `gateway_dns01_credential_path` | Exact [OpenBao DNS-01 access](../CERTIFICATES.md#enroll-the-dns-01-credential); no token values or Kubernetes Secrets |
| `cert_manager_dns01_public_resolver` | Public DNS-over-HTTPS endpoint for cert-manager DNS-01 self-checks only |
| `gateway_dns01_staging` | Explicit [staging Issuer and Certificate](../CERTIFICATES.md#qualify-staging-issuance) for one approved hostname |
| `gateway_https_qualification` | Production Certificate for `gateway-check` in the approved private zone; no listener on its own |
| `gateway_n8n_https` | Separate production Certificate for `n8n` in the approved private zone, using the shared production Issuer |
| `argo_cd_chart_archive` | [Private Argo CD](../ARGO-CD.md), its CRDs and an empty default project; no enrolled applications |
| `argo_cd_sample_enabled` | [Optional GitOps sample enrolment](../ARGO-CD.md#enrol-the-sample) after Argo CD is installed, including its dedicated namespace, permissions, AppProject and Application |
| `argo_cd_talos_enabled` | [Allow the controller to reconcile Talos](../ARGO-CD.md#allow-the-talos-destination) in its existing namespace. Private delivery owns the AppProject and Application. |
| `argo_cd_sample_release` | [Protected-ref delivery](../ARGO-CD.md#use-the-protected-release-ref) for the sample, using a reviewed chart pinned by OCI digest |
| `argo_cd_sample_reporter` | [Outbound GitHub Checks reporter](../ARGO-CD.md#report-the-running-release), with its GitHub App key mounted through Secrets Store CSI |
| `argo_cd_talos_reporter` | [Independent Talos reporter](../ARGO-CD.md#prepare-the-talos-reporter). Null omits it. The configured CronJob starts suspended by default. |

Telemetry and private DNS need only the common API connection, not CSI/OpenBao
workload integration. The secret platform accepts a nonempty reviewed worker
cohort, not a fixed two-worker topology. Its additional `openbao_endpoint_file`
is the published JSON endpoint, never another service's state; administration
uses native `VAULT_TOKEN`. Worker preparation requires approved SSH trust and
checks node UIDs before/after changing only the provider directory.

## Deployment and ownership

Run `make init` and `make validate` locally. For separately authorized canonical
operations, inspect a fresh `make plan` and apply only the unchanged `PLAN_FILE`.
Feature worktrees never own live state. Confirm real chart/CRD readiness after
apply; a HelmChart object alone is not a running release.

OpenTofu owns native RKE2 HelmChart objects; RKE2 owns the releases. Do not apply
inspection exports or direct Helm writes alongside these owners. Private DNS
owns only `rke2-coredns` HelmChartConfig, not its rendered ConfigMap or release.
Keep the private forwarding resolver internal; mixed public/private resolvers
can return intermittent negative answers. Follow [DNS checks](../SECRETS.md).

Runtime has no sample applications or recovery-custody writer grants by default.
[Secret-delivery fixtures](../examples/secret-delivery/README.md) use an explicitly
invoked separate example root, only after CSI CRDs and Kata prerequisites exist.
Consuming services own their own exact secret access through shared repository
modules. [Bootstrap](../bootstrap/README.md) owns independent recovery access;
actual values and independent custody stay outside state.

## Removal and limits

Remove fixture consumers before CSI CRDs, then drain native releases before
deleting their namespaces. Destroy runtime before the API/VMs. Namespaces, shared
charts/auth mount and DNS config have destruction guards: explicitly review
removal rather than bypassing state ownership. External OpenBao/warehouse services
and stored values are not destroyed by this root.

Observability and secret-platform plans download pinned charts over verified
HTTPS and check their bytes. Envoy Gateway, cert-manager and Argo CD use locally
supplied, checksum-verified chart archives. See the [Gateway](../GATEWAY.md),
[cert-manager](../CERTIFICATES.md) and [Argo CD](../ARGO-CD.md) runbooks.
Offline mocked tests establish configuration behavior, not API/SSH authorization,
network enforcement, chart readiness or warehouse ingestion. Native chart/Alloy
inspection is separately available through the service Makefile.

See [secrets](../SECRETS.md), [observability](../OBSERVABILITY.md) and
[ADR 017](../../../docs/adrs/017-kubernetes-deployment-roots.md).
