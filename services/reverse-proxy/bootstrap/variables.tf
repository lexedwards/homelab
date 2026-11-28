variable "s3_endpoint" {
  description = "Published, verified HTTPS RustFS origin. Credentials use the native AWS environment."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^https://[A-Za-z0-9.-]+(:[0-9]+)?$", var.s3_endpoint))
    error_message = "Supply a verified HTTPS origin without inline credentials or paths."
  }
}

variable "s3_region" {
  description = "Region published by the object-storage operator."
  type        = string
  default     = "us-east-1"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z0-9-]+$", var.s3_region))
    error_message = "Supply an object-storage region name."
  }
}

variable "route_bucket" {
  description = "Private, dedicated bucket for this proxy's versioned route declarations."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,61}[a-z0-9]$", var.route_bucket))
    error_message = "Supply a 3–63 character bucket name beginning with a lowercase letter and containing only lowercase letters, digits or hyphens."
  }
}

variable "route_ids" {
  description = "Unique, stable publication IDs assigned to service-owned route declarations. Empty means no publisher scopes."
  type        = set(string)
  default     = []
  nullable    = false

  validation {
    condition = alltrue([
      for id in var.route_ids : can(regex("^[a-z]([a-z0-9-]{0,58}[a-z0-9])?$", id))
    ])
    error_message = "Use lowercase route IDs of up to 60 characters, with no spaces, path separators or trailing hyphen."
  }
}
