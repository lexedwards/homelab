variable "argo_cd_sample_reporter" {
  description = "Opt-in GitHub Checks reporter with a pinned tool image and exact OpenBao key record."
  type = object({
    image                  = string
    github_app_id          = number
    github_installation_id = number
    key_path               = string
  })
  sensitive = true
  default   = null

  validation {
    condition = var.argo_cd_sample_reporter == null ? true : (
      var.argo_cd_sample_release != null &&
      var.secrets_platform != null &&
      can(regex("^(ghcr\\.io|docker\\.io)/[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)+@sha256:[0-9a-f]{64}$", var.argo_cd_sample_reporter.image)) &&
      var.argo_cd_sample_reporter.github_app_id > 0 &&
      floor(var.argo_cd_sample_reporter.github_app_id) == var.argo_cd_sample_reporter.github_app_id &&
      var.argo_cd_sample_reporter.github_installation_id > 0 &&
      floor(var.argo_cd_sample_reporter.github_installation_id) == var.argo_cd_sample_reporter.github_installation_id &&
      can(regex("^kv/data/kubernetes/[a-z0-9][a-z0-9_-]*(/[a-z0-9][a-z0-9_-]*)*$", var.argo_cd_sample_reporter.key_path))
    )
    error_message = "The release reporter requires the OCI sample, Secrets Store CSI, a digest-pinned tool image, GitHub App and installation IDs, and an exact Kubernetes KV-v2 key path."
  }
}

locals {
  argo_cd_reporter_enabled = nonsensitive(var.argo_cd_sample_reporter != null)
  argo_cd_reporter_name    = "gitops-reporter"
  argo_cd_reporter_scopes  = local.argo_cd_reporter_enabled ? toset(["application", "rollout"]) : toset([])
  argo_cd_reporter_rules = {
    application = [
      { group = "argoproj.io", resources = ["applications"], resource_names = [local.argo_cd_sample], verbs = ["get"] },
    ]
    rollout = [
      { group = "apps", resources = ["deployments"], resource_names = [local.argo_cd_sample], verbs = ["get"] },
      { group = "apps", resources = ["replicasets"], resource_names = [], verbs = ["get", "list"] },
      { group = "", resources = ["pods"], resource_names = [], verbs = ["get", "list"] },
    ]
  }
}

resource "kubernetes_namespace_v1" "argo_cd_reporter" {
  count = local.argo_cd_reporter_enabled ? 1 : 0
  metadata {
    name   = local.argo_cd_reporter_name
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
}

resource "kubernetes_service_account_v1" "argo_cd_reporter" {
  count = local.argo_cd_reporter_enabled ? 1 : 0
  metadata {
    name      = local.argo_cd_reporter_name
    namespace = kubernetes_namespace_v1.argo_cd_reporter[0].metadata[0].name
  }
}

resource "kubernetes_role_v1" "argo_cd_reporter" {
  for_each = local.argo_cd_reporter_scopes
  metadata {
    name = local.argo_cd_reporter_name
    namespace = each.key == "application" ? (
      kubernetes_namespace_v1.argo_cd[0].metadata[0].name
    ) : kubernetes_namespace_v1.argo_cd_sample[0].metadata[0].name
  }
  dynamic "rule" {
    for_each = local.argo_cd_reporter_rules[each.key]
    content {
      api_groups     = [rule.value.group]
      resources      = rule.value.resources
      resource_names = rule.value.resource_names
      verbs          = rule.value.verbs
    }
  }
}

resource "kubernetes_role_binding_v1" "argo_cd_reporter" {
  for_each = local.argo_cd_reporter_scopes
  metadata {
    name      = local.argo_cd_reporter_name
    namespace = kubernetes_role_v1.argo_cd_reporter[each.key].metadata[0].namespace
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.argo_cd_reporter[each.key].metadata[0].name
  }
  subject {
    api_group = ""
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.argo_cd_reporter[0].metadata[0].name
    namespace = kubernetes_namespace_v1.argo_cd_reporter[0].metadata[0].name
  }
}

module "argo_cd_reporter_key" {
  count             = local.argo_cd_reporter_enabled ? 1 : 0
  source            = "../../../modules/kubernetes-openbao-access"
  name              = local.argo_cd_reporter_name
  auth_mount        = vault_auth_backend.kubernetes[0].path
  openbao_endpoint  = local.openbao_endpoint
  api_audience      = var.secrets_platform.api_audience
  namespace         = kubernetes_namespace_v1.argo_cd_reporter[0].metadata[0].name
  service_account   = kubernetes_service_account_v1.argo_cd_reporter[0].metadata[0].name
  provider_class    = local.argo_cd_reporter_name
  token_review_role = kubernetes_cluster_role_v1.secrets_token_review[0].metadata[0].name
  files = {
    "github-app.pem" = {
      secret_path = var.argo_cd_sample_reporter.key_path
      secret_key  = "private_key"
    }
  }
}

module "argo_cd_reporter_enrollment" {
  count        = local.argo_cd_reporter_enabled ? 1 : 0
  source       = "../../../modules/openbao-deployment-access"
  name         = local.argo_cd_reporter_name
  secret_paths = [var.argo_cd_sample_reporter.key_path]
}

output "argo_cd_reporter_key_enrollment" {
  description = "Protected metadata for issuing an exact-record enrollment writer; no GitHub key or token values."
  sensitive   = true
  value = local.argo_cd_reporter_enabled ? merge(
    module.argo_cd_reporter_enrollment[0].enrollment, { address = local.openbao_endpoint },
  ) : null
}

resource "kubernetes_manifest" "argo_cd_reporter_network" {
  count = local.argo_cd_reporter_enabled ? 1 : 0
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = local.argo_cd_reporter_name
      namespace = kubernetes_namespace_v1.argo_cd_reporter[0].metadata[0].name
    }
    spec = {
      endpointSelector = {}
      ingressDeny      = [{ fromEntities = ["all"] }]
      egress = [{
        toEntities = ["kube-apiserver"]
        toPorts = [{ ports = [
          { port = "443", protocol = "TCP" },
          { port = "6443", protocol = "TCP" },
        ] }]
        }, {
        toEndpoints = [{
          matchLabels = {
            "k8s:io.kubernetes.pod.namespace" = "kube-system"
            "k8s:k8s-app"                     = "kube-dns"
          }
        }]
        toPorts = [{
          ports = [{ port = "53", protocol = "ANY" }]
          rules = { dns = [
            { matchName = "api.github.com" },
            { matchName = "kubernetes.default.svc.cluster.local" },
          ] }
        }]
        }, {
        toFQDNs = [{ matchName = "api.github.com" }]
        toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
      }]
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
}

resource "kubernetes_config_map_v1" "argo_cd_reporter" {
  count = local.argo_cd_reporter_enabled ? 1 : 0
  metadata {
    name      = local.argo_cd_reporter_name
    namespace = kubernetes_namespace_v1.argo_cd_reporter[0].metadata[0].name
  }
  data = { "report-release.py" = file("${path.module}/../scripts/gitops/report-release.py") }
}

resource "kubernetes_manifest" "argo_cd_reporter" {
  count = local.argo_cd_reporter_enabled ? 1 : 0
  manifest = {
    apiVersion = "batch/v1"
    kind       = "CronJob"
    metadata = {
      name      = local.argo_cd_reporter_name
      namespace = kubernetes_namespace_v1.argo_cd_reporter[0].metadata[0].name
    }
    spec = {
      schedule                   = "*/2 * * * *"
      concurrencyPolicy          = "Forbid"
      startingDeadlineSeconds    = 60
      successfulJobsHistoryLimit = 1
      failedJobsHistoryLimit     = 2
      jobTemplate = {
        spec = {
          activeDeadlineSeconds = 100
          backoffLimit          = 0
          template = {
            spec = {
              serviceAccountName           = kubernetes_service_account_v1.argo_cd_reporter[0].metadata[0].name
              automountServiceAccountToken = true
              restartPolicy                = "Never"
              nodeSelector                 = { "homelab.node-restriction.kubernetes.io/secrets-ready" = "true" }
              dnsConfig                    = { options = [{ name = "ndots", value = "1" }] }
              securityContext = {
                runAsNonRoot   = true
                runAsUser      = 65532
                seccompProfile = { type = "RuntimeDefault" }
              }
              containers = [{
                name            = "reporter"
                image           = var.argo_cd_sample_reporter.image
                imagePullPolicy = "IfNotPresent"
                command         = ["python3", "-I", "-B", "/opt/gitops/report-release.py"]
                env = [for name, value in {
                  GITOPS_GITHUB_REPOSITORY      = "lexedwards/homelab"
                  GITOPS_GITHUB_APP_ID          = tostring(var.argo_cd_sample_reporter.github_app_id)
                  GITOPS_GITHUB_INSTALLATION_ID = tostring(var.argo_cd_sample_reporter.github_installation_id)
                  GITOPS_GITHUB_APP_KEY_FILE    = "/run/gitops/github-app.pem"
                  GITOPS_CHART_REPOSITORY       = local.argo_cd_oci_source
                  GITOPS_CHART_DIGEST           = var.argo_cd_sample_release.chart_digest
                  GITOPS_IMAGE_REPOSITORY       = var.argo_cd_sample_release.image_repository
                } : { name = name, value = value }]
                resources = {
                  requests = { cpu = "25m", memory = "32Mi" }
                  limits   = { cpu = "200m", memory = "128Mi" }
                }
                securityContext = {
                  allowPrivilegeEscalation = false
                  readOnlyRootFilesystem   = true
                  capabilities             = { drop = ["ALL"] }
                }
                volumeMounts = [
                  { name = "script", mountPath = "/opt/gitops", readOnly = true },
                  { name = "github", mountPath = "/run/gitops", readOnly = true },
                ]
              }]
              volumes = [
                { name = "script", configMap = { name = kubernetes_config_map_v1.argo_cd_reporter[0].metadata[0].name } },
                {
                  name = "github"
                  csi = {
                    driver           = "secrets-store.csi.k8s.io"
                    readOnly         = true
                    volumeAttributes = { secretProviderClass = local.argo_cd_reporter_name }
                  }
                },
              ]
            }
          }
        }
      }
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  depends_on = [
    kubernetes_role_binding_v1.argo_cd_reporter,
    kubernetes_manifest.argo_cd_reporter_network,
    module.argo_cd_reporter_key,
  ]
}
