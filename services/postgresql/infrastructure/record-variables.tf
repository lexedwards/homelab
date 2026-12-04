variable "dns_zone" {
  description = "Existing private Technitium zone. This root does not manage the zone."
  type        = string
  sensitive   = true
  nullable    = false
}

variable "dns_name" {
  description = "Private fully qualified hostname used by clients and the TLS certificate."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition = (
      endswith(var.dns_name, ".${var.dns_zone}") &&
      length(var.dns_name) <= 253 &&
      alltrue([
        for label in split(".", var.dns_name) :
        can(regex("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", label))
      ])
    )
    error_message = "Use a lowercase fully qualified DNS name below the existing private zone, without a trailing dot."
  }
}
