locals {
  chart_sha256      = trimspace(file("${path.module}/chart.sha256"))
  namespace         = "n8n"
  service           = "n8n"
  http_port         = 5678
  postgres_port     = 5432
  postgres_identity = "n8n"
  gateway_enabled   = var.launch && nonsensitive(var.private_gateway != null)

  chart_configuration = merge({
    database = {
      host     = var.postgresql.hostname
      port     = local.postgres_port
      database = local.postgres_identity
      user     = local.postgres_identity
    }
    }, local.gateway_enabled ? {
    httpRoute = {
      enabled = true
      parentRefs = [{
        name        = var.private_gateway.name
        namespace   = var.private_gateway.namespace
        sectionName = var.private_gateway.listener
      }]
      hostnames = [var.private_gateway.hostname]
    }
  } : {})
}

resource "kubernetes_namespace_v1" "n8n" {
  metadata {
    name = local.namespace
    labels = {
      "pod-security.kubernetes.io/enforce" = "restricted"
    }
  }

  lifecycle { prevent_destroy = true }
}

resource "kubernetes_service_account_v1" "n8n" {
  metadata {
    name      = "n8n-runtime"
    namespace = kubernetes_namespace_v1.n8n.metadata[0].name
  }
  automount_service_account_token = false
}

module "secret_delivery" {
  source            = "../../modules/kubernetes-openbao-access"
  name              = "n8n"
  openbao_endpoint  = var.openbao.endpoint
  auth_mount        = var.openbao.auth_mount
  api_audience      = var.openbao.audience
  namespace         = kubernetes_namespace_v1.n8n.metadata[0].name
  service_account   = kubernetes_service_account_v1.n8n.metadata[0].name
  token_review_role = "openbao-tokenreview"
  provider_class    = "n8n-files"
  files = {
    database-password = {
      secret_path = "database/static-creds/${local.postgres_identity}"
      secret_key  = "password"
    }
    encryption-key = {
      secret_path = var.openbao.kv_api_path
      secret_key  = "encryption_key"
    }
    runner-token = {
      secret_path = var.openbao.kv_api_path
      secret_key  = "runner_token"
    }
  }
}

module "value_enrollment" {
  source       = "../../modules/openbao-deployment-access"
  name         = "n8n"
  secret_paths = [var.openbao.kv_api_path]
}

output "value_enrollment" {
  description = "Non-secret metadata for the exact-record writer. Actual values must be enrolled out of band."
  sensitive   = true
  value       = merge(module.value_enrollment.enrollment, { address = var.openbao.endpoint })
}

data "kubernetes_storage_class_v1" "data" {
  metadata { name = var.storage_class_name }
}

resource "kubernetes_persistent_volume_claim_v1" "data" {
  metadata {
    name      = "n8n-data"
    namespace = kubernetes_namespace_v1.n8n.metadata[0].name
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = data.kubernetes_storage_class_v1.data.metadata[0].name
    resources {
      requests = { storage = var.storage_size }
    }
  }
  wait_until_bound = false

  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = data.kubernetes_storage_class_v1.data.reclaim_policy == "Retain"
      error_message = "n8n must use a StorageClass with Retain reclaim policy."
    }
  }
}

resource "helm_release" "n8n" {
  count = var.launch ? 1 : 0

  name        = local.service
  namespace   = kubernetes_namespace_v1.n8n.metadata[0].name
  chart       = var.chart_archive
  version     = "2.0.0"
  values      = [file("${path.module}/values.yaml"), yamlencode(local.chart_configuration)]
  atomic      = true
  wait        = true
  timeout     = 600
  max_history = 5

  description = "n8n with OpenBao files (${filesha256("${path.module}/post-render.py")})"

  postrender = {
    binary_path = "python3"
    args        = ["-B", abspath("${path.module}/post-render.py")]
  }

  depends_on = [
    kubernetes_network_policy_v1.n8n,
    kubernetes_persistent_volume_claim_v1.data,
    module.secret_delivery,
  ]

  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = try(filesha256(var.chart_archive) == local.chart_sha256, false)
      error_message = "Supply the verified official n8n 2.0.0 archive; its SHA-256 must match the repository pin."
    }
  }
}
