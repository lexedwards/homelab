variable "gateway_dns01_staging_hostname" {
  description = "One approved hostname for an explicit Let's Encrypt staging Certificate in the Gateway namespace. Null requests no certificate."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition = var.gateway_dns01_staging_hostname == null ? true : (
      var.envoy_gateway != null &&
      var.cert_manager_chart_archive != null &&
      var.cert_manager_dns01_public_resolver != null &&
      var.gateway_dns01_credential_path != null &&
      length(var.gateway_dns01_staging_hostname) <= 253 &&
      length(split(".", var.gateway_dns01_staging_hostname)) >= 2 &&
      alltrue([for label in split(".", var.gateway_dns01_staging_hostname) : can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", label))])
    )
    error_message = "Gateway staging issuance requires one lowercase DNS hostname, the installed Envoy and cert-manager controllers, a public DNS-01 resolver, and dedicated credential access."
  }
}

locals {
  gateway_dns01_staging_enabled = nonsensitive(var.gateway_dns01_staging_hostname != null && var.cert_manager_dns01_public_resolver != null) && local.envoy_enabled && local.cert_manager_enabled && local.gateway_dns01_credentials_enabled
}

resource "kubernetes_manifest" "gateway_dns01_staging_issuer" {
  count = local.gateway_dns01_staging_enabled ? 1 : 0
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Issuer"
    metadata = {
      name      = "gateway-cloudflare-staging"
      namespace = kubernetes_namespace_v1.envoy_gateway[0].metadata[0].name
    }
    spec = {
      acme = {
        server = "https://acme-staging-v02.api.letsencrypt.org/directory"
        privateKeySecretRef = {
          name = "gateway-cloudflare-staging-account"
        }
        solvers = [{
          selector = { dnsNames = [var.gateway_dns01_staging_hostname] }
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

resource "kubernetes_manifest" "gateway_dns01_staging_certificate" {
  count = local.gateway_dns01_staging_enabled ? 1 : 0
  manifest = {
    apiVersion = "cert-manager.io/v1"
    kind       = "Certificate"
    metadata = {
      name      = "gateway-check-staging"
      namespace = kubernetes_namespace_v1.envoy_gateway[0].metadata[0].name
    }
    spec = {
      secretName = "gateway-check-staging-tls"
      dnsNames   = [var.gateway_dns01_staging_hostname]
      issuerRef = {
        name  = kubernetes_manifest.gateway_dns01_staging_issuer[0].manifest.metadata.name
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
