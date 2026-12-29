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

variable "argo_cd_talos_reporter" {
  description = "Optional independent Talos Checks reporter. Supply reviewed private release settings and the key record path only."
  type = object({
    image                  = string
    github_app_id          = number
    github_installation_id = number
    key_path               = string
    github_repository      = string
    chart_repository       = string
    chart_digest           = string
    image_repository       = string
    database_host          = string
    otlp_endpoint          = string
    legacy_placement       = optional(bool, false)
    installation_ids       = list(string)
    suspend                = optional(bool, true)
  })
  sensitive = true
  default   = null

  validation {
    condition = var.argo_cd_talos_reporter == null ? true : (
      var.argo_cd_talos_enabled && var.secrets_platform != null &&
      can(regex("^(ghcr\\.io|docker\\.io)/[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)+@sha256:[0-9a-f]{64}$", var.argo_cd_talos_reporter.image)) &&
      alltrue([for id in [var.argo_cd_talos_reporter.github_app_id, var.argo_cd_talos_reporter.github_installation_id] :
        can(regex("^[1-9][0-9]{0,19}$", tostring(id)))
      ]) &&
      can(regex("^kv/data/kubernetes/[a-z0-9][a-z0-9_-]*(/[a-z0-9][a-z0-9_-]*)*$", var.argo_cd_talos_reporter.key_path)) &&
      var.argo_cd_talos_reporter.key_path != var.gateway_dns01_credential_path &&
      (var.argo_cd_sample_reporter == null ? true : (
        var.argo_cd_sample_reporter.key_path != var.argo_cd_talos_reporter.key_path &&
        var.argo_cd_sample_reporter.github_app_id != var.argo_cd_talos_reporter.github_app_id &&
        var.argo_cd_sample_reporter.github_installation_id != var.argo_cd_talos_reporter.github_installation_id
      ))
    )
    error_message = "Enable the Talos destination and CSI platform. Pin the tool image and use a dedicated App, installation and key record separate from the sample and Gateway."
  }

  validation {
    condition = var.argo_cd_talos_reporter == null ? true : (
      can(regex("^[a-z0-9]+([._-][a-z0-9]+)*/[a-z0-9]+([._-][a-z0-9]+)*$", var.argo_cd_talos_reporter.github_repository)) &&
      var.argo_cd_talos_reporter.github_repository != "lexedwards/homelab" &&
      alltrue([for repo in [var.argo_cd_talos_reporter.chart_repository, var.argo_cd_talos_reporter.image_repository] :
        can(regex("^ghcr\\.io/[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)+$", repo))
      ]) &&
      can(regex("^sha256:[0-9a-f]{64}$", var.argo_cd_talos_reporter.chart_digest)) &&
      can(regex("^http://[a-z0-9.-]{1,253}:4318$", var.argo_cd_talos_reporter.otlp_endpoint)) &&
      alltrue([for label in split(".", trimsuffix(trimprefix(var.argo_cd_talos_reporter.otlp_endpoint, "http://"), ":4318")) :
        can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", label))
      ]) &&
      length(var.argo_cd_talos_reporter.database_host) <= 253 &&
      alltrue([for label in split(".", var.argo_cd_talos_reporter.database_host) :
        can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", label))
      ]) &&
      length(var.argo_cd_talos_reporter.installation_ids) > 0 &&
      length(distinct(var.argo_cd_talos_reporter.installation_ids)) == length(var.argo_cd_talos_reporter.installation_ids) &&
      alltrue([for id in var.argo_cd_talos_reporter.installation_ids : can(regex("^[1-9][0-9]{0,17}$", id))])
    )
    error_message = "Supply the private delivery repository, untagged GHCR sources, pinned chart digest and reviewed Helm settings."
  }
}

locals {
  reporter_profiles = {
    sample = var.argo_cd_sample_reporter
    talos  = var.argo_cd_talos_reporter
  }
  reporter_names = { sample = "gitops-reporter", talos = "talos-reporter" }
  reporter_environment = {
    sample = var.argo_cd_sample_release == null ? null : {
      GITOPS_GITHUB_REPOSITORY = "lexedwards/homelab"
      GITOPS_CHART_REPOSITORY  = local.argo_cd_oci_source
      GITOPS_CHART_DIGEST      = var.argo_cd_sample_release.chart_digest
      GITOPS_IMAGE_REPOSITORY  = var.argo_cd_sample_release.image_repository
    }
    talos = var.argo_cd_talos_reporter == null ? null : {
      GITOPS_APPLICATION       = "talos"
      GITOPS_GITHUB_REPOSITORY = var.argo_cd_talos_reporter.github_repository
      GITOPS_CHART_REPOSITORY  = "oci://${var.argo_cd_talos_reporter.chart_repository}"
      GITOPS_CHART_DIGEST      = var.argo_cd_talos_reporter.chart_digest
      GITOPS_IMAGE_REPOSITORY  = var.argo_cd_talos_reporter.image_repository
      GITOPS_HELM_VALUES = jsonencode(merge({
        databaseHost    = var.argo_cd_talos_reporter.database_host
        otlpEndpoint    = var.argo_cd_talos_reporter.otlp_endpoint
        installationIds = var.argo_cd_talos_reporter.installation_ids
        }, var.argo_cd_talos_reporter.legacy_placement ? {} : {
        nodeSelector = {
          "homelab.io/role"                                      = "worker"
          "homelab.node-restriction.kubernetes.io/secrets-ready" = "true"
        }
      }))
    }
  }
  reporters = { for key, name in local.reporter_names : key => name
    if nonsensitive(local.reporter_profiles[key] != null)
  }
  reporter_scopes = merge([for key, name in local.reporters : {
    for scope in ["application", "rollout"] : (key == "sample" ? scope : "talos-${scope}") => {
      profile = key
      scope   = scope
      name    = name
    }
  }]...)
  reporter_rules = { for key in keys(local.reporters) : key => {
    application = [
      { group = "argoproj.io", resources = ["applications"], resource_names = [key == "sample" ? local.argo_cd_sample : "talos"], verbs = ["get"] },
    ]
    rollout = concat([
      { group = "apps", resources = ["deployments"], resource_names = [key == "sample" ? local.argo_cd_sample : "talos"], verbs = ["get"] },
      { group = "apps", resources = ["replicasets"], resource_names = [], verbs = key == "sample" ? ["get", "list"] : ["list"] },
      { group = "", resources = ["pods"], resource_names = [], verbs = key == "sample" ? ["get", "list"] : ["list"] },
      ], key == "talos" ? [
      { group = "", resources = ["services"], resource_names = ["talos"], verbs = ["get"] },
    ] : [])
  } }
}

moved {
  from = kubernetes_namespace_v1.argo_cd_reporter[0]
  to   = kubernetes_namespace_v1.argo_cd_reporter["sample"]
}
moved {
  from = kubernetes_service_account_v1.argo_cd_reporter[0]
  to   = kubernetes_service_account_v1.argo_cd_reporter["sample"]
}
moved {
  from = module.argo_cd_reporter_key[0]
  to   = module.argo_cd_reporter_key["sample"]
}
moved {
  from = module.argo_cd_reporter_enrollment[0]
  to   = module.argo_cd_reporter_enrollment["sample"]
}
moved {
  from = kubernetes_manifest.argo_cd_reporter_network[0]
  to   = kubernetes_manifest.argo_cd_reporter_network["sample"]
}
moved {
  from = kubernetes_config_map_v1.argo_cd_reporter[0]
  to   = kubernetes_config_map_v1.argo_cd_reporter["sample"]
}
moved {
  from = kubernetes_manifest.argo_cd_reporter[0]
  to   = kubernetes_manifest.argo_cd_reporter["sample"]
}

resource "kubernetes_namespace_v1" "argo_cd_reporter" {
  for_each = local.reporters
  metadata {
    name   = each.value
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
}

resource "kubernetes_service_account_v1" "argo_cd_reporter" {
  for_each = local.reporters
  metadata {
    name      = each.value
    namespace = kubernetes_namespace_v1.argo_cd_reporter[each.key].metadata[0].name
  }
}

resource "kubernetes_role_v1" "argo_cd_reporter" {
  for_each = local.reporter_scopes
  metadata {
    name = each.value.name
    namespace = each.value.scope == "application" ? (
      kubernetes_namespace_v1.argo_cd[0].metadata[0].name
    ) : each.value.profile == "talos" ? "talos" : kubernetes_namespace_v1.argo_cd_sample[0].metadata[0].name
  }
  dynamic "rule" {
    for_each = local.reporter_rules[each.value.profile][each.value.scope]
    content {
      api_groups     = [rule.value.group]
      resources      = rule.value.resources
      resource_names = rule.value.resource_names
      verbs          = rule.value.verbs
    }
  }
}

resource "kubernetes_role_binding_v1" "argo_cd_reporter" {
  for_each = local.reporter_scopes
  metadata {
    name      = each.value.name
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
    name      = kubernetes_service_account_v1.argo_cd_reporter[each.value.profile].metadata[0].name
    namespace = kubernetes_namespace_v1.argo_cd_reporter[each.value.profile].metadata[0].name
  }
}

module "argo_cd_reporter_key" {
  for_each          = local.reporters
  source            = "../../../modules/kubernetes-openbao-access"
  name              = each.value
  auth_mount        = vault_auth_backend.kubernetes[0].path
  openbao_endpoint  = local.openbao_endpoint
  api_audience      = var.secrets_platform.api_audience
  namespace         = kubernetes_namespace_v1.argo_cd_reporter[each.key].metadata[0].name
  service_account   = kubernetes_service_account_v1.argo_cd_reporter[each.key].metadata[0].name
  provider_class    = each.value
  token_review_role = kubernetes_cluster_role_v1.secrets_token_review[0].metadata[0].name
  files = {
    "github-app.pem" = {
      secret_path = local.reporter_profiles[each.key].key_path
      secret_key  = "private_key"
    }
  }
}

module "argo_cd_reporter_enrollment" {
  for_each     = local.reporters
  source       = "../../../modules/openbao-deployment-access"
  name         = each.value
  secret_paths = [local.reporter_profiles[each.key].key_path]
}

output "argo_cd_reporter_key_enrollment" {
  description = "Protected metadata for issuing an exact-record enrollment writer; no GitHub key or token values."
  sensitive   = true
  value = contains(keys(local.reporters), "sample") ? merge(
    module.argo_cd_reporter_enrollment["sample"].enrollment, { address = local.openbao_endpoint },
  ) : null
}

output "argo_cd_talos_reporter_key_enrollment" {
  description = "Protected metadata for the Talos reporter key enrollment role."
  sensitive   = true
  value = contains(keys(local.reporters), "talos") ? merge(
    module.argo_cd_reporter_enrollment["talos"].enrollment, { address = local.openbao_endpoint },
  ) : null
}

resource "kubernetes_manifest" "argo_cd_reporter_network" {
  for_each = local.reporters
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = each.value
      namespace = kubernetes_namespace_v1.argo_cd_reporter[each.key].metadata[0].name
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
  for_each = local.reporters
  metadata {
    name      = each.value
    namespace = kubernetes_namespace_v1.argo_cd_reporter[each.key].metadata[0].name
  }
  data = { "report-release.py" = file("${path.module}/../scripts/gitops/report-release.py") }
}

resource "kubernetes_manifest" "argo_cd_reporter" {
  for_each = local.reporters
  manifest = {
    apiVersion = "batch/v1"
    kind       = "CronJob"
    metadata = {
      name      = each.value
      namespace = kubernetes_namespace_v1.argo_cd_reporter[each.key].metadata[0].name
    }
    spec = merge(each.key == "talos" ? { suspend = var.argo_cd_talos_reporter.suspend } : {}, {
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
              serviceAccountName           = kubernetes_service_account_v1.argo_cd_reporter[each.key].metadata[0].name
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
                image           = local.reporter_profiles[each.key].image
                imagePullPolicy = "IfNotPresent"
                command         = ["python3", "-I", "-B", "/opt/gitops/report-release.py"]
                env = [for name, value in merge(local.reporter_environment[each.key], {
                  GITOPS_GITHUB_APP_ID          = tostring(local.reporter_profiles[each.key].github_app_id)
                  GITOPS_GITHUB_INSTALLATION_ID = tostring(local.reporter_profiles[each.key].github_installation_id)
                  GITOPS_GITHUB_APP_KEY_FILE    = "/run/gitops/github-app.pem"
                }) : { name = name, value = value }]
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
                { name = "script", configMap = { name = kubernetes_config_map_v1.argo_cd_reporter[each.key].metadata[0].name } },
                {
                  name = "github"
                  csi = {
                    driver           = "secrets-store.csi.k8s.io"
                    readOnly         = true
                    volumeAttributes = { secretProviderClass = each.value }
                  }
                },
              ]
            }
          }
        }
      }
    })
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
