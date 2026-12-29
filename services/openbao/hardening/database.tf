variable "database_enrollment" {
  description = "Optional PostgreSQL service login and verified certificate hostname for a separate enrollment policy."
  type = object({
    service = string
    host    = string
  })
  default   = null
  sensitive = true

  validation {
    condition = var.database_enrollment == null ? true : try(
      can(regex("^[a-z][a-z0-9_]{0,54}$", var.database_enrollment.service)) &&
      !startswith(var.database_enrollment.service, "openbao_") &&
      !startswith(var.database_enrollment.service, "pg_") &&
      !contains(["postgres", "alloy", "template0", "template1"], var.database_enrollment.service) &&
      length(var.database_enrollment.host) <= 253 &&
      alltrue([for label in split(".", var.database_enrollment.host) :
        can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", label))
      ]), false
    )
    error_message = "Use a service login of up to 55 lowercase letters, digits or underscores and a lowercase DNS hostname without a port or path."
  }
}

locals {
  database_service = try(var.database_enrollment.service, null)
  database_policy  = var.database_enrollment == null ? null : <<-POLICY
    path "auth/token/lookup-self" { capabilities = ["read"] }
    path "auth/token/revoke-self" { capabilities = ["update"] }
    path "database/config/${local.database_service}" {
      capabilities = ["create", "update"]
      required_parameters = ["plugin_name", "username", "password", "connection_url", "password_authentication", "allowed_roles"]
      allowed_parameters = {
        "plugin_name" = ["postgresql-database-plugin"]
        "username" = ["openbao_${local.database_service}"]
        "password" = []
        "connection_url" = ["postgresql://{{username}}:{{password}}@${var.database_enrollment.host}:5432/postgres?sslmode=verify-full"]
        "password_authentication" = ["scram-sha-256"]
        "allowed_roles" = ["${local.database_service}"]
      }
    }
    path "database/static-roles/${local.database_service}" {
      capabilities = ["create", "update"]
      required_parameters = ["db_name", "username", "rotation_period"]
      allowed_parameters = {
        "db_name" = ["${local.database_service}"]
        "username" = ["${local.database_service}"]
        "rotation_period" = []
      }
    }
    path "database/rotate-root/${local.database_service}" { capabilities = ["update"] }
    path "database/rotate-role/${local.database_service}" { capabilities = ["update"] }
  POLICY
}

resource "vault_policy" "database_enrollment" {
  count           = nonsensitive(var.database_enrollment == null) ? 0 : 1
  name            = "database-${local.database_service}-enroll"
  policy          = local.database_policy
  allow_overwrite = false
}
