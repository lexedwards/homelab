variable "private_gateway" {
  description = "Existing Cilium pool, private IPv4 address and opt-in HTTPS listeners. Null creates no listener."
  type = object({
    pool                = string
    address             = string
    https_qualification = optional(bool, false)
    n8n_https           = optional(bool, false)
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

  validation {
    condition     = var.private_gateway == null ? true : !var.private_gateway.n8n_https || try(var.gateway_n8n_https.request_certificate, false)
    error_message = "The n8n HTTPS listener requires the explicit n8n Certificate request."
  }
}

locals {
  private_gateway_enabled = nonsensitive(var.private_gateway != null) && local.envoy_enabled
  private_gateway_https   = local.private_gateway_enabled ? nonsensitive(var.private_gateway.https_qualification) : false
  private_gateway_n8n     = local.private_gateway_enabled ? nonsensitive(var.private_gateway.n8n_https) : false

  private_gateway_https_names = concat(
    local.private_gateway_https && local.gateway_https_qualification_enabled ? ["qualification"] : [],
    local.private_gateway_n8n && local.gateway_n8n_enabled ? ["n8n"] : [],
  )
  private_gateway_https_frontends = {
    qualification = {
      namespace   = "gateway-qualification"
      hostname    = local.gateway_https_qualification_hostname
      certificate = local.gateway_https_qualification_cert
      secret      = local.gateway_https_qualification_secret
    }
    n8n = {
      namespace   = "n8n"
      hostname    = local.gateway_n8n_hostname
      certificate = local.gateway_n8n_cert
      secret      = local.gateway_n8n_secret
    }
  }
  private_gateway_https_listeners = [
    for name in local.private_gateway_https_names : {
      name     = name
      protocol = "HTTPS"
      port     = 443
      hostname = local.private_gateway_https_frontends[name].hostname
      tls = {
        mode            = "Terminate"
        certificateRefs = [{ group = "", kind = "Secret", name = local.private_gateway_https_frontends[name].secret }]
      }
      allowedRoutes = {
        kinds = [{ kind = "HTTPRoute" }]
        namespaces = {
          from     = "Selector"
          selector = { matchLabels = { "kubernetes.io/metadata.name" = local.private_gateway_https_frontends[name].namespace } }
        }
      }
    }
  ]
  private_gateway_http_pilot = [{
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
  for_each    = toset(local.private_gateway_https_names)
  api_version = "cert-manager.io/v1"
  kind        = "Certificate"
  metadata {
    name      = local.private_gateway_https_frontends[each.key].certificate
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
      listeners = concat(
        local.private_gateway_https || local.private_gateway_n8n ? [] : local.private_gateway_http_pilot,
        local.private_gateway_https_listeners,
      )
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  lifecycle {
    precondition {
      condition = alltrue([
        for name, result in data.kubernetes_resource.private_gateway_certificate : try(
          result.object.spec.secretName == local.private_gateway_https_frontends[name].secret &&
          result.object.spec.issuerRef.name == local.gateway_https_qualification_issuer &&
          result.object.spec.issuerRef.kind == "Issuer" &&
          one(result.object.spec.dnsNames) == local.private_gateway_https_frontends[name].hostname &&
          anytrue([
            for condition in result.object.status.conditions :
            condition.type == "Ready" && condition.status == "True" &&
            condition.observedGeneration == result.object.metadata.generation
          ]),
          false,
        )
      ])
      error_message = "Each HTTPS listener requires its exact production Certificate to be Ready before the Gateway changes."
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
