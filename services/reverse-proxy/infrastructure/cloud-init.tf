locals {
  nginx_version = "1.30.8-1~trixie"
  otel_version  = "1.30.8+0.1.2-1~trixie"
  bootstrap_files = {
    "/etc/default/nginx" = {
      mode = "0644", source = "config/nginx.defaults"
    }
    "/etc/reverse-proxy/nginx.conf" = {
      mode = "0644", source = "config/nginx.conf"
    }
    "/etc/crowdsec/config.yaml" = {
      mode = "0644", source = "config/crowdsec.yaml"
    }
    "/etc/crowdsec/acquis.d/reverse-proxy.yaml" = {
      mode = "0644", source = "config/crowdsec-acquisition.yaml"
    }
    "/etc/systemd/system/crowdsec.service" = {
      mode = "0644", source = "config/crowdsec.service"
    }
    "/etc/systemd/system/crowdsec-hub-update.service" = {
      mode = "0644", source = "config/crowdsec-hub-update.service"
    }
    "/etc/systemd/system/crowdsec-hub-update.timer" = {
      mode = "0644", source = "config/crowdsec-hub-update.timer"
    }
    "/etc/reverse-proxy/security/available/crowdsec.module" = {
      mode = "0644", source = "config/security/crowdsec.module"
    }
    "/etc/reverse-proxy/security/available/crowdsec.http" = {
      mode = "0644", source = "config/security/crowdsec.http"
    }
    "/etc/reverse-proxy/security/available/bouncer.conf" = {
      mode = "0644", source = "config/security/bouncer.conf"
    }
    "/etc/reverse-proxy/security/available/route.conf" = {
      mode = "0644", source = "config/security/route.conf"
    }
    "/etc/reverse-proxy/security/available/inspect.conf" = {
      mode = "0644", source = "config/security/inspect.conf"
    }
    "/etc/reverse-proxy/security/available/inspect.lua" = {
      mode = "0644", source = "config/security/inspect.lua"
    }
    "/etc/systemd/system/nginx.service.d/reverse-proxy.conf" = {
      mode = "0644", source = "config/nginx.service.conf"
    }
    "/usr/local/lib/reverse-proxy/deploy-certificate.sh" = {
      mode = "0755", source = "scripts/deploy-certificate.sh"
    }
    "/usr/local/sbin/reverse-proxy-activate" = {
      mode = "0755", source = "scripts/activate-routes.py"
    }
    "/usr/local/sbin/reverse-proxy-reader" = {
      mode = "0755", source = "scripts/route-reader.py"
    }
    "/etc/systemd/system/reverse-proxy-certificate-expiry.service" = {
      mode = "0644", source = "config/certificate-expiry.service"
    }
    "/etc/systemd/system/reverse-proxy-certificate-expiry.timer" = {
      mode = "0644", source = "config/certificate-expiry.timer"
    }
    "/etc/reverse-proxy/telemetry/collector.yaml" = {
      mode = "0644", source = "../telemetry/collector.yaml"
    }
    "/etc/systemd/system/reverse-proxy-telemetry.service" = {
      mode = "0644", source = "../telemetry/reverse-proxy-telemetry.service"
    }
    "/usr/local/lib/reverse-proxy/health.py" = {
      mode = "0644", source = "../telemetry/health.py"
    }
    "/etc/systemd/system/reverse-proxy-health.service" = {
      mode = "0644", source = "../telemetry/reverse-proxy-health.service"
    }
    "/etc/systemd/system/reverse-proxy-health.timer" = {
      mode = "0644", source = "../telemetry/reverse-proxy-health.timer"
    }
    "/etc/sysusers.d/reverse-proxy-telemetry.conf" = {
      mode = "0644", source = "../telemetry/sysusers.conf"
    }
    "/etc/tmpfiles.d/reverse-proxy-telemetry.conf" = {
      mode = "0644", source = "../telemetry/tmpfiles.conf"
    }
    "/etc/logrotate.d/reverse-proxy-telemetry" = {
      mode = "0644", source = "../telemetry/logrotate.conf"
    }
  }
  cloud_config = {
    hostname         = "reverse-proxy"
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
    apt = {
      preserve_sources_list = true
      sources = {
        nginx = {
          source = "deb [signed-by=$KEY_FILE] https://nginx.org/packages/debian trixie nginx"
          key    = file("${path.module}/config/nginx-signing-key.asc")
        }
      }
    }
    package_update = true
    packages = [
      ["nginx", local.nginx_version],
      ["nginx-module-otel", local.otel_version],
      "awscli",
      "ca-certificates",
      "certbot",
      "curl",
      "logrotate",
      "openssl",
      "python3",
      "python3-certbot-dns-cloudflare",
      "qemu-guest-agent",
    ]
    write_files = concat([
      for destination, asset in local.bootstrap_files : {
        path        = destination
        owner       = "root:root"
        permissions = asset.mode
        content     = file("${path.module}/${asset.source}")
      }
      ], [{
        path        = "/etc/apt/preferences.d/reverse-proxy-nginx"
        owner       = "root:root"
        permissions = "0644"
        content     = <<-PIN
          Package: nginx
          Pin: version ${local.nginx_version}
          Pin-Priority: 1000

          Package: nginx
          Pin: version *
          Pin-Priority: -1

          Package: nginx-module-otel
          Pin: version ${local.otel_version}
          Pin-Priority: 1000

          Package: nginx-module-otel
          Pin: version *
          Pin-Priority: -1
        PIN
    }])
    runcmd = [
      ["systemd-sysusers", "/etc/sysusers.d/reverse-proxy-telemetry.conf"],
      ["systemd-tmpfiles", "--create", "/etc/tmpfiles.d/reverse-proxy-telemetry.conf"],
      ["systemctl", "daemon-reload"],
      ["systemctl", "enable", "--now", "reverse-proxy-certificate-expiry.timer"],
    ]
  }
}

data "cloudinit_config" "proxy" {
  gzip          = false
  base64_encode = false

  part {
    filename     = "reverse-proxy-cloud-config.yaml"
    content_type = "text/cloud-config"
    content      = "#cloud-config\n${yamlencode(local.cloud_config)}"
  }
}
