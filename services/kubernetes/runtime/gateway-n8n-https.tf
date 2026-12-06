variable "gateway_n8n_https" {
  description = "Production DNS-01 request for n8n in the approved private DNS zone. Set request_certificate to false to withdraw only its Certificate."
  type = object({
    zone                = string
    request_certificate = optional(bool, true)
  })
  sensitive = true
  default   = null

  validation {
    condition = var.gateway_n8n_https == null ? true : try(
      var.envoy_gateway != null &&
      var.cert_manager_chart_archive != null &&
      var.cert_manager_dns01_public_resolver != null &&
      var.gateway_dns01_credential_path != null &&
      length(var.gateway_n8n_https.zone) <= 249 &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", var.gateway_n8n_https.zone)) &&
      (var.gateway_https_qualification == null ? true : var.gateway_https_qualification.zone == var.gateway_n8n_https.zone),
      false,
    )
    error_message = "n8n issuance requires an approved private DNS zone, Envoy Gateway, cert-manager, public DNS-01 and dedicated access. When both are enabled, n8n and the fixture must use the same zone."
  }
}

locals {
  gateway_n8n_enabled  = nonsensitive(var.gateway_n8n_https != null) && local.envoy_enabled && local.cert_manager_enabled && local.gateway_dns01_credentials_enabled
  gateway_n8n_hostname = local.gateway_n8n_enabled ? "n8n.${var.gateway_n8n_https.zone}" : null
  gateway_n8n_cert     = "n8n-production"
  gateway_n8n_secret   = "n8n-production-tls"
}

resource "kubernetes_manifest" "gateway_n8n_certificate" {
  count = local.gateway_n8n_enabled ? (nonsensitive(var.gateway_n8n_https.request_certificate) ? 1 : 0) : 0
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = local.gateway_n8n_cert
      namespace = kubernetes_namespace_v1.envoy_gateway[0].metadata[0].name
    }
    spec = {
      secretName = local.gateway_n8n_secret
      dnsNames   = [local.gateway_n8n_hostname]
      issuerRef = {
        name  = kubernetes_manifest.gateway_https_qualification_issuer[0].manifest.metadata.name
        kind  = "Issuer"
        group = "cert-manager.io"
      }
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
}
