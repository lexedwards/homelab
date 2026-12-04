provider "technitium" {
  server_url      = var.technitium_server_url
  skip_tls_verify = false
}

resource "technitium_record" "postgresql" {
  zone      = var.dns_zone
  name      = var.dns_name
  type      = "A"
  value     = local.primary_ipv4
  ttl       = 300
  overwrite = false

  lifecycle {
    precondition {
      condition     = local.primary_ipv4 != null
      error_message = "The primary NIC must report exactly one usable IPv4 lease before creating DNS."
    }

    precondition {
      condition = local.primary_ipv4 == null ? true : anytrue([
        for network in ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"] :
        cidrcontains(network, local.primary_ipv4)
      ])
      error_message = "The primary NIC must report a private IPv4 lease."
    }
  }
}
