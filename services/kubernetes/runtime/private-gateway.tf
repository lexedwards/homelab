variable "private_gateway" {
  description = "Existing Cilium pool and private IPv4 address for Gateway qualification. HTTPS requires an issued gateway-check certificate. Null creates no listener."
  type = object({
    pool                = string
    address             = string
    https_qualification = optional(bool, false)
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

  validation {
    condition     = var.private_gateway == null ? true : !var.private_gateway.https_qualification || try(var.gateway_https_qualification.request_certificate, false)
    error_message = "HTTPS qualification requires the explicit production gateway-check Certificate request."
  }
}

locals {
  private_gateway_enabled = nonsensitive(var.private_gateway != null) && local.envoy_enabled
  private_gateway_https   = local.private_gateway_enabled ? nonsensitive(var.private_gateway.https_qualification) : false
  private_gateway_tls = local.private_gateway_https ? {
    hostname = local.gateway_https_qualification_hostname
    tls = {
      mode            = "Terminate"
      certificateRefs = [{ group = "", kind = "Secret", name = local.gateway_https_qualification_secret }]
    }
  } : null
  private_gateway_certificate = one(data.kubernetes_resource.private_gateway_certificate[*].object)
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

data "kubernetes_resource" "private_gateway_certificate" {
  count       = local.private_gateway_https && local.gateway_https_qualification_enabled ? 1 : 0
  api_version = "cert-manager.io/v1"
  kind        = "Certificate"
  metadata {
    name      = local.gateway_https_qualification_cert
    namespace = "envoy-gateway-system"
  }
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
      listeners = [merge({
        name     = "qualification"
        protocol = local.private_gateway_https ? "HTTPS" : "HTTP"
        port     = local.private_gateway_https ? 443 : 8080
        allowedRoutes = {
          kinds = [{ kind = "HTTPRoute" }]
          namespaces = {
            from     = "Selector"
            selector = { matchLabels = { "kubernetes.io/metadata.name" = "gateway-qualification" } }
          }
        }
      }, local.private_gateway_tls)]
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  lifecycle {
    precondition {
      condition = !local.private_gateway_https || try(
        local.private_gateway_certificate.spec.secretName == local.gateway_https_qualification_secret &&
        local.private_gateway_certificate.spec.issuerRef.name == local.gateway_https_qualification_issuer &&
        local.private_gateway_certificate.spec.issuerRef.kind == "Issuer" &&
        one(local.private_gateway_certificate.spec.dnsNames) == local.gateway_https_qualification_hostname &&
        anytrue([
          for condition in local.private_gateway_certificate.status.conditions :
          condition.type == "Ready" && condition.status == "True" &&
          condition.observedGeneration == local.private_gateway_certificate.metadata.generation
        ]),
        false,
      )
      error_message = "The exact production qualification Certificate must already be Ready before creating its HTTPS listener."
    }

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
