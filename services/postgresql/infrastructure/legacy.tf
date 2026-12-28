# Preserve the exact pre-Talos MIME payload (7d95d3a) for existing guests.
# These assets are historical bytes, never runtime enrollment inputs.
locals {
  legacy_files = var.retain_pre_talos_bootstrap ? {
    "/usr/local/share/homelab-postgresql/n8n-roles.sql" = {
      mode = "0644", source = "legacy/n8n-roles.sql"
    }
    "/usr/local/share/homelab-postgresql/telemetry-role.sql" = {
      mode = "0644", source = "legacy/telemetry-role.sql"
    }
  } : {}
  legacy_units = var.retain_pre_talos_bootstrap ? {
    "/etc/systemd/system/postgresql-telemetry-role.service" = {
      owner = "root:root", mode = "0644"
      content = templatefile("${path.module}/legacy/telemetry-role.service.tftpl", {
        major = local.postgresql_major
      })
    }
  } : {}
  legacy_hba = templatefile("${path.module}/legacy/pg_hba.conf.tftpl", {
    client_cidrs  = sort(tolist(var.approved_client_cidrs))
    openbao_cidr  = var.openbao_source_cidr
    operator_cidr = var.operator_source_cidr
  })
}
