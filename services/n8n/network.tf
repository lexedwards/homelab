resource "kubernetes_network_policy_v1" "n8n" {
  metadata {
    name      = "n8n-network"
    namespace = kubernetes_namespace_v1.n8n.metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]

    egress {
      to {
        namespace_selector { match_labels = { "kubernetes.io/metadata.name" = "kube-system" } }
        pod_selector { match_labels = { "k8s-app" = "kube-dns" } }
      }
      ports {
        protocol = "UDP"
        port     = "53"
      }
      ports {
        protocol = "TCP"
        port     = "53"
      }
    }

    egress {
      to {
        ip_block { cidr = "${var.postgresql.ipv4}/32" }
      }
      ports {
        protocol = "TCP"
        port     = tostring(local.postgres_port)
      }
    }

    egress {
      to {
        namespace_selector { match_labels = { "kubernetes.io/metadata.name" = "observability-system" } }
        pod_selector { match_labels = { "homelab.io/telemetry-role" = "application" } }
      }
      ports {
        protocol = "TCP"
        port     = "4317"
      }
      ports {
        protocol = "TCP"
        port     = "4318"
      }
    }

    dynamic "egress" {
      for_each = length(var.integration_https_cidrs) > 0 ? [var.integration_https_cidrs] : []
      content {
        dynamic "to" {
          for_each = egress.value
          content {
            ip_block { cidr = to.value }
          }
        }
        ports {
          protocol = "TCP"
          port     = "443"
        }
      }
    }

    dynamic "egress" {
      for_each = var.allow_unrestricted_egress ? [true] : []
      content {}
    }

    dynamic "ingress" {
      for_each = local.gateway_enabled ? [var.private_gateway] : []
      content {
        from {
          namespace_selector { match_labels = { "kubernetes.io/metadata.name" = ingress.value.proxy_namespace } }
          pod_selector { match_labels = ingress.value.proxy_match_labels }
        }
        ports {
          protocol = "TCP"
          port     = tostring(local.http_port)
        }
      }
    }
  }
}
