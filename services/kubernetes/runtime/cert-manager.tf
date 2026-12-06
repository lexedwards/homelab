variable "cert_manager_chart_archive" {
  description = "Absolute path to the signed, verified cert-manager chart archive. Null leaves cert-manager disabled."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition = var.cert_manager_chart_archive == null ? true : (
      var.cluster_api != null && startswith(var.cert_manager_chart_archive, "/")
    )
    error_message = "cert-manager requires an explicit verified cluster_api connection and an absolute chart archive path."
  }
}

variable "cert_manager_dns01_public_resolver" {
  description = "Optional HTTPS DNS-over-HTTPS resolver for cert-manager DNS-01 self-checks against the public DNS view."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition = var.cert_manager_dns01_public_resolver == null ? true : (
      var.cert_manager_chart_archive != null &&
      can(regex("^https://([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}/dns-query$", var.cert_manager_dns01_public_resolver))
    )
    error_message = "DNS-01 self-checks require cert-manager and a credential-free HTTPS DNS-over-HTTPS hostname ending in /dns-query."
  }
}

locals {
  cert_manager_enabled  = nonsensitive(var.cert_manager_chart_archive != null && var.cluster_api != null)
  cert_manager_platform = "${path.module}/../platform/cert-manager"
  cert_manager_chart    = jsondecode(file("${local.cert_manager_platform}/chart.json"))
  cert_manager_archive_verified = try(fileexists(var.cert_manager_chart_archive), false) ? (
    filesha256(var.cert_manager_chart_archive) == local.cert_manager_chart.sha256
  ) : false
}

resource "kubernetes_namespace_v1" "cert_manager" {
  count = local.cert_manager_enabled ? 1 : 0
  metadata {
    name   = "cert-manager"
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_manifest" "cert_manager" {
  count = local.cert_manager_enabled ? 1 : 0
  manifest = {
    apiVersion = "helm.cattle.io/v1"
    kind       = "HelmChart"
    metadata = {
      name      = "cert-manager"
      namespace = "kube-system"
      annotations = {
        "homelab.io/chart-version" = local.cert_manager_chart.version
        "homelab.io/chart-sha256"  = local.cert_manager_chart.sha256
      }
    }
    spec = {
      chartContent    = local.cert_manager_archive_verified ? filebase64(var.cert_manager_chart_archive) : ""
      targetNamespace = kubernetes_namespace_v1.cert_manager[0].metadata[0].name
      timeout         = "10m0s"
      failurePolicy   = "retry"
      backOffLimit    = 0
      valuesContent = var.cert_manager_dns01_public_resolver == null ? file("${local.cert_manager_platform}/values.yaml") : yamlencode(merge(
        yamldecode(file("${local.cert_manager_platform}/values.yaml")),
        {
          dns01RecursiveNameservers     = var.cert_manager_dns01_public_resolver
          dns01RecursiveNameserversOnly = true
        },
      ))
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  lifecycle {
    prevent_destroy = true
    precondition {
      condition     = local.cert_manager_archive_verified
      error_message = "The local cert-manager chart archive is missing or does not match the reviewed SHA-256 pin."
    }
  }
}
