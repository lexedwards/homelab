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
  description = "Approved VM node, SSH endpoint, local datastores, bridge, and optional VLAN tag."
  type = object({
    node_name            = string
    ssh_address          = string
    snippet_datastore_id = string
    vm_datastore_id      = string
    vm_bridge            = string
    vlan_id              = optional(number)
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
      (var.target.vlan_id == null ? true : (
        var.target.vlan_id >= 1 && var.target.vlan_id <= 4094 && floor(var.target.vlan_id) == var.target.vlan_id
      )),
      false,
    )
    error_message = "Select compute or store, and supply a valid SSH host, the required datastores and bridge, and a null or 1-4094 VLAN tag."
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
  description = "Optional unused cluster-wide VM ID for the PostgreSQL guest. Null lets the provider request an available ID from Proxmox at creation."
  type        = number
  default     = null

  validation {
    condition     = var.vm_id == null ? true : var.vm_id >= 100 && var.vm_id <= 999999999 && floor(var.vm_id) == var.vm_id
    error_message = "Omit the VM ID for automatic allocation, or supply a whole number from 100 through 999999999."
  }
}

variable "vm_size" {
  description = "VM size. The disk holds the database cluster and its unarchived WAL, and must not be smaller than the source template."
  type = object({
    cores     = optional(number, 2)
    memory_mb = optional(number, 4096)
    disk_gb   = optional(number, 64)
  })
  default  = {}
  nullable = false

  validation {
    condition = alltrue([for value in values(var.vm_size) : floor(value) == value]) && (
      var.vm_size.cores >= 1 && var.vm_size.cores <= 16 &&
      var.vm_size.memory_mb >= 2048 && var.vm_size.memory_mb <= 65536 &&
      var.vm_size.disk_gb >= 32 && var.vm_size.disk_gb <= 2048
    )
    error_message = "Supply whole numbers: 1-16 cores, 2048-65536 MiB of memory, and a 32-2048 GiB disk."
  }
}

variable "cloud_user" {
  description = "Administrative guest account for verified, key-only SSH."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-z_][a-z0-9_-]*$", var.cloud_user)) && !contains(["root", "postgres", "alloy"], var.cloud_user)
    error_message = "Supply a lowercase Linux admin username other than root, postgres, or alloy."
  }
}

variable "cloud_ssh_public_keys" {
  description = "Public keys for the PostgreSQL guest's administrative account."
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

variable "approved_client_cidrs" {
  description = "IPv4 application client networks allowed to reach their own PostgreSQL databases over TLS."
  type        = set(string)
  sensitive   = true
  nullable    = false

  validation {
    condition = length(var.approved_client_cidrs) > 0 && alltrue([
      for cidr in var.approved_client_cidrs : try(
        can(regex("^[0-9]{1,3}(\\.[0-9]{1,3}){3}/[0-9]{1,2}$", cidr)) &&
        tonumber(split("/", cidr)[1]) >= 8 &&
        cidrhost(cidr, 0) == split("/", cidr)[0],
        false,
      )
    ])
    error_message = "Supply at least one IPv4 network in canonical CIDR form with a prefix length of 8 through 32."
  }
}

variable "talos_observer_sources" {
  description = "Verified observer source IPv4 hosts within existing client networks. Empty denies all observer connections."
  type        = set(string)
  default     = []
  sensitive   = true
  nullable    = false

  validation {
    condition = alltrue([for cidr in var.talos_observer_sources : try(
      "${cidrhost(cidr, 0)}/32" == cidr &&
      anytrue([for network in var.approved_client_cidrs : cidrcontains(network, cidrhost(cidr, 0))]),
      false
    )])
    error_message = "Use only canonical IPv4 /32 addresses within approved client networks."
  }
}

variable "openbao_source_cidr" {
  description = "Verified OpenBao source IPv4 address in /32 notation for the PostgreSQL plugin connection."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(cidrnetmask(var.openbao_source_cidr)) && endswith(var.openbao_source_cidr, "/32")
    error_message = "Supply the verified OpenBao source IPv4 address with a /32 prefix."
  }
}

variable "operator_source_cidr" {
  description = "Approved operator IPv4 address in /32 notation for named PostgreSQL access."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(cidrnetmask(var.operator_source_cidr)) && endswith(var.operator_source_cidr, "/32")
    error_message = "Supply the approved operator IPv4 address with a /32 prefix."
  }
}

variable "backup_nfs" {
  description = "NFS export used as the pgBackRest repository. It must be writable by the guest's postgres user."
  type = object({
    server = string
    export = string
  })
  sensitive = true
  nullable  = false

  validation {
    condition = try(
      can(regex("^[A-Za-z0-9.-]+$", var.backup_nfs.server)) &&
      can(regex("^/[A-Za-z0-9._/-]+$", var.backup_nfs.export)),
      false,
    )
    error_message = "Supply an NFS server without a port and an absolute export path."
  }
}

variable "backup_retention_days" {
  description = "Minimum pgBackRest recovery window in days, subject to successful backups. Full backups can be kept longer to preserve the chain."
  type        = number
  default     = 14
  nullable    = false

  validation {
    condition     = var.backup_retention_days >= 7 && var.backup_retention_days <= 365 && floor(var.backup_retention_days) == var.backup_retention_days
    error_message = "Supply a whole-number recovery window from 7 through 365 days."
  }
}

variable "telemetry_otlp_http_endpoint" {
  description = "Private, source-restricted OTLP HTTP collector origin. Plaintext HTTP is accepted on that private path only."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition = try(
      can(regex("^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$", var.telemetry_otlp_http_endpoint)) &&
      (length(split(":", var.telemetry_otlp_http_endpoint)) == 2 || (
        tonumber(split(":", var.telemetry_otlp_http_endpoint)[2]) >= 1 &&
        tonumber(split(":", var.telemetry_otlp_http_endpoint)[2]) <= 65535
      )),
      false,
    )
    error_message = "Supply a private HTTP(S) origin without credentials, path, query or fragment, using a port from 1 through 65535 if supplied."
  }
}
