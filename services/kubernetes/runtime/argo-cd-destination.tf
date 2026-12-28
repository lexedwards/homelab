variable "argo_cd_talos_enabled" {
  description = "Allow the Argo CD controller to reconcile the existing Talos namespace."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = !var.argo_cd_talos_enabled || local.argo_cd_enabled
    error_message = "Talos delivery requires the Argo CD platform and an explicit cluster connection."
  }
}

locals {
  argo_cd_controller_name = "argocd-application-controller"
  argo_cd_server          = "https://kubernetes.default.svc"
  argo_cd_namespaces = concat(
    kubernetes_namespace_v1.argo_cd_sample[*].metadata[0].name,
    var.argo_cd_talos_enabled ? ["talos"] : [],
  )
}

moved {
  from = kubernetes_secret_v1.argo_cd_sample_destination
  to   = kubernetes_secret_v1.argo_cd_destination
}

resource "kubernetes_secret_v1" "argo_cd_destination" {
  count = length(local.argo_cd_namespaces) > 0 ? 1 : 0
  metadata {
    name      = local.argo_cd_sample
    namespace = kubernetes_namespace_v1.argo_cd[0].metadata[0].name
    labels    = { "argocd.argoproj.io/secret-type" = "cluster" }
  }
  data = {
    name             = local.argo_cd_sample
    server           = local.argo_cd_server
    config           = "{}"
    namespaces       = join(",", local.argo_cd_namespaces)
    clusterResources = "false"
  }
  depends_on = [
    kubernetes_role_binding_v1.argo_cd_sample,
    kubernetes_role_binding_v1.argo_cd_talos,
  ]
}

resource "kubernetes_role_v1" "argo_cd_talos" {
  count = var.argo_cd_talos_enabled ? 1 : 0
  metadata {
    name      = local.argo_cd_controller_name
    namespace = "talos"
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
    verbs      = ["get", "list", "watch", "create", "patch"]
  }
  rule {
    api_groups = [""]
    resources  = ["services"]
    verbs      = ["get", "list", "watch", "create", "patch"]
  }
  rule {
    api_groups = ["apps"]
    resources  = ["replicasets"]
    verbs      = ["get", "list", "watch"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list", "watch"]
  }
}

resource "kubernetes_role_binding_v1" "argo_cd_talos" {
  count = var.argo_cd_talos_enabled ? 1 : 0
  metadata {
    name      = local.argo_cd_controller_name
    namespace = "talos"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.argo_cd_talos[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = local.argo_cd_controller_name
    namespace = kubernetes_namespace_v1.argo_cd[0].metadata[0].name
  }
}
