mock_provider "kubernetes" {
  mock_data "kubernetes_resource" {
    defaults = {
      object = {
        metadata = { annotations = { "gateway.networking.k8s.io/bundle-version" = "v1.6.3" } }
        spec     = { versions = [{ name = "v1", served = true }] }
      }
    }
  }
}

mock_provider "vault" {}

mock_provider "external" {
  mock_data "external" {
    defaults = {
      result = {
        content          = "c3ludGhldGljLWNoYXJ0"
        controller_chart = "c3ludGhldGljLWNoYXJ0"
        definitions      = <<-JSON
          {
            "backends.gateway.envoyproxy.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"backends.gateway.envoyproxy.io"}},
            "backendtrafficpolicies.gateway.envoyproxy.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"backendtrafficpolicies.gateway.envoyproxy.io"}},
            "clienttrafficpolicies.gateway.envoyproxy.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"clienttrafficpolicies.gateway.envoyproxy.io"}},
            "envoyextensionpolicies.gateway.envoyproxy.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"envoyextensionpolicies.gateway.envoyproxy.io"}},
            "envoypatchpolicies.gateway.envoyproxy.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"envoypatchpolicies.gateway.envoyproxy.io"}},
            "envoyproxies.gateway.envoyproxy.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"envoyproxies.gateway.envoyproxy.io"}},
            "httproutefilters.gateway.envoyproxy.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"httproutefilters.gateway.envoyproxy.io"}},
            "securitypolicies.gateway.envoyproxy.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"securitypolicies.gateway.envoyproxy.io"}}
          }
        JSON
      }
    }
  }
}

variables {
  cluster_api = {
    kubeconfig_path = "/synthetic/kubeconfig"
    api_host        = "https://api.example.invalid:6443"
  }
  observability = {
    cluster_name        = "test-cluster"
    warehouse_url       = "https://warehouse.example.invalid:4318"
    warehouse_ipv4      = "192.0.2.30"
    warehouse_port      = 4318
    dns_ipv4            = "192.0.2.10"
    node_ipv4_addresses = ["192.0.2.21"]
    api_ipv4_addresses  = ["192.0.2.20"]
  }
}

override_data {
  target = data.kubernetes_resource.private_gateway_pool
  values = {
    object = {
      spec = {
        blocks          = [{ start = "10.203.0.10", stop = "10.203.0.20" }]
        serviceSelector = { matchLabels = { "homelab.io/service-pool" = "test-pool" } }
      }
    }
  }
}

override_data {
  target = data.kubernetes_resource.private_gateway_announcement
  values = {
    object = {
      spec = {
        serviceSelector = { matchLabels = { "homelab.io/service-pool" = "test-pool" } }
        nodeSelector    = { matchLabels = { "homelab.io/role" = "worker" } }
        loadBalancerIPs = true
        externalIPs     = false
      }
    }
  }
}

run "collector_does_not_scrape_an_unconfigured_Envoy_controller" {
  command = plan

  assert {
    condition = (
      !strcontains(yamldecode(kubernetes_manifest.observability_chart[0].manifest.spec.valuesContent).collectors.cluster.extraConfig, "integrations/envoy-gateway") &&
      length(kubernetes_network_policy_v1.observability_envoy_metrics) == 0
    )
    error_message = "Observability alone must not add an Envoy scrape or a policy to allow it."
  }
}

run "collector_scrapes_the_Envoy_controller_when_both_are_enabled" {
  command = plan
  variables {
    envoy_gateway = {
      controller_archive = "/synthetic/controller.tgz"
      crds_archive       = "/synthetic/crds.tgz"
    }
  }
  assert {
    condition     = strcontains(yamldecode(kubernetes_manifest.observability_chart[0].manifest.spec.valuesContent).collectors.cluster.extraConfig, "integrations/envoy-gateway")
    error_message = "The native observability release must configure an Envoy Gateway scrape when the controller is enabled."
  }

  assert {
    condition     = length(kubernetes_manifest.private_gateway) == 0 && length(kubernetes_manifest.private_gateway_proxy) == 0 && length(kubernetes_manifest.private_gateway_class) == 0
    error_message = "Installing the controller and its scrape must not implicitly create a Gateway listener."
  }

  assert {
    condition = (
      one(kubernetes_network_policy_v1.observability_envoy_metrics[0].spec[0].pod_selector).match_labels["homelab.io/telemetry-role"] == "cluster" &&
      one(one(kubernetes_network_policy_v1.observability_envoy_metrics[0].spec[0].egress).ports).port == "19001" &&
      one(one(one(kubernetes_network_policy_v1.observability_envoy_metrics[0].spec[0].egress).to).namespace_selector).match_labels["kubernetes.io/metadata.name"] == "envoy-gateway-system" &&
      one(one(one(kubernetes_network_policy_v1.observability_envoy_metrics[0].spec[0].egress).to).pod_selector).match_labels["control-plane"] == "envoy-gateway"
    )
    error_message = "Allow only the cluster collector to scrape the controller pods on port 19001."
  }
}

run "private_listener_uses_only_the_requested_Cilium_address" {
  command = plan
  variables {
    observability = null
    envoy_gateway = {
      controller_archive = "/synthetic/controller.tgz"
      crds_archive       = "/synthetic/crds.tgz"
    }
    private_gateway = {
      pool    = "test-pool"
      address = "10.203.0.15"
    }
  }
  assert {
    condition = (
      kubernetes_manifest.private_gateway_proxy[0].manifest.spec.provider.kubernetes.envoyService.annotations["lbipam.cilium.io/ips"] == "10.203.0.15" &&
      kubernetes_manifest.private_gateway_proxy[0].manifest.spec.provider.kubernetes.envoyService.labels["homelab.io/service-pool"] == "test-pool" &&
      kubernetes_manifest.private_gateway_proxy[0].manifest.spec.provider.kubernetes.envoyService.loadBalancerClass == "io.cilium/l2-announcer" &&
      kubernetes_manifest.private_gateway_proxy[0].manifest.spec.provider.kubernetes.envoyService.externalTrafficPolicy == "Cluster" &&
      !kubernetes_manifest.private_gateway_proxy[0].manifest.spec.provider.kubernetes.envoyService.allocateLoadBalancerNodePorts
    )
    error_message = "The listener must use the explicit private pool and address without allocating NodePorts."
  }

  assert {
    condition = (
      one(kubernetes_manifest.private_gateway[0].manifest.spec.listeners).allowedRoutes.namespaces.selector.matchLabels["kubernetes.io/metadata.name"] == "gateway-qualification" &&
      one(one(kubernetes_manifest.private_gateway[0].manifest.spec.listeners).allowedRoutes.kinds).kind == "HTTPRoute" &&
      one(kubernetes_manifest.private_gateway[0].manifest.spec.listeners).protocol == "HTTP" &&
      one(kubernetes_manifest.private_gateway[0].manifest.spec.listeners).port == 8080
    )
    error_message = "The qualification listener must only attach HTTP routes from its owned synthetic namespace."
  }
}

run "HTTPS_listener_requires_an_explicit_production_certificate" {
  command = plan
  variables {
    observability = null
    envoy_gateway = {
      controller_archive = "/synthetic/controller.tgz"
      crds_archive       = "/synthetic/crds.tgz"
    }
    private_gateway = {
      pool                = "test-pool"
      address             = "10.203.0.15"
      https_qualification = true
    }
  }
  expect_failures = [var.private_gateway]
}

run "n8n_listener_requires_its_own_certificate_request" {
  command = plan
  variables {
    observability = null
    envoy_gateway = {
      controller_archive = "/synthetic/controller.tgz"
      crds_archive       = "/synthetic/crds.tgz"
    }
    private_gateway = {
      pool      = "test-pool"
      address   = "10.203.0.15"
      n8n_https = true
    }
  }
  expect_failures = [var.private_gateway]
}

run "private_listener_rejects_an_address_outside_the_selected_pool" {
  command = plan
  variables {
    observability = null
    envoy_gateway = {
      controller_archive = "/synthetic/controller.tgz"
      crds_archive       = "/synthetic/crds.tgz"
    }
    private_gateway = {
      pool    = "test-pool"
      address = "10.203.0.21"
    }
  }
  expect_failures = [kubernetes_manifest.private_gateway[0]]
}
