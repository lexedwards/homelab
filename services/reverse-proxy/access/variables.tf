variable "openbao_address" {
  description = "OpenBao's published verified HTTPS origin. Authenticate the provider with VAULT_TOKEN."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$", var.openbao_address))
    error_message = "Supply an HTTPS origin without a path or credentials."
  }
}

variable "approle_mount" {
  description = "Existing OpenBao-owned AppRole auth mount."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]*$", var.approle_mount))
    error_message = "Supply one simple AppRole mount name."
  }
}

variable "secret_path" {
  description = "Exact KV-v2 data path for the RustFS version-only reader credential."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition = (
      can(regex("^[a-z][a-z0-9-]*/data/[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$", var.secret_path)) &&
      !contains(["sys", "auth", "identity", "cubbyhole"], split("/", var.secret_path)[0])
    )
    error_message = "Supply one KV-v2 data path without a wildcard or traversal."
  }
}
