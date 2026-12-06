terraform {
  required_version = ">= 1.11.0"
  required_providers {
    technitium = {
      source  = "registry.terraform.io/darkhonor/technitium"
      version = "= 1.3.0"
    }
  }
}

variable "technitium_server_url" {
  description = "Verified private Technitium administration HTTPS origin."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^https://[A-Za-z0-9.-]+(:[0-9]+)?$", var.technitium_server_url))
    error_message = "Supply the verified private Technitium HTTPS origin without credentials, paths or a query."
  }
}

variable "private_gateway" {
  description = "Existing private DNS zone and reserved IPv4 address of the qualified n8n Gateway."
  type        = object({ zone = string, address = string })
  sensitive   = true
  nullable    = false

  validation {
    condition = try(
      length(var.private_gateway.zone) <= 249 &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", var.private_gateway.zone)) &&
      cidrhost("${var.private_gateway.address}/32", 0) == var.private_gateway.address &&
      anytrue([for subnet in ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"] : cidrcontains(subnet, var.private_gateway.address)]),
      false,
    )
    error_message = "Supply an existing private zone and one canonical private IPv4 address."
  }
}

provider "technitium" {
  server_url      = var.technitium_server_url
  skip_tls_verify = false
}

resource "technitium_record" "n8n" {
  zone      = var.private_gateway.zone
  name      = "n8n.${var.private_gateway.zone}"
  type      = "A"
  value     = var.private_gateway.address
  ttl       = 60
  overwrite = false
}
