provider "technitium" {
  server_url      = ""
  skip_tls_verify = false
}

resource "technitium_record" "postgresql" {
  zone      = var.dns_zone
  name      = var.dns_name
  type      = "A"
  value     = var.reserved_ipv4
  ttl       = 300
  overwrite = false
}
