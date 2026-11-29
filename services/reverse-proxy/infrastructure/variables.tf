variable "proxmox_endpoint" {
  description = "Verified HTTPS Proxmox VE API origin."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$", var.proxmox_endpoint))
    error_message = "Supply a Proxmox HTTPS origin without a path or credentials."
  }
}

variable "proxmox_insecure" {
  description = "Disable verification of the Proxmox API certificate only when separately approved."
  type        = bool
  default     = false
  nullable    = false
}

variable "proxmox_ssh_username" {
  description = "PAM identity for the Proxmox snippet upload."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = length(trimspace(var.proxmox_ssh_username)) > 0
    error_message = "Supply a non-empty Proxmox PAM username."
  }
}

variable "target" {
  description = "Approved VM node, SSH endpoint, datastores, and tagged proxy network."
  type = object({
    node_name            = string
    ssh_address          = string
    snippet_datastore_id = string
    vm_datastore_id      = string
    vm_bridge            = string
    vlan_id              = number
  })
  nullable = false

  validation {
    condition = try(
      contains(["compute", "store"], var.target.node_name) &&
      can(regex("^[A-Za-z0-9.-]+$", var.target.ssh_address)) &&
      alltrue([
        for value in [var.target.snippet_datastore_id, var.target.vm_datastore_id, var.target.vm_bridge] :
        length(trimspace(value)) > 0
      ]) &&
      var.target.vlan_id >= 1 && var.target.vlan_id <= 4094 && floor(var.target.vlan_id) == var.target.vlan_id,
      false,
    )
    error_message = "Supply compute or store, a valid SSH host, the required datastores and bridge, and an explicit VLAN tag."
  }
}

variable "template" {
  description = "Approved cloud-init-ready Debian 13 amd64 catalogue template."
  type = object({
    node_name = string
    vm_id     = number
  })
  nullable = false

  validation {
    condition = try(
      contains(["compute", "store"], var.template.node_name) &&
      var.template.vm_id >= 100 && var.template.vm_id <= 999999999 && floor(var.template.vm_id) == var.template.vm_id,
      false,
    )
    error_message = "Supply the template's Proxmox node and whole-number VM ID."
  }
}

variable "vm_id" {
  description = "Approved and unused cluster-wide VM ID for the proxy."
  type        = number
  nullable    = false

  validation {
    condition     = var.vm_id >= 100 && var.vm_id <= 999999999 && floor(var.vm_id) == var.vm_id
    error_message = "Supply a whole-number VM ID from 100 through 999999999."
  }
}

variable "vm_size" {
  description = "VM size. The disk must not be smaller than the source template."
  type = object({
    cores     = optional(number, 2)
    memory_mb = optional(number, 2048)
    disk_gb   = optional(number, 24)
  })
  default  = {}
  nullable = false

  validation {
    condition     = alltrue([for value in values(var.vm_size) : floor(value) == value && value > 0])
    error_message = "Supply positive whole numbers for VM cores, memory in MiB, and disk in GiB."
  }
}

variable "cloud_user" {
  description = "Administrative guest account for verified, key-only SSH."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-z_][a-z0-9_-]*$", var.cloud_user)) && var.cloud_user != "root"
    error_message = "Supply a lowercase Linux admin username other than root."
  }
}

variable "cloud_ssh_public_keys" {
  description = "Public keys for the proxy guest's administrative account."
  type        = set(string)
  sensitive   = true
  nullable    = false

  validation {
    condition = length(var.cloud_ssh_public_keys) > 0 && alltrue([
      for key in var.cloud_ssh_public_keys : can(regex("^(ssh-|ecdsa-|sk-)[^[:space:]]+ [A-Za-z0-9+/=]+( [^\\r\\n]+)?$", key))
    ])
    error_message = "Supply at least one single-line OpenSSH public key."
  }
}

variable "package_repository" {
  description = "Approved signed APT repository for the proxy runtime packages, and its local armored public signing key file."
  type = object({
    url         = string
    signing_key = string
  })
  sensitive = true
  nullable  = false

  validation {
    condition = try(
      can(regex("^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._-]+)*/?$", var.package_repository.url)) &&
      startswith(file(pathexpand(var.package_repository.signing_key)), "-----BEGIN PGP PUBLIC KEY BLOCK-----"),
      false
    )
    error_message = "Supply an HTTPS repository URL without credentials and a readable armored public signing key."
  }
}

variable "warehouse_otlp_authority" {
  description = "Approved private Warehouse OTLP/HTTP host and port, without a scheme or credentials."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition = try(
      can(regex("^[A-Za-z0-9][A-Za-z0-9.-]*:[0-9]{1,5}$", var.warehouse_otlp_authority)) &&
      tonumber(split(":", var.warehouse_otlp_authority)[1]) > 0 &&
      tonumber(split(":", var.warehouse_otlp_authority)[1]) <= 65535,
      false
    )
    error_message = "Supply the approved Warehouse hostname or IPv4 address with a port from 1 through 65535."
  }
}
