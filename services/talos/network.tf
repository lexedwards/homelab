resource "kubernetes_network_policy_v1" "default_deny" {
  metadata {
    name      = "default-deny"
    namespace = kubernetes_namespace_v1.talos.metadata[0].name
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
  }
}

resource "kubernetes_network_policy_v1" "receiver" {
  metadata {
    name      = "talos-receiver"
    namespace = kubernetes_namespace_v1.talos.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name"     = "talos"
        "app.kubernetes.io/instance" = "talos"
      }
    }
    policy_types = ["Ingress", "Egress"]

    dynamic "ingress" {
      for_each = var.private_sender[*]
      content {
        from {
          namespace_selector { match_labels = { "kubernetes.io/metadata.name" = ingress.value.namespace } }
          pod_selector { match_labels = { "app.kubernetes.io/name" = ingress.value.application } }
        }
        ports {
          protocol = "TCP"
          port     = "8080"
        }
      }
    }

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
        ip_block { cidr = "${var.postgresql_ipv4}/32" }
      }
      ports {
        protocol = "TCP"
        port     = "5432"
      }
    }

    egress {
      to {
        namespace_selector { match_labels = { "kubernetes.io/metadata.name" = "observability-system" } }
        pod_selector { match_labels = { "homelab.io/telemetry-role" = "application" } }
      }
      ports {
        protocol = "TCP"
        port     = "4318"
      }
    }
  }
}
