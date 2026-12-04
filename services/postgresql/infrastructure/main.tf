provider "proxmox" {
  endpoint = var.proxmox_endpoint
  insecure = var.proxmox_insecure

  ssh {
    agent    = false
    username = var.proxmox_ssh_username

    node {
      name    = var.target.node_name
      address = var.target.ssh_address
    }
  }
}

resource "proxmox_virtual_environment_file" "cloud_init" {
  node_name    = var.target.node_name
  datastore_id = var.target.snippet_datastore_id
  content_type = "snippets"

  source_raw {
    data      = data.cloudinit_config.postgresql.rendered
    file_name = local.cloud_init_file_name
  }
}

resource "proxmox_virtual_environment_vm" "postgresql" {
  depends_on = [proxmox_virtual_environment_file.cloud_init]

  name        = "postgresql"
  description = "Shared private PostgreSQL server managed by OpenTofu."
  tags        = ["iac", "postgresql"]
  node_name   = var.target.node_name
  vm_id       = var.vm_id

  started    = true
  on_boot    = true
  protection = true

  clone {
    vm_id        = var.template.vm_id
    node_name    = var.template.node_name
    datastore_id = var.target.vm_datastore_id
    full         = true
    retries      = 3
  }

  agent {
    enabled = true
    trim    = true

    wait_for_ip {
      ipv4 = true
    }
  }

  cpu {
    cores = var.vm_size.cores
    type  = "host"
  }

  memory {
    dedicated = var.vm_size.memory_mb
  }

  bios          = "ovmf"
  machine       = "q35"
  scsi_hardware = "virtio-scsi-single"

  efi_disk {
    datastore_id      = var.target.vm_datastore_id
    file_format       = "raw"
    pre_enrolled_keys = true
    type              = "4m"
  }

  serial_device {
    device = "socket"
  }

  disk {
    datastore_id = var.target.vm_datastore_id
    interface    = "scsi0"
    discard      = "on"
    iothread     = true
    size         = var.vm_size.disk_gb
  }

  initialization {
    datastore_id      = var.target.vm_datastore_id
    user_data_file_id = "${var.target.snippet_datastore_id}:snippets/${local.cloud_init_file_name}"

    ip_config {
      ipv4 {
        address = "dhcp"
      }
    }
  }

  network_device {
    bridge  = var.target.vm_bridge
    model   = "virtio"
    vlan_id = var.target.vlan_id
  }

  operating_system {
    type = "l26"
  }

  lifecycle {
    prevent_destroy = true
    ignore_changes = [
      clone,
      agent[0].wait_for_ip,
      initialization[0].user_account,
    ]

    precondition {
      condition     = var.vm_id == null || var.vm_id != var.template.vm_id
      error_message = "The guest and source template must have different VM IDs."
    }
  }
}

locals {
  cloud_init_file_name = "postgresql-cloud-config.yaml"

  primary_nic_index = try(index(
    [for mac in proxmox_virtual_environment_vm.postgresql.mac_addresses : lower(mac)],
    lower(proxmox_virtual_environment_vm.postgresql.network_device[0].mac_address),
  ), null)
  primary_ipv4 = local.primary_nic_index == null ? null : one([
    for address in proxmox_virtual_environment_vm.postgresql.ipv4_addresses[local.primary_nic_index] : address
    if !startswith(address, "127.") && !startswith(address, "169.254.")
  ])
}

output "primary_ipv4" {
  description = "Observed DHCP lease used for the private A record. Reserve it in DHCP before enrolling TLS."
  sensitive   = true
  value       = local.primary_ipv4
}

output "primary_mac" {
  description = "Primary NIC address for the operator-managed DHCP reservation."
  sensitive   = true
  value       = proxmox_virtual_environment_vm.postgresql.network_device[0].mac_address
}
