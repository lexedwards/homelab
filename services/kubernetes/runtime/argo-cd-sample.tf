variable "argo_cd_sample_enabled" {
  description = "Enrol the private GitOps sample after the Argo CD CRDs are installed and the read-only repository credential is enrolled."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = !var.argo_cd_sample_enabled || local.argo_cd_enabled
    error_message = "The sample requires an explicit cluster connection and the verified Argo CD chart archive."
  }
}

locals {
  argo_cd_sample          = "argo-cd-sample"
  argo_cd_sample_repo     = "https://github.com/lexedwards/homelab.git"
  argo_cd_sample_server   = "https://kubernetes.default.svc"
  argo_cd_controller_name = "argocd-application-controller"
}

resource "kubernetes_namespace_v1" "argo_cd_sample" {
  count = var.argo_cd_sample_enabled ? 1 : 0
  metadata {
    name   = local.argo_cd_sample
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_network_policy_v1" "argo_cd_sample" {
  count = var.argo_cd_sample_enabled ? 1 : 0
  metadata {
    name      = "default-deny"
    namespace = kubernetes_namespace_v1.argo_cd_sample[0].metadata[0].name
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
  }
}

resource "kubernetes_role_v1" "argo_cd_sample" {
  count = var.argo_cd_sample_enabled ? 1 : 0
  metadata {
    name      = local.argo_cd_controller_name
    namespace = kubernetes_namespace_v1.argo_cd_sample[0].metadata[0].name
  }
  rule {
    api_groups = ["apps"]
    resources  = ["deployments"]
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

resource "kubernetes_role_binding_v1" "argo_cd_sample" {
  count = var.argo_cd_sample_enabled ? 1 : 0
  metadata {
    name      = local.argo_cd_controller_name
    namespace = kubernetes_namespace_v1.argo_cd_sample[0].metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.argo_cd_sample[0].metadata[0].name
  }
  subject {
    api_group = ""
    kind      = "ServiceAccount"
    name      = local.argo_cd_controller_name
    namespace = kubernetes_namespace_v1.argo_cd[0].metadata[0].name
  }
}

resource "kubernetes_secret_v1" "argo_cd_sample_destination" {
  count = var.argo_cd_sample_enabled ? 1 : 0
  metadata {
    name      = local.argo_cd_sample
    namespace = kubernetes_namespace_v1.argo_cd[0].metadata[0].name
    labels    = { "argocd.argoproj.io/secret-type" = "cluster" }
  }
  data = {
    name             = local.argo_cd_sample
    server           = local.argo_cd_sample_server
    config           = "{}"
    namespaces       = kubernetes_namespace_v1.argo_cd_sample[0].metadata[0].name
    clusterResources = "false"
  }
}

resource "kubernetes_manifest" "argo_cd_sample_project" {
  count = var.argo_cd_sample_enabled ? 1 : 0
  manifest = {
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "AppProject"
    metadata = {
      name      = local.argo_cd_sample
      namespace = kubernetes_namespace_v1.argo_cd[0].metadata[0].name
    }
    spec = {
      sourceRepos = [local.argo_cd_sample_repo]
      destinations = [{
        server    = local.argo_cd_sample_server
        namespace = kubernetes_namespace_v1.argo_cd_sample[0].metadata[0].name
      }]
      clusterResourceBlacklist = [{ group = "*", kind = "*" }]
      namespaceResourceWhitelist = [{
        group = "apps"
        kind  = "Deployment"
      }]
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
}

resource "kubernetes_manifest" "argo_cd_sample_application" {
  count = var.argo_cd_sample_enabled ? 1 : 0
  manifest = {
    apiVersion = "argoproj.io/v1alpha1"
    kind       = "Application"
    metadata = {
      name      = local.argo_cd_sample
      namespace = kubernetes_namespace_v1.argo_cd[0].metadata[0].name
    }
    spec = {
      project = kubernetes_manifest.argo_cd_sample_project[0].manifest.metadata.name
      source = {
        repoURL        = local.argo_cd_sample_repo
        targetRevision = "refs/heads/main"
        path           = "services/kubernetes/examples/argo-cd-sample/chart"
        helm = {
          fileParameters = [{ name = "imageDigest", path = "../release.digest" }]
        }
      }
      destination = {
        server    = local.argo_cd_sample_server
        namespace = kubernetes_namespace_v1.argo_cd_sample[0].metadata[0].name
      }
      syncPolicy = {
        automated = {
          prune    = false
          selfHeal = true
        }
        syncOptions = ["FailOnSharedResource=true"]
      }
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  depends_on = [
    kubernetes_network_policy_v1.argo_cd_sample,
    kubernetes_role_binding_v1.argo_cd_sample,
    kubernetes_secret_v1.argo_cd_sample_destination,
  ]
}
