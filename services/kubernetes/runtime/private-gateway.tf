variable "private_gateway" {
  description = "Existing Cilium pool and reserved private IPv4 address for the HTTP-only Gateway qualification listener. Null creates no listener."
  type = object({
    pool    = string
    address = string
  })
  sensitive = true
  default   = null

  validation {
    condition = var.private_gateway == null ? true : try(
      var.envoy_gateway != null &&
      can(regex("^[a-z][a-z0-9-]{0,38}[a-z0-9]$", var.private_gateway.pool)) &&
      cidrhost("${var.private_gateway.address}/32", 0) == var.private_gateway.address &&
      anytrue([for subnet in ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"] : cidrcontains(subnet, var.private_gateway.address)]),
      false,
    )
    error_message = "The qualification listener requires Envoy Gateway, a named Cilium service pool, and one canonical private IPv4 address."
  }
}

locals {
  private_gateway_enabled = nonsensitive(var.private_gateway != null) && local.envoy_enabled
  private_gateway_address = local.private_gateway_enabled ? try(sum([
    for index, octet in split(".", var.private_gateway.address) : tonumber(octet) * pow(256, 3 - index)
  ]), null) : null
}

data "kubernetes_resource" "private_gateway_pool" {
  count       = local.private_gateway_enabled ? 1 : 0
  api_version = "cilium.io/v2"
  kind        = "CiliumLoadBalancerIPPool"
  metadata { name = "service-${var.private_gateway.pool}" }
}

data "kubernetes_resource" "private_gateway_announcement" {
  count       = local.private_gateway_enabled ? 1 : 0
  api_version = "cilium.io/v2alpha1"
  kind        = "CiliumL2AnnouncementPolicy"
  metadata { name = "service-${var.private_gateway.pool}" }
}

resource "kubernetes_manifest" "private_gateway_class" {
  count = local.private_gateway_enabled ? 1 : 0
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "GatewayClass"
    metadata   = { name = "envoy-private" }
    spec       = { controllerName = "gateway.envoyproxy.io/gatewayclass-controller" }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  depends_on = [kubernetes_manifest.envoy_gateway]
}

resource "kubernetes_manifest" "private_gateway_proxy" {
  count = local.private_gateway_enabled ? 1 : 0
  manifest = {
    apiVersion = "gateway.envoyproxy.io/v1alpha1"
    kind       = "EnvoyProxy"
    metadata = {
      name      = "private"
      namespace = kubernetes_namespace_v1.envoy_gateway[0].metadata[0].name
    }
    spec = {
      provider = {
        type = "Kubernetes"
        kubernetes = {
          envoyDeployment = {
            pod = {
              nodeSelector = { "homelab.io/role" = "worker" }
              labels       = { "homelab.io/gateway-proxy" = "private" }
            }
          }
          envoyService = {
            type                          = "LoadBalancer"
            loadBalancerClass             = "io.cilium/l2-announcer"
            externalTrafficPolicy         = "Cluster"
            allocateLoadBalancerNodePorts = false
            labels                        = { "homelab.io/service-pool" = var.private_gateway.pool }
            annotations                   = { "lbipam.cilium.io/ips" = var.private_gateway.address }
          }
        }
      }
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  depends_on = [kubernetes_manifest.envoy_crd]
}

resource "kubernetes_manifest" "private_gateway" {
  count = local.private_gateway_enabled ? 1 : 0
  manifest = {
    apiVersion = "gateway.networking.k8s.io/v1"
    kind       = "Gateway"
    metadata = {
      name      = "private"
      namespace = kubernetes_namespace_v1.envoy_gateway[0].metadata[0].name
    }
    spec = {
      gatewayClassName = kubernetes_manifest.private_gateway_class[0].manifest.metadata.name
      infrastructure = {
        parametersRef = {
          group = "gateway.envoyproxy.io"
          kind  = "EnvoyProxy"
          name  = kubernetes_manifest.private_gateway_proxy[0].manifest.metadata.name
        }
      }
      listeners = [{
        name     = "qualification"
        protocol = "HTTP"
        port     = 8080
        allowedRoutes = {
          kinds = [{ kind = "HTTPRoute" }]
          namespaces = {
            from     = "Selector"
            selector = { matchLabels = { "kubernetes.io/metadata.name" = "gateway-qualification" } }
          }
        }
      }]
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  lifecycle {
    precondition {
      condition = try(
        !try(data.kubernetes_resource.private_gateway_pool[0].object.spec.disabled, false) &&
        data.kubernetes_resource.private_gateway_pool[0].object.spec.serviceSelector.matchLabels["homelab.io/service-pool"] == var.private_gateway.pool &&
        anytrue([
          for block in data.kubernetes_resource.private_gateway_pool[0].object.spec.blocks : try(
            local.private_gateway_address >= sum([for index, octet in split(".", block.start) : tonumber(octet) * pow(256, 3 - index)]) &&
            local.private_gateway_address <= sum([for index, octet in split(".", block.stop) : tonumber(octet) * pow(256, 3 - index)]),
            false,
          )
        ]) &&
        data.kubernetes_resource.private_gateway_announcement[0].object.spec.serviceSelector.matchLabels["homelab.io/service-pool"] == var.private_gateway.pool &&
        data.kubernetes_resource.private_gateway_announcement[0].object.spec.nodeSelector.matchLabels["homelab.io/role"] == "worker" &&
        data.kubernetes_resource.private_gateway_announcement[0].object.spec.loadBalancerIPs &&
        !data.kubernetes_resource.private_gateway_announcement[0].object.spec.externalIPs,
        false,
      )
      error_message = "The reserved address must belong to the enabled, explicitly labelled Cilium pool with a worker-only LoadBalancer IP announcement policy."
    }
  }
}
