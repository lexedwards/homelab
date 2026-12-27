resource "kubernetes_namespace_v1" "talos" {
  metadata {
    name   = "talos"
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }

  lifecycle { prevent_destroy = true }
}

resource "kubernetes_service_account_v1" "runtime" {
  metadata {
    name      = "talos-runtime"
    namespace = kubernetes_namespace_v1.talos.metadata[0].name
  }
  automount_service_account_token = false
  image_pull_secret { name = "talos-pull" }

  depends_on = [kubernetes_network_policy_v1.default_deny]
}

locals {
  runtime_files = {
    database-password = {
      secret_path = "database/static-creds/talos"
      secret_key  = "password"
    }
    webhook-secret = {
      secret_path = var.openbao.kv_api_path
      secret_key  = "webhook_secret"
    }
    "ca.pem" = {
      secret_path = var.openbao.kv_api_path
      secret_key  = "ca_pem"
    }
  }
}

module "secret_delivery" {
  source            = "../../modules/kubernetes-openbao-access"
  name              = "talos"
  openbao_endpoint  = var.openbao.endpoint
  auth_mount        = var.openbao.auth_mount
  api_audience      = var.openbao.audience
  namespace         = kubernetes_namespace_v1.talos.metadata[0].name
  service_account   = kubernetes_service_account_v1.runtime.metadata[0].name
  token_review_role = "openbao-tokenreview"
  provider_class    = "talos-files"
  files             = local.runtime_files
}

module "value_enrollment" {
  source       = "../../modules/openbao-deployment-access"
  name         = "talos"
  secret_paths = [var.openbao.kv_api_path]
}

output "value_enrollment" {
  description = "Protected writer metadata for out-of-band enrollment of the Talos KV record."
  sensitive   = true
  value       = merge(module.value_enrollment.enrollment, { address = var.openbao.endpoint })
}
