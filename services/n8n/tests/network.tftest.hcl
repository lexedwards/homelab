mock_provider "helm" {}
mock_provider "vault" {}
mock_provider "kubernetes" {
  mock_data "kubernetes_storage_class_v1" {
    defaults = { reclaim_policy = "Retain" }
  }
}

variables {
  cluster_api = {
    kubeconfig_path = "/synthetic/kubeconfig"
    api_host        = "https://api.example.invalid"
  }
  openbao = {
    endpoint    = "https://secrets.example.invalid"
    auth_mount  = "test-auth"
    audience    = "synthetic-n8n"
    kv_api_path = "kv/data/test/n8n"
  }
  postgresql         = { hostname = "database.example.invalid", ipv4 = "192.0.2.15" }
  storage_class_name = "retained-storage"
  launch             = false
  private_gateway    = null

  allow_unrestricted_egress = false
  integration_https_cidrs   = []
}

run "restricted_egress_permits_only_dns_postgresql_and_application_otlp" {
  command = plan

  assert {
    condition = alltrue([
      for rule in one(kubernetes_network_policy_v1.n8n.spec).egress :
      length(rule.to) > 0 && length(rule.ports) > 0
    ]) && length(one(kubernetes_network_policy_v1.n8n.spec).egress) == 3
    error_message = "Restricted egress must have only three bounded rules."
  }

  assert {
    condition = anytrue([
      for rule in one(kubernetes_network_policy_v1.n8n.spec).egress :
      toset([for port in rule.ports : "${port.protocol}/${port.port}"]) == toset(["TCP/4317", "TCP/4318"]) &&
      try(
        one(one(rule.to).namespace_selector).match_labels["kubernetes.io/metadata.name"] == "observability-system" &&
        one(one(rule.to).pod_selector).match_labels["homelab.io/telemetry-role"] == "application",
        false
      )
    ])
    error_message = "Allow OTLP only to the application collector in observability-system."
  }
}

run "unrestricted_egress_is_explicit_and_does_not_open_ingress" {
  command = plan
  variables {
    allow_unrestricted_egress = true
  }

  assert {
    condition = (
      length(one(kubernetes_network_policy_v1.n8n.spec).ingress) == 0 &&
      contains(one(kubernetes_network_policy_v1.n8n.spec).policy_types, "Ingress") &&
      anytrue([
        for rule in one(kubernetes_network_policy_v1.n8n.spec).egress :
        length(rule.to) == 0 && length(rule.ports) == 0
      ])
    )
    error_message = "The opt-in must allow egress to every destination and port without opening ingress."
  }
}
