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

variable "argo_cd_sample_release" {
  description = "Reviewed GHCR chart and image repositories, with an immutable chart digest. Null keeps the Git-only sample."
  type = object({
    chart_repository = string
    chart_digest     = string
    image_repository = string
  })
  sensitive = true
  default   = null

  validation {
    condition = var.argo_cd_sample_release == null ? true : (
      var.argo_cd_sample_enabled &&
      can(regex("^ghcr\\.io/[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)+$", var.argo_cd_sample_release.chart_repository)) &&
      can(regex("^ghcr\\.io/[a-z0-9]+([._-][a-z0-9]+)*(/[a-z0-9]+([._-][a-z0-9]+)*)+$", var.argo_cd_sample_release.image_repository)) &&
      can(regex("^sha256:[0-9a-f]{64}$", var.argo_cd_sample_release.chart_digest))
    )
    error_message = "Release delivery requires an enrolled sample, two untagged GHCR repositories, and a lowercase SHA-256 chart digest."
  }
}

locals {
  argo_cd_sample          = "argo-cd-sample"
  argo_cd_sample_repo     = "https://github.com/lexedwards/homelab.git"
  argo_cd_sample_server   = "https://kubernetes.default.svc"
  argo_cd_controller_name = "argocd-application-controller"
  argo_cd_release_ref     = "refs/heads/release-pins"
  argo_cd_release_pin     = "$release/digests/argo-cd-sample.digest"
  argo_cd_oci_source      = var.argo_cd_sample_release == null ? null : "oci://${var.argo_cd_sample_release.chart_repository}"
  argo_cd_sample_git_source = {
    repoURL        = local.argo_cd_sample_repo
    targetRevision = "refs/heads/main"
    path           = "services/kubernetes/examples/argo-cd-sample/chart"
    helm = {
      fileParameters = [{ name = "imageDigest", path = "../release.digest" }]
    }
  }
  argo_cd_sample_release_sources = var.argo_cd_sample_release == null ? null : [
    {
      repoURL        = local.argo_cd_oci_source
      targetRevision = var.argo_cd_sample_release.chart_digest
      path           = "."
      helm = {
        valuesObject   = { imageRepository = var.argo_cd_sample_release.image_repository }
        fileParameters = [{ name = "imageDigest", path = local.argo_cd_release_pin }]
      }
    },
    {
      repoURL        = local.argo_cd_sample_repo
      targetRevision = local.argo_cd_release_ref
      ref            = "release"
    },
  ]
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
      sourceRepos = concat(
        [local.argo_cd_sample_repo],
        local.argo_cd_oci_source == null ? [] : [local.argo_cd_oci_source],
      )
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
    spec = merge({
      project = kubernetes_manifest.argo_cd_sample_project[0].manifest.metadata.name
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
      }, local.argo_cd_sample_release_sources == null ? { source = local.argo_cd_sample_git_source } : {},
      local.argo_cd_sample_release_sources == null ? {} : { sources = local.argo_cd_sample_release_sources },
    )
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
