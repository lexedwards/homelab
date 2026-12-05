variable "envoy_gateway" {
  description = "Verified local Envoy Gateway controller and CRD OCI chart archives. Null leaves the platform disabled."
  type = object({
    controller_archive = string
    crds_archive       = string
  })
  sensitive = true
  default   = null

  validation {
    condition = var.envoy_gateway == null ? true : (
      var.cluster_api != null &&
      startswith(var.envoy_gateway.controller_archive, "/") &&
      startswith(var.envoy_gateway.crds_archive, "/")
    )
    error_message = "Envoy Gateway requires an explicit cluster_api and two absolute verified chart archive paths."
  }
}

locals {
  envoy_enabled  = nonsensitive(var.envoy_gateway != null && var.cluster_api != null)
  envoy_platform = "${path.module}/../platform/envoy-gateway"
  envoy_pins     = jsondecode(file("${local.envoy_platform}/artifacts.json"))
  gateway_api_crds = toset([
    "gatewayclasses.gateway.networking.k8s.io",
    "gateways.gateway.networking.k8s.io",
    "httproutes.gateway.networking.k8s.io",
  ])
}

data "external" "envoy_gateway" {
  count   = local.envoy_enabled ? 1 : 0
  program = ["python3", "-B", "${path.module}/../scripts/charts/prepare-envoy-gateway.py"]
  query   = var.envoy_gateway
}

data "kubernetes_resource" "gateway_api_crd" {
  for_each    = local.envoy_enabled ? local.gateway_api_crds : toset([])
  api_version = "apiextensions.k8s.io/v1"
  kind        = "CustomResourceDefinition"
  metadata { name = each.key }
}

resource "kubernetes_namespace_v1" "envoy_gateway" {
  count = local.envoy_enabled ? 1 : 0
  metadata {
    name   = "envoy-gateway-system"
    labels = { "pod-security.kubernetes.io/enforce" = "restricted" }
  }
  lifecycle {
    prevent_destroy = true
    precondition {
      condition = alltrue([
        for crd in data.kubernetes_resource.gateway_api_crd :
        try(
          crd.object.metadata.annotations["gateway.networking.k8s.io/bundle-version"] == local.envoy_pins.gateway_api_version &&
          anytrue([for version in crd.object.spec.versions : version.name == "v1" && version.served]),
          false,
        )
      ])
      error_message = "The existing GatewayClass, Gateway, and HTTPRoute CRDs must serve v1 from the qualified standard bundle. Do not replace them through Envoy Gateway."
    }
  }
}

resource "kubernetes_manifest" "envoy_crd" {
  for_each = local.envoy_enabled ? toset(local.envoy_pins.envoy_crds) : toset([])
  manifest = jsondecode(data.external.envoy_gateway[0].result.definitions)[each.key]
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  wait {
    condition {
      type   = "Established"
      status = "True"
    }
  }
  depends_on = [kubernetes_namespace_v1.envoy_gateway]
  lifecycle { prevent_destroy = true }
}

resource "kubernetes_manifest" "envoy_gateway" {
  count = local.envoy_enabled ? 1 : 0
  manifest = {
    apiVersion = "helm.cattle.io/v1"
    kind       = "HelmChart"
    metadata = {
      name      = "envoy-gateway"
      namespace = "kube-system"
      annotations = {
        "homelab.io/chart-version" = local.envoy_pins.chart_version
        "homelab.io/chart-sha256"  = local.envoy_pins.controller_sha256
      }
    }
    spec = {
      chartContent    = data.external.envoy_gateway[0].result.controller_chart
      targetNamespace = kubernetes_namespace_v1.envoy_gateway[0].metadata[0].name
      timeout         = "10m0s"
      failurePolicy   = "retry"
      backOffLimit    = 0
      valuesContent   = file("${local.envoy_platform}/values.yaml")
    }
  }
  field_manager {
    name            = "homelab-opentofu"
    force_conflicts = false
  }
  depends_on = [kubernetes_manifest.envoy_crd]
  lifecycle { prevent_destroy = true }
}
