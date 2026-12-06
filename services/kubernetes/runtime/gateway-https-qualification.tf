variable "gateway_https_qualification" {
  description = "Production DNS-01 qualification for gateway-check in one approved private DNS zone. Set request_certificate to false to retain the Issuer during cleanup."
  type = object({
    zone                = string
    request_certificate = optional(bool, true)
  })
  sensitive = true
  default   = null

  validation {
    condition = var.gateway_https_qualification == null ? true : try(
      var.envoy_gateway != null &&
      var.cert_manager_chart_archive != null &&
      var.cert_manager_dns01_public_resolver != null &&
      var.gateway_dns01_credential_path != null &&
      length(var.gateway_https_qualification.zone) <= 239 &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", var.gateway_https_qualification.zone)),
      false,
    )
    error_message = "HTTPS qualification requires an approved DNS zone, Envoy Gateway, cert-manager, a public DNS-01 resolver, and dedicated credential access."
  }
}

locals {
  gateway_https_qualification_enabled  = nonsensitive(var.gateway_https_qualification != null) && local.envoy_enabled && local.cert_manager_enabled && local.gateway_dns01_credentials_enabled
  gateway_https_qualification_hostname = local.gateway_https_qualification_enabled ? "gateway-check.${var.gateway_https_qualification.zone}" : null
  gateway_https_qualification_issuer   = "gateway-cloudflare-production"
  gateway_https_qualification_cert     = "gateway-check-production"
  gateway_https_qualification_secret   = "gateway-check-production-tls"
}

resource "kubernetes_manifest" "gateway_https_qualification_issuer" {
  count = local.gateway_https_qualification_enabled || local.gateway_n8n_enabled ? 1 : 0
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Issuer"
    metadata = {
      name      = local.gateway_https_qualification_issuer
      namespace = kubernetes_namespace_v1.envoy_gateway[0].metadata[0].name
    }
    spec = {
      acme = {
        server              = "https://acme-v02.api.letsencrypt.org/directory"
        privateKeySecretRef = { name = "gateway-cloudflare-production-account" }
        solvers = [{
          selector = { dnsNames = compact([local.gateway_https_qualification_hostname, local.gateway_n8n_hostname]) }
          dns01 = {
            cloudflare = {
              apiTokenSecretRef = { name = "gateway-cloudflare-dns01", key = "api-token" }
            }
          }
        }]
      }
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  depends_on = [kubernetes_manifest.cert_manager]
}

resource "kubernetes_manifest" "gateway_https_qualification_certificate" {
  count = local.gateway_https_qualification_enabled ? (nonsensitive(var.gateway_https_qualification.request_certificate) ? 1 : 0) : 0
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = local.gateway_https_qualification_cert
      namespace = kubernetes_namespace_v1.envoy_gateway[0].metadata[0].name
    }
    spec = {
      secretName = local.gateway_https_qualification_secret
      dnsNames   = [local.gateway_https_qualification_hostname]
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
