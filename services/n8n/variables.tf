variable "cluster_api" {
  description = "Protected kubeconfig and the verified stable Kubernetes API origin."
  type        = object({ kubeconfig_path = string, api_host = string })
  sensitive   = true
  nullable    = false

  validation {
    condition     = startswith(var.cluster_api.kubeconfig_path, "/") && can(regex("^https://[A-Za-z0-9.-]+(:[0-9]+)?$", var.cluster_api.api_host))
    error_message = "Supply an absolute kubeconfig path and a verified HTTPS API origin."
  }
}

variable "openbao" {
  description = "Published OpenBao HTTPS origin, existing Kubernetes authentication settings, and exact n8n key/token KV-v2 API path. Contains no secret values."
  type = object({
    endpoint    = string
    auth_mount  = string
    audience    = string
    kv_api_path = string
  })
  sensitive = true
  nullable  = false

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]*/data/[A-Za-z0-9._/-]+$", var.openbao.kv_api_path))
    error_message = "Supply one exact KV-v2 data API path for the n8n encryption key and runner token."
  }
}

variable "postgresql" {
  description = "Private PostgreSQL DNS name for TLS verification and the corresponding destination IPv4 address for the egress policy."
  type        = object({ hostname = string, ipv4 = string })
  sensitive   = true
  nullable    = false

  validation {
    condition = (
      can(regex("^[a-z0-9][a-z0-9-]*(\\.[a-z0-9][a-z0-9-]*)+$", var.postgresql.hostname)) &&
      !can(cidrnetmask("${var.postgresql.hostname}/32")) &&
      can(cidrnetmask("${var.postgresql.ipv4}/32"))
    )
    error_message = "Supply the verified PostgreSQL DNS hostname (not an IP address) and its IPv4 destination."
  }
}

variable "storage_class_name" {
  description = "Name of the reviewed retained StorageClass with an n8n-writable backend."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$", var.storage_class_name))
    error_message = "Supply the name of an existing retained StorageClass."
  }
}

variable "storage_size" {
  description = "Requested space for retained workflow payload files."
  type        = string
  default     = "10Gi"
  nullable    = false

  validation {
    condition     = can(regex("^[1-9][0-9]*Gi$", var.storage_size))
    error_message = "Specify a positive whole number of GiB, for example 10Gi."
  }
}

variable "integration_https_cidrs" {
  description = "Destination IPv4 CIDRs approved for outbound HTTPS workflow requests in restricted mode. Empty denies integration HTTPS."
  type        = set(string)
  sensitive   = true
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for cidr in var.integration_https_cidrs : can(cidrnetmask(cidr))])
    error_message = "Supply valid IPv4 CIDRs for approved HTTPS integration destinations."
  }
}

variable "allow_unrestricted_egress" {
  description = "Allows n8n to reach any outbound destination on any port. Does not change ingress."
  type        = bool
  default     = false
  nullable    = false
}

variable "private_gateway" {
  description = "Existing private Gateway HTTPS listener and the namespace/labels of its dataplane pods. Null leaves n8n unexposed."
  type = object({
    hostname           = string
    name               = string
    namespace          = string
    listener           = string
    proxy_namespace    = string
    proxy_match_labels = map(string)
  })
  sensitive = true
  default   = null

  validation {
    condition = var.private_gateway == null ? true : (
      can(regex("^[a-z0-9][a-z0-9-]*(\\.[a-z0-9][a-z0-9-]*)+$", var.private_gateway.hostname)) &&
      !can(cidrnetmask("${var.private_gateway.hostname}/32")) &&
      alltrue([for name in [var.private_gateway.name, var.private_gateway.namespace, var.private_gateway.listener, var.private_gateway.proxy_namespace] :
        can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", name))
      ]) &&
      length(var.private_gateway.proxy_match_labels) > 0
    )
    error_message = "Supply an exact private DNS hostname, Gateway, HTTPS listener, and nonempty selector for its proxy pods."
  }
}

variable "chart_archive" {
  description = "Absolute path to the verified official n8n 2.0.0 Helm archive, required when launching."
  type        = string
  sensitive   = true
  default     = null

  validation {
    condition     = var.chart_archive == null ? true : startswith(var.chart_archive, "/")
    error_message = "Supply the absolute path to the pinned official chart archive."
  }
}

variable "launch" {
  description = "Install the n8n workload after its OpenBao record, database login, and storage prerequisites are ready."
  type        = bool
  default     = false
  nullable    = false
}
