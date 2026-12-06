variable "gateway_dns01_credential_path" {
  description = "Exact OpenBao KV-v2 data path for the Gateway DNS-01 token. Null creates no access roles. Never supply the token here."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition = var.gateway_dns01_credential_path == null ? true : (
      var.secrets_platform != null &&
      can(regex("^kv/data/kubernetes/[a-z0-9][a-z0-9_-]*(/[a-z0-9][a-z0-9_-]*)*$", var.gateway_dns01_credential_path))
    )
    error_message = "Gateway DNS-01 access requires the existing OpenBao platform and one exact KV-v2 data path under kv/data/kubernetes."
  }
}

locals {
  gateway_dns01_credentials_enabled = nonsensitive(var.gateway_dns01_credential_path != null && var.secrets_platform != null)
}

module "gateway_dns01_enrollment" {
  count        = local.gateway_dns01_credentials_enabled ? 1 : 0
  source       = "../../../modules/openbao-deployment-access"
  name         = "kubernetes-gateway-dns01"
  secret_paths = [var.gateway_dns01_credential_path]
}

resource "vault_policy" "gateway_dns01_reader" {
  count           = local.gateway_dns01_credentials_enabled ? 1 : 0
  name            = "kubernetes-gateway-dns01-read"
  allow_overwrite = false
  policy          = <<-POLICY
    path ${jsonencode(var.gateway_dns01_credential_path)} {
      capabilities = ["read"]
    }
    path "auth/token/lookup-self" {
      capabilities = ["read"]
    }
    path "auth/token/revoke-self" {
      capabilities = ["update"]
    }
  POLICY
}

resource "vault_token_auth_backend_role" "gateway_dns01_reader" {
  count                   = local.gateway_dns01_credentials_enabled ? 1 : 0
  role_name               = vault_policy.gateway_dns01_reader[0].name
  allowed_policies        = [vault_policy.gateway_dns01_reader[0].name]
  disallowed_policies     = ["root", "default"]
  orphan                  = false
  renewable               = false
  token_no_default_policy = true
  token_explicit_max_ttl  = 900
  token_type              = "service"
}

output "gateway_dns01_credential_access" {
  description = "Protected metadata for the exact Gateway DNS-01 enrollment writer and projection reader. Contains no tokens or values."
  sensitive   = true
  value = local.gateway_dns01_credentials_enabled ? {
    address = local.openbao_endpoint
    writer  = module.gateway_dns01_enrollment[0].enrollment
    reader = {
      role        = vault_token_auth_backend_role.gateway_dns01_reader[0].role_name
      policy      = vault_policy.gateway_dns01_reader[0].name
      secret_path = var.gateway_dns01_credential_path
    }
  } : null
}
