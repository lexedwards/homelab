variable "observer" {
  description = "Optional schema observer database hostname and dedicated KV-v2 data record. Null omits observer access."
  type        = object({ database_host = string, kv_api_path = string })
  sensitive   = true
  default     = null

  validation {
    condition = var.observer == null ? true : try(
      var.observer.kv_api_path != var.openbao.kv_api_path &&
      can(regex("^kv/data/talos-observer/[a-z0-9][a-z0-9_-]*$", var.observer.kv_api_path)) &&
      var.observer.database_host != "api.github.com" &&
      length(var.observer.database_host) <= 253 &&
      alltrue([for label in split(".", var.observer.database_host) :
        can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", label))
      ]), false
    )
    error_message = "Use the verified database hostname and a separate kv/data/talos-observer/<record> path."
  }
}

locals {
  observer_count = nonsensitive(var.observer == null) ? 0 : 1
  observer_name  = "talos-observer"
}

resource "kubernetes_namespace_v1" "observer" {
  count = local.observer_count
  metadata {
    name   = local.observer_name
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_network_policy_v1" "observer_deny" {
  count = local.observer_count
  metadata {
    name      = "default-deny"
    namespace = kubernetes_namespace_v1.observer[0].metadata[0].name
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
  }
}

resource "kubernetes_manifest" "observer_network" {
  count = local.observer_count
  manifest = {
    apiVersion = "cilium.io/v2"
    kind       = "CiliumNetworkPolicy"
    metadata = {
      name      = local.observer_name
      namespace = kubernetes_namespace_v1.observer[0].metadata[0].name
    }
    spec = {
      endpointSelector = { matchLabels = { "k8s:io.cilium.k8s.policy.serviceaccount" = local.observer_name } }
      egress = [{
        toEndpoints = [{ matchLabels = {
          "k8s:io.kubernetes.pod.namespace" = "kube-system"
          "k8s:k8s-app"                     = "kube-dns"
        } }]
        toPorts = [{
          ports = [{ port = "53", protocol = "ANY" }]
          rules = { dns = [{ matchName = "api.github.com" }, { matchName = var.observer.database_host }] }
        }]
        }, {
        toFQDNs = [{ matchName = "api.github.com" }]
        toPorts = [{ ports = [{ port = "443", protocol = "TCP" }] }]
        }, {
        toCIDR  = ["${var.postgresql_ipv4}/32"]
        toPorts = [{ ports = [{ port = "5432", protocol = "TCP" }] }]
      }]
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
}

resource "kubernetes_service_account_v1" "observer" {
  count = local.observer_count
  metadata {
    name      = local.observer_name
    namespace = kubernetes_namespace_v1.observer[0].metadata[0].name
  }
  automount_service_account_token = false
  image_pull_secret { name = "talos-observer-pull" }
  depends_on = [
    kubernetes_network_policy_v1.observer_deny,
    kubernetes_manifest.observer_network,
  ]
}

module "observer_access" {
  count             = local.observer_count
  source            = "../../modules/kubernetes-openbao-access"
  name              = local.observer_name
  openbao_endpoint  = var.openbao.endpoint
  auth_mount        = var.openbao.auth_mount
  api_audience      = var.openbao.audience
  namespace         = kubernetes_namespace_v1.observer[0].metadata[0].name
  service_account   = kubernetes_service_account_v1.observer[0].metadata[0].name
  token_review_role = "openbao-tokenreview"
  provider_class    = "talos-observer-files"
  files = { for name, field in {
    "app.pem"      = "app_key"
    "observer.pem" = "signing_key"
    "ca.pem"       = "ca_pem"
    "pgpass"       = "pgpass"
  } : name => { secret_path = var.observer.kv_api_path, secret_key = field } }
}

module "observer_enrollment" {
  count        = local.observer_count
  source       = "../../modules/openbao-deployment-access"
  name         = local.observer_name
  secret_paths = [var.observer.kv_api_path]
}

output "observer_enrollment" {
  description = "Protected writer metadata for the observer record only."
  sensitive   = true
  value       = local.observer_count == 0 ? null : merge(module.observer_enrollment[0].enrollment, { address = var.openbao.endpoint })
}
