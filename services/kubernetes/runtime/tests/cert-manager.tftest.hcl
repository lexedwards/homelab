mock_provider "kubernetes" {}
mock_provider "vault" {}

mock_provider "external" {}

run "runtime_does_not_install_cert_manager_by_default" {
  command = plan

  assert {
    condition     = length(kubernetes_namespace_v1.cert_manager) == 0 && length(kubernetes_manifest.cert_manager) == 0
    error_message = "Certificate management must remain off until explicitly enabled."
  }

  assert {
    condition     = length(kubernetes_manifest.gateway_dns01_staging_issuer) == 0 && length(kubernetes_manifest.gateway_dns01_staging_certificate) == 0
    error_message = "The runtime must not request a staging certificate by default."
  }

  assert {
    condition     = length(kubernetes_manifest.gateway_https_qualification_issuer) == 0 && length(kubernetes_manifest.gateway_https_qualification_certificate) == 0
    error_message = "The runtime must not request a production qualification certificate by default."
  }

  assert {
    condition     = length(kubernetes_manifest.gateway_n8n_certificate) == 0
    error_message = "The runtime must not request an n8n certificate by default."
  }
}

run "gateway_dns01_staging_requires_a_public_DNS_view" {
  command = plan
  variables {
    gateway_dns01_staging = { hostname = "gateway-check.example.invalid" }
  }
  expect_failures = [var.gateway_dns01_staging]
}

run "cert_manager_requires_a_verified_connection" {
  command = plan
  variables {
    cert_manager_chart_archive = "/synthetic/cert-manager.tgz"
  }
  expect_failures = [var.cert_manager_chart_archive]
}

run "cert_manager_refuses_an_unverified_chart_archive" {
  command = plan
  variables {
    cluster_api = {
      kubeconfig_path = "/synthetic/kubeconfig"
      api_host        = "https://api.example.invalid:6443"
    }
    cert_manager_chart_archive = abspath("./tests/cert-manager.tftest.hcl")
  }
  expect_failures = [kubernetes_manifest.cert_manager[0]]
}
