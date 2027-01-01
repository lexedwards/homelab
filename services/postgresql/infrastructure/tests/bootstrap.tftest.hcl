mock_provider "proxmox" {}
mock_provider "technitium" {}

variables {
  proxmox_endpoint     = "https://proxmox.example.invalid"
  proxmox_ssh_username = "operator"
  target = {
    node_name            = "compute"
    ssh_address          = "compute.example.invalid"
    snippet_datastore_id = "test-snippets"
    vm_datastore_id      = "test-disks"
    vm_bridge            = "test-bridge"
  }
  vm_size                      = { cores = 2, memory_mb = 4096, disk_gb = 64 }
  backup_retention_days        = 14
  template                     = { node_name = "compute", vm_id = 900 }
  cloud_user                   = "operator"
  cloud_ssh_public_keys        = ["ssh-ed25519 dGVzdA=="]
  approved_client_cidrs        = ["192.0.2.0/25", "192.0.2.128/25"]
  openbao_source_cidr          = "198.51.100.1/32"
  operator_source_cidr         = "198.51.100.2/32"
  backup_nfs                   = { server = "nfs.example.invalid", export = "/test" }
  technitium_server_url        = "https://dns.example.invalid"
  dns_zone                     = "example.invalid"
  dns_name                     = "postgresql.example.invalid"
  telemetry_otlp_http_endpoint = "https://otlp.example.invalid"
}

run "existing_guest_keeps_its_original_bootstrap" {
  command = plan
  plan_options { target = [data.cloudinit_config.postgresql] }
  variables {
    retain_pre_talos_bootstrap = true
  }

  # Rendered by commit 7d95d3a from the variables above, not by this code.
  assert {
    condition     = nonsensitive(sha256(lookup(data.cloudinit_config.postgresql, "rendered", ""))) == "c3e2cdde644db60ac10c297f263fb3739556f9293a700df2adc40f4d1e99f1ba"
    error_message = "The pre-Talos bootstrap changed, which replaces the existing VM. Gate the change on retain_pre_talos_bootstrap; do not update this hash."
  }
}

run "new_guest_bootstrap_contains_no_application_enrollment" {
  command = plan
  plan_options { target = [data.cloudinit_config.postgresql] }
  variables {
    retain_pre_talos_bootstrap = false
  }

  assert {
    condition = nonsensitive(alltrue([
      for item in local.cloud_config.write_files : !endswith(item.path, ".sql")
    ]))
    error_message = "Enroll applications through runtime/, not cloud-init: bootstrap changes replace the VM."
  }

  assert {
    condition = nonsensitive(alltrue([
      for line in split("\n", one([
        for item in local.cloud_config.write_files : item.content if endswith(item.path, "/pg_hba.conf")
      ])) : trimspace(line) == "" || startswith(line, "#") || startswith(line, "local ") || endswith(line, " reject")
    ]))
    error_message = "Bootstrap must not grant network access. Add network clients through runtime/access.py."
  }
}
