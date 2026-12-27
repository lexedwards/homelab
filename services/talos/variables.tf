variable "cluster_api" {
  description = "Protected kubeconfig and the verified Kubernetes API origin."
  type        = object({ kubeconfig_path = string, api_host = string })
  sensitive   = true
  nullable    = false

  validation {
    condition     = startswith(var.cluster_api.kubeconfig_path, "/") && can(regex("^https://[A-Za-z0-9.-]+(:[0-9]+)?$", var.cluster_api.api_host))
    error_message = "Supply an absolute kubeconfig path and a verified HTTPS API origin."
  }
}

variable "openbao" {
  description = "Shared CSI authentication metadata and a dedicated KV-v2 data API path for the webhook secret and database CA."
  type = object({
    endpoint    = string
    auth_mount  = string
    audience    = string
    kv_api_path = string
  })
  sensitive = true
  nullable  = false
}

variable "postgresql_ipv4" {
  description = "Single private destination address for the verified PostgreSQL hostname."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(cidrnetmask("${var.postgresql_ipv4}/32"))
    error_message = "Supply one PostgreSQL IPv4 address without a prefix length."
  }
}

variable "private_sender" {
  description = "Approved namespace and app.kubernetes.io/name label. Null keeps private intake closed."
  type        = object({ namespace = string, application = string })
  sensitive   = true
  default     = null

  validation {
    condition = var.private_sender == null ? true : alltrue([
      for label in [var.private_sender.namespace, var.private_sender.application] :
      can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", label))
    ])
    error_message = "Specify an exact lowercase namespace and application label."
  }
}
