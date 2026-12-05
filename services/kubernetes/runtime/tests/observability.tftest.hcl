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
    condition = (
      one(kubernetes_network_policy_v1.observability_envoy_metrics[0].spec[0].pod_selector).match_labels["homelab.io/telemetry-role"] == "cluster" &&
      one(one(kubernetes_network_policy_v1.observability_envoy_metrics[0].spec[0].egress).ports).port == "19001" &&
      one(one(one(kubernetes_network_policy_v1.observability_envoy_metrics[0].spec[0].egress).to).namespace_selector).match_labels["kubernetes.io/metadata.name"] == "envoy-gateway-system" &&
      one(one(one(kubernetes_network_policy_v1.observability_envoy_metrics[0].spec[0].egress).to).pod_selector).match_labels["control-plane"] == "envoy-gateway"
    )
    error_message = "Allow only the cluster collector to scrape the controller pods on port 19001."
  }
}
