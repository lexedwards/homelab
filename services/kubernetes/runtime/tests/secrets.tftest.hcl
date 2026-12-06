mock_provider "kubernetes" {
  mock_data "kubernetes_config_map_v1" {
    defaults = { data = { "ca.crt" = "synthetic-cluster-CA" } }
  }
  mock_data "kubernetes_resource" {
    defaults = {
      object = {
        metadata = { uid = "synthetic-worker-uid" }
        status   = { addresses = [{ type = "InternalIP", address = "192.0.2.21" }] }
      }
    }
  }
}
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
    ssh_user        = "operator"
    workers         = ["only-worker"]
  }
  openbao_endpoint_file = abspath("./tests/openbao-endpoint.json")
  secrets_platform = {
    auth_mount   = "test-cluster"
    api_audience = "synthetic-audience"
    workers = {
      only-worker = { node_uid = "synthetic-worker-uid", host_key = "ssh-ed25519 dGVzdA==" }
    }
  }
}

run "secret_delivery_supports_one_reviewed_worker" {
  command = plan

  assert {
    condition     = toset(keys(kubernetes_labels.secrets_worker)) == toset(["only-worker"])
    error_message = "Secret readiness must cover the reviewed worker cohort without requiring a fixed two-worker topology."
  }
  assert {
    condition     = kubernetes_manifest.secrets_chart["openbao-provider"].manifest.spec.chartContent == "c3ludGhldGljLWNoYXJ0"
    error_message = "The native chart definition must embed the verified download result."
  }
}

run "dns01_uses_separate_roles_for_one_exact_record" {
  command = plan
  variables {
    gateway_dns01_credential_path = "kv/data/kubernetes/acme-test"
  }

  assert {
    condition = (
      output.gateway_dns01_credential_access.writer.secret_paths == tolist(["kv/data/kubernetes/acme-test"]) &&
      output.gateway_dns01_credential_access.reader.role != output.gateway_dns01_credential_access.writer.token_role &&
      vault_token_auth_backend_role.gateway_dns01_reader[0].allowed_policies == toset(["kubernetes-gateway-dns01-read"]) &&
      vault_token_auth_backend_role.gateway_dns01_reader[0].token_explicit_max_ttl == 900 &&
      !vault_token_auth_backend_role.gateway_dns01_reader[0].renewable
    )
    error_message = "Enrollment and Secret projection must use separate short-lived roles for the exact approved record."
  }
}
