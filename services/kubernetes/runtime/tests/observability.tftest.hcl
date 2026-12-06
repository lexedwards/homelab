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

run "application_otlp_ingress_allows_only_n8n_main_on_both_ports" {
  command = plan

  assert {
    condition = (
      one(one(kubernetes_network_policy_v1.observability_application_ingest[0].spec).pod_selector).match_labels["homelab.io/telemetry-role"] == "application" &&
      toset([
        for port in one(one(kubernetes_network_policy_v1.observability_application_ingest[0].spec).ingress).ports :
        "${port.protocol}/${port.port}"
      ]) == toset(["TCP/4317", "TCP/4318"]) &&
      one(one(one(one(kubernetes_network_policy_v1.observability_application_ingest[0].spec).ingress).from).namespace_selector).match_labels == tomap({
        "kubernetes.io/metadata.name" = "n8n"
      }) &&
      one(one(one(one(kubernetes_network_policy_v1.observability_application_ingest[0].spec).ingress).from).pod_selector).match_labels == tomap({
        "app.kubernetes.io/name"      = "n8n"
        "app.kubernetes.io/instance"  = "n8n"
        "app.kubernetes.io/component" = "main"
      })
    )
    error_message = "Only n8n main in the n8n namespace may reach application Alloy, and only on TCP 4317 and 4318."
  }
}
