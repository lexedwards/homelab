mock_provider "kubernetes" {}
mock_provider "vault" {}

mock_provider "external" {
  mock_data "external" {
    defaults = { result = { content = "c3ludGhldGljLWNoYXJ0" } }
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

run "runtime_preserves_both_collectors_and_sends_traces_to_the_warehouse" {
  command = plan

  assert {
    condition = try(
      toset(keys(yamldecode(kubernetes_manifest.observability_chart[0].manifest.spec.valuesContent).collectors)) == toset(["application", "cluster"]) &&
      yamldecode(kubernetes_manifest.observability_chart[0].manifest.spec.valuesContent).destinations.warehouse.traces.enabled &&
      yamldecode(kubernetes_manifest.observability_chart[0].manifest.spec.valuesContent).destinations.warehouse.url == "https://warehouse.example.invalid:4318",
      false
    )
    error_message = "The native release must keep both collectors and forward traces to the configured warehouse."
  }
}

run "application_otlp_ingress_separates_http_only_talos_from_n8n_main" {
  command = plan

  assert {
    condition = (
      one(one(kubernetes_network_policy_v1.observability_application_ingest[0].spec).pod_selector).match_labels["homelab.io/telemetry-role"] == "application" &&
      { for rule in one(kubernetes_network_policy_v1.observability_application_ingest[0].spec).ingress :
        one(one(rule.from).namespace_selector).match_labels["kubernetes.io/metadata.name"] => {
          labels = one(one(rule.from).pod_selector).match_labels
          ports  = toset([for port in rule.ports : "${port.protocol}/${port.port}"])
        }
        } == {
        n8n = {
          labels = tomap({
            "app.kubernetes.io/name"      = "n8n"
            "app.kubernetes.io/instance"  = "n8n"
            "app.kubernetes.io/component" = "main"
          })
          ports = toset(["TCP/4317", "TCP/4318"])
        }
        talos = {
          labels = tomap({
            "app.kubernetes.io/name"     = "talos"
            "app.kubernetes.io/instance" = "talos"
          })
          ports = toset(["TCP/4318"])
        }
      }
    )
    error_message = "Restrict Talos to OTLP/HTTP while preserving both transports for n8n main."
  }
}
