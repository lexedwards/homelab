mock_provider "kubernetes" {}
mock_provider "external" {}
mock_provider "vault" {}

run "argo_cd_leaves_the_cluster_unchanged_when_disabled" {
  command = plan

  assert {
    condition = (
      length(kubernetes_namespace_v1.argo_cd) == 0 &&
      length(kubernetes_manifest.argo_cd_crd) == 0 &&
      length(kubernetes_manifest.argo_cd) == 0
    )
    error_message = "The runtime must not install any Argo CD resources by default."
  }
}

run "argo_cd_requires_an_explicit_cluster_connection" {
  command = plan

  variables {
    argo_cd_chart_archive = "/synthetic/argo-cd.tgz"
  }

  expect_failures = [var.argo_cd_chart_archive]
}
