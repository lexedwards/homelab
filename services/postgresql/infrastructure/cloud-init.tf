locals {
  postgresql_major = "19"
  cluster_config   = "/etc/postgresql/${local.postgresql_major}/main"
  client_cidrs     = sort(tolist(var.approved_client_cidrs))
  alloy_version    = "1.21.3-1"

  # Written before package installation so the server package cannot start a
  # cluster or create it with unreviewed defaults.
  bootstrap_files = {
    "/etc/postgresql-common/createcluster.d/homelab.conf" = {
      mode = "0644", source = "config/createcluster.conf"
    }
    "/etc/systemd/system/postgresql@.service.d/homelab.conf" = {
      mode = "0644", source = "config/postgresql.service.conf"
    }
    "/etc/systemd/system/alloy.service.d/postgresql.conf" = {
      mode = "0644", source = "config/alloy.service.conf"
    }
    "/etc/tmpfiles.d/postgresql-tls.conf" = {
      mode = "0644", source = "config/tmpfiles.conf"
    }
    "/usr/local/lib/homelab-postgresql/deploy-certificate.sh" = {
      mode = "0755", source = "scripts/deploy-certificate.sh"
    }
    "/usr/local/lib/homelab-postgresql/backup-age.py" = {
      mode = "0644", source = "scripts/backup-age.py"
    }
    "/usr/local/share/homelab-postgresql/n8n-roles.sql" = {
      mode = "0644", source = "config/n8n-roles.sql"
    }
    "/usr/local/share/homelab-postgresql/talos-roles.sql" = {
      mode = "0644", source = "config/talos-roles.sql"
    }
    "/usr/local/share/homelab-postgresql/talos-observer.sql" = {
      mode = "0644", source = "config/talos-observer.sql"
    }
    "/usr/local/share/homelab-postgresql/telemetry-role.sql" = {
      mode = "0644", source = "config/telemetry-role.sql"
    }
    "/etc/systemd/system/postgresql-certificate-expiry.service" = {
      mode = "0644", source = "config/certificate-expiry.service"
    }
    "/etc/systemd/system/postgresql-certificate-expiry.timer" = {
      mode = "0644", source = "config/certificate-expiry.timer"
    }
    "/etc/systemd/system/postgresql-certificate-reconcile.service" = {
      mode = "0644", source = "config/certificate-reconcile.service"
    }
    "/etc/systemd/system/postgresql-certificate-reconcile.timer" = {
      mode = "0644", source = "config/certificate-reconcile.timer"
    }
    "/etc/systemd/system/postgresql-backup@.service" = {
      mode = "0644", source = "config/backup@.service"
    }
    "/etc/systemd/system/postgresql-backup-full.timer" = {
      mode = "0644", source = "config/backup-full.timer"
    }
    "/etc/systemd/system/postgresql-backup-diff.timer" = {
      mode = "0644", source = "config/backup-diff.timer"
    }
    "/etc/systemd/system/postgresql-backup-age.service" = {
      mode = "0644", source = "config/backup-age.service"
    }
    "/etc/systemd/system/postgresql-backup-age.timer" = {
      mode = "0644", source = "config/backup-age.timer"
    }
  }

  # Written after package installation: these replace package-created files or
  # need the postgres account.
  deferred_files = {
    "/etc/alloy/config.alloy" = {
      owner   = "root:alloy", mode = "0640"
      content = file("${path.module}/config/postgresql.alloy")
    }
    "/etc/alloy/postgresql.env" = {
      owner = "root:root", mode = "0600"
      content = templatefile("${path.module}/config/alloy.env.tftpl", {
        major    = local.postgresql_major
        host     = var.dns_name
        endpoint = var.telemetry_otlp_http_endpoint
      })
    }
    "/etc/tmpfiles.d/postgresql-alloy.conf" = {
      owner   = "root:root", mode = "0644"
      content = "a+ /var/log/postgresql/postgresql-${local.postgresql_major}-main.log - - - - u:alloy:r--\n"
    }
    "/etc/logrotate.d/postgresql-common" = {
      owner   = "root:root", mode = "0644"
      content = file("${path.module}/config/postgresql.logrotate")
    }
    "/etc/systemd/system/postgresql-telemetry-role.service" = {
      owner = "root:root", mode = "0644"
      content = templatefile("${path.module}/config/telemetry-role.service.tftpl", {
        major = local.postgresql_major
      })
    }
    "${local.cluster_config}/conf.d/homelab.conf" = {
      owner = "postgres:postgres", mode = "0644"
      content = templatefile("${path.module}/config/postgresql.conf.tftpl", {
        shared_buffers_mb = floor(var.vm_size.memory_mb / 4)
      })
    }
    "${local.cluster_config}/pg_hba.conf" = {
      owner = "postgres:postgres", mode = "0640"
      content = templatefile("${path.module}/config/pg_hba.conf.tftpl", {
        client_cidrs   = local.client_cidrs
        observer_cidrs = sort(tolist(var.talos_observer_sources))
        openbao_cidr   = var.openbao_source_cidr
        operator_cidr  = var.operator_source_cidr
      })
    }
    "/etc/pgbackrest.conf" = {
      owner = "root:postgres", mode = "0640"
      content = templatefile("${path.module}/config/pgbackrest.conf.tftpl", {
        major          = local.postgresql_major
        retention_days = var.backup_retention_days
      })
    }
    "/etc/nftables.conf" = {
      owner = "root:root", mode = "0755"
      content = templatefile("${path.module}/config/nftables.conf.tftpl", {
        client_cidrs = sort(tolist(setunion(var.approved_client_cidrs, toset([var.openbao_source_cidr, var.operator_source_cidr]))))
      })
    }
  }

  cloud_config = {
    hostname         = "postgresql"
    manage_etc_hosts = true
    ssh_pwauth       = false
    disable_root     = true
    users = [{
      name                = var.cloud_user
      shell               = "/bin/bash"
      lock_passwd         = true
      ssh_authorized_keys = sort(tolist(var.cloud_ssh_public_keys))
      sudo                = "ALL=(ALL) NOPASSWD:ALL"
    }]
    package_update = true
    apt = {
      preserve_sources_list = true
      sources = {
        grafana = {
          source = "deb [signed-by=$KEY_FILE] https://apt.grafana.com stable main"
          key    = file("${path.module}/config/grafana-signing-key.asc")
        }
        postgresql = {
          source = "deb [signed-by=$KEY_FILE] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main"
          key    = file("${path.module}/config/postgresql-signing-key.asc")
        }
      }
    }
    packages = [
      ["alloy", local.alloy_version],
      "ca-certificates",
      "certbot",
      "nfs-common",
      "nftables",
      "openssl",
      "pgbackrest",
      "postgresql-${local.postgresql_major}",
      "postgresql-common",
      "python3",
      "python3-certbot-dns-cloudflare",
      "qemu-guest-agent",
    ]
    mounts = [
      ["${var.backup_nfs.server}:${var.backup_nfs.export}", "/mnt/pgbackrest", "nfs", "rw,hard,_netdev,nofail,noauto,x-systemd.automount,x-systemd.mount-timeout=30s", "0", "0"],
    ]
    write_files = concat([{
      path        = "/etc/apt/preferences.d/postgresql-pgdg"
      owner       = "root:root"
      permissions = "0644"
      content     = templatefile("${path.module}/config/pgdg.pref.tftpl", { major = local.postgresql_major })
      }, {
      path        = "/etc/apt/preferences.d/alloy"
      owner       = "root:root"
      permissions = "0644"
      content     = templatefile("${path.module}/config/alloy.pref.tftpl", { version = local.alloy_version })
      }], [
      for destination, asset in local.bootstrap_files : {
        path        = destination
        owner       = "root:root"
        permissions = asset.mode
        content     = file("${path.module}/${asset.source}")
      }
      ], [
      for destination, asset in local.deferred_files : {
        path        = destination
        owner       = asset.owner
        permissions = asset.mode
        content     = asset.content
        defer       = true
      }
    ])
    runcmd = [
      ["systemd-tmpfiles", "--create", "/etc/tmpfiles.d/postgresql-tls.conf"],
      ["systemctl", "daemon-reload"],
      ["systemctl", "start", "mnt-pgbackrest.automount"],
      ["systemctl", "enable", "--now", "nftables.service"],
      ["systemctl", "enable", "--now", "postgresql-certificate-expiry.timer", "postgresql-certificate-reconcile.timer"],
      ["systemctl", "start", "qemu-guest-agent.service"],
      ["systemctl", "enable", "postgresql-telemetry-role.service"],
      ["systemctl", "enable", "--now", "alloy.service"],
    ]
  }
}

data "cloudinit_config" "postgresql" {
  gzip          = false
  base64_encode = false

  part {
    filename     = "postgresql-cloud-config.yaml"
    content_type = "text/cloud-config"
    content      = "#cloud-config\n${yamlencode(local.cloud_config)}"
  }
}
