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
  postgresql_ipv4 = cidrhost("10.0.0.0/8", 15)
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
        try(one(one(rule.to).ip_block).cidr == "${var.postgresql_ipv4}/32" && one(rule.ports).port == "5432", false)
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
    condition = { for name, file in local.runtime_files : name => "${file.secret_path}#${file.secret_key}" } == {
      "ca.pem"            = "kv/data/test/talos#ca_pem"
      "database-password" = "database/static-creds/talos#password"
      "webhook-secret"    = "kv/data/test/talos#webhook_secret"
    }
    error_message = "Map exactly the three chart filenames to the dedicated KV record and static database login."
  }

  assert {
    condition = (
      one(kubernetes_service_account_v1.runtime.metadata).name == "talos-runtime" &&
      one(kubernetes_service_account_v1.runtime.metadata).namespace == "talos" &&
      !kubernetes_service_account_v1.runtime.automount_service_account_token &&
      one(kubernetes_service_account_v1.runtime.image_pull_secret).name == "talos-pull" &&
      module.secret_delivery.secret_provider_class.name == "talos-files" &&
      module.secret_delivery.secret_provider_class.namespace == "talos" &&
      one(output.value_enrollment.secret_paths) == "kv/data/test/talos" &&
      output.value_enrollment.address == "https://secrets.example.invalid"
    )
    error_message = "Preserve the chart identity, pull secret and dedicated enrollment record."
  }
}

run "reject_plaintext_origin_at_root" {
  command = plan
  variables {
    openbao = {
      endpoint    = "http://secrets.example.invalid"
      auth_mount  = "test-auth"
      audience    = "synthetic"
      kv_api_path = "kv/data/test/talos"
    }
  }
  expect_failures = [var.openbao]
}

run "reject_non_private_database" {
  command = plan
  variables {
    postgresql_ipv4 = "192.0.2.15"
  }
  expect_failures = [var.postgresql_ipv4]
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
