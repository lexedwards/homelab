module "worker_dns" {
  source = "../modules/worker-dns"

  zone             = var.api_dns.zone
  ttl              = var.api_dns.ttl
  reverse_zone     = var.worker_reverse_dns_zone
  cluster_networks = var.cluster_networks
  workers = {
    for host, vm in proxmox_virtual_environment_vm.worker : host => {
      fqdn           = var.workers[host].fqdn
      primary_mac    = vm.network_device[0].mac_address
      mac_addresses  = vm.mac_addresses
      ipv4_addresses = vm.ipv4_addresses
    }
  }
}

variable "gateway_qualification_dns" {
  description = "Optional private Technitium zone and reserved IPv4 address for the synthetic Gateway HTTPS record."
  type = object({
    zone    = string
    address = string
  })
  sensitive = true
  default   = null

  validation {
    condition = var.gateway_qualification_dns == null ? true : try(
      length(var.gateway_qualification_dns.zone) <= 239 &&
      can(regex("^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\\.)+[a-z]{2,63}$", var.gateway_qualification_dns.zone)) &&
      cidrhost("${var.gateway_qualification_dns.address}/32", 0) == var.gateway_qualification_dns.address &&
      anytrue([for subnet in ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"] : cidrcontains(subnet, var.gateway_qualification_dns.address)]),
      false,
    )
    error_message = "Gateway qualification DNS requires a private DNS zone and one canonical private IPv4 address."
  }
}

resource "technitium_record" "gateway_qualification" {
  count     = nonsensitive(var.gateway_qualification_dns != null) ? 1 : 0
  zone      = var.gateway_qualification_dns.zone
  name      = "gateway-check.${var.gateway_qualification_dns.zone}"
  type      = "A"
  value     = var.gateway_qualification_dns.address
  ttl       = 60
  overwrite = false
}
