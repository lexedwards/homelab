provider "vault" {
  address          = var.openbao_address
  skip_tls_verify  = false
  skip_child_token = true
}

resource "vault_policy" "reader" {
  name            = "reverse-proxy-routes-read"
  allow_overwrite = false
  policy          = <<-POLICY
    path ${jsonencode(var.secret_path)} { capabilities = ["read"] }
    path "auth/token/revoke-self" { capabilities = ["update"] }
  POLICY
}

resource "vault_approle_auth_backend_role" "reader" {
  backend                 = var.approle_mount
  role_name               = "reverse-proxy-routes"
  bind_secret_id          = true
  secret_id_num_uses      = 0
  secret_id_ttl           = 0
  token_policies          = [vault_policy.reader.name]
  token_no_default_policy = true
  token_ttl               = 900
  token_max_ttl           = 900
  token_type              = "service"
}

resource "vault_policy" "reader_issuer" {
  name            = "reverse-proxy-routes-reader-issuer"
  allow_overwrite = false
  policy          = <<-POLICY
    path "auth/${var.approle_mount}/role/${vault_approle_auth_backend_role.reader.role_name}/secret-id" {
      capabilities = ["update"]
      min_wrapping_ttl = "60s"
      max_wrapping_ttl = "300s"
    }
  POLICY
}

module "value_access" {
  source       = "../../../modules/openbao-deployment-access"
  name         = "reverse-proxy-routes-value"
  secret_paths = [var.secret_path]
}

output "reader" {
  description = "Private AppRole configuration for verified SSH enrollment. Contains no SecretID or token."
  sensitive   = true
  value = {
    address       = var.openbao_address
    auth_mount    = var.approle_mount
    role_name     = vault_approle_auth_backend_role.reader.role_name
    role_id       = vault_approle_auth_backend_role.reader.role_id
    reader_policy = vault_policy.reader.name
    secret_path   = var.secret_path
  }
}

output "reader_issuer_policy" {
  description = "Policy an operator may use only to issue a wrapped SecretID for this role."
  value       = vault_policy.reader_issuer.name
}

output "value_enrollment" {
  description = "Administrative authorization for the bounded value writer, not the secret value."
  sensitive   = true
  value       = merge(module.value_access.enrollment, { address = var.openbao_address })
}
