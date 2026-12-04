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

variable "reserved_ipv4" {
  description = "Confirmed private DHCP reservation for the PostgreSQL VM's primary NIC."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition = try(
      cidrhost("${var.reserved_ipv4}/32", 0) == var.reserved_ipv4 &&
      anytrue([
        for network in ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"] :
        cidrcontains(network, var.reserved_ipv4)
      ]),
      false,
    )
    error_message = "The reserved DNS address must be a canonical private IPv4 address."
  }
}
