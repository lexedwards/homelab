mock_provider "kubernetes" {}
mock_provider "vault" {}

variables {
  cluster_api = {
    kubeconfig_path = "/synthetic/kubeconfig"
    api_host        = "https://api.example.invalid"
  }
  openbao = {
    endpoint    = "https://secrets.example.invalid"
    auth_mount  = "test-auth"
    audience    = "synthetic"
    kv_api_path = "kv/data/test/talos"
  }
  postgresql_ipv4 = "192.0.2.15"
}

run "bootstrap_without_a_sender" {
  command = plan

  assert {
    condition = (
      length(one(kubernetes_network_policy_v1.receiver.spec).ingress) == 0 &&
      length(one(kubernetes_network_policy_v1.receiver.spec).egress) == 3 &&
      alltrue([for rule in one(kubernetes_network_policy_v1.receiver.spec).egress :
        length(rule.to) == 1 && length(rule.ports) > 0
      ]) &&
      anytrue([for rule in one(kubernetes_network_policy_v1.receiver.spec).egress :
        try(one(one(rule.to).ip_block).cidr == "192.0.2.15/32" && one(rule.ports).port == "5432", false)
      ]) &&
      anytrue([for rule in one(kubernetes_network_policy_v1.receiver.spec).egress :
        try(
          one(one(rule.to).namespace_selector).match_labels["kubernetes.io/metadata.name"] == "observability-system" &&
          one(one(rule.to).pod_selector).match_labels["homelab.io/telemetry-role"] == "application" &&
          one(rule.ports).port == "4318" && one(rule.ports).protocol == "TCP", false
        )
      ])
    )
    error_message = "Keep intake closed and restrict database access to one host."
  }

  assert {
    condition = (
      one(output.value_enrollment.secret_paths) == "kv/data/test/talos" &&
      output.value_enrollment.address == "https://secrets.example.invalid"
    )
    error_message = "The enrollment token may write only the supplied KV record."
  }
}

run "one_private_sender" {
  command = plan
  variables {
    private_sender = { namespace = "test-source", application = "replay" }
  }

  assert {
    condition = (
      one(one(one(one(kubernetes_network_policy_v1.receiver.spec).ingress).from).namespace_selector).match_labels["kubernetes.io/metadata.name"] == "test-source" &&
      one(one(one(one(kubernetes_network_policy_v1.receiver.spec).ingress).from).pod_selector).match_labels["app.kubernetes.io/name"] == "replay" &&
      one(one(one(kubernetes_network_policy_v1.receiver.spec).ingress).ports).port == "8080"
    )
    error_message = "Intake requires both the approved namespace and the sender label."
  }
}
