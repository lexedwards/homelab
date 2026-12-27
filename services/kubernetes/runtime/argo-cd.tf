variable "argo_cd_chart_archive" {
  description = "Absolute path to the signed, verified Argo CD chart archive. Null leaves Argo CD disabled."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition = var.argo_cd_chart_archive == null ? true : (
      var.cluster_api != null && startswith(var.argo_cd_chart_archive, "/")
    )
    error_message = "Argo CD requires an explicit verified cluster_api connection and an absolute chart archive path."
  }
}

locals {
  argo_cd_enabled  = nonsensitive(var.argo_cd_chart_archive != null && var.cluster_api != null)
  argo_cd_platform = "${path.module}/../platform/argo-cd"
  argo_cd_chart    = jsondecode(file("${local.argo_cd_platform}/chart.json"))
  argo_cd_crds = toset([
    "applications.argoproj.io",
    "applicationsets.argoproj.io",
    "appprojects.argoproj.io",
  ])
}

data "external" "argo_cd" {
  count   = local.argo_cd_enabled ? 1 : 0
  program = ["python3", "-B", "${path.module}/../scripts/charts/prepare-argo-cd.py"]
  query = {
    archive = var.argo_cd_chart_archive
    sha256  = local.argo_cd_chart.sha256
  }
}

resource "kubernetes_namespace_v1" "argo_cd" {
  count = local.argo_cd_enabled ? 1 : 0
  metadata {
    name   = "argocd"
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_manifest" "argo_cd_crd" {
  for_each = local.argo_cd_enabled ? local.argo_cd_crds : toset([])
  manifest = jsondecode(data.external.argo_cd[0].result.definitions)[each.key]
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  wait {
    condition {
      type   = "Established"
      status = "True"
    }
  }
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_manifest" "argo_cd" {
  count = local.argo_cd_enabled ? 1 : 0
  manifest = {
    apiVersion = "helm.cattle.io/v1"
    kind       = "HelmChart"
    metadata = {
      name      = "argocd"
      namespace = "kube-system"
      annotations = {
        "homelab.io/chart-version" = local.argo_cd_chart.version
        "homelab.io/chart-sha256"  = local.argo_cd_chart.sha256
      }
    }
    spec = {
      chartContent    = data.external.argo_cd[0].result.content
      targetNamespace = kubernetes_namespace_v1.argo_cd[0].metadata[0].name
      timeout         = "10m0s"
      failurePolicy   = "retry"
      backOffLimit    = 0
      valuesContent   = file("${local.argo_cd_platform}/values.yaml")
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  depends_on = [kubernetes_manifest.argo_cd_crd]
  lifecycle { prevent_destroy = true }
}
