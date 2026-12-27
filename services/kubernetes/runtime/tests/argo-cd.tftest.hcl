mock_provider "kubernetes" {}
mock_provider "external" {}
mock_provider "vault" {}

override_data {
  target = data.external.argo_cd[0]
  values = {
    result = {
      content     = "c3ludGhldGljLWNoYXJ0"
      definitions = <<-JSON
        {
          "applications.argoproj.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"applications.argoproj.io"}},
          "applicationsets.argoproj.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"applicationsets.argoproj.io"}},
          "appprojects.argoproj.io": {"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":"appprojects.argoproj.io"}}
        }
      JSON
    }
  }
}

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

run "argo_cd_sample_requires_the_platform" {
  command = plan

  variables {
    argo_cd_sample_enabled = true
  }

  expect_failures = [var.argo_cd_sample_enabled]
}

run "argo_cd_installs_into_the_private_namespace_with_separately_owned_crds" {
  command = plan

  variables {
    cluster_api = {
      kubeconfig_path = "/synthetic/kubeconfig"
      api_host        = "https://api.example.invalid:6443"
    }
    argo_cd_chart_archive = "/synthetic/argo-cd.tgz"
  }

  assert {
    condition = (
      kubernetes_namespace_v1.argo_cd[0].metadata[0].labels["pod-security.kubernetes.io/enforce"] == "restricted" &&
      kubernetes_manifest.argo_cd[0].manifest.spec.targetNamespace == "argocd" &&
      kubernetes_manifest.argo_cd[0].manifest.spec.chartContent == "c3ludGhldGljLWNoYXJ0" &&
      !yamldecode(kubernetes_manifest.argo_cd[0].manifest.spec.valuesContent).crds.install &&
      toset(keys(kubernetes_manifest.argo_cd_crd)) == toset([
        "applications.argoproj.io", "applicationsets.argoproj.io", "appprojects.argoproj.io",
      ])
    )
    error_message = "The verified chart must target the restricted namespace and leave all three CRDs to OpenTofu."
  }
}

run "argo_cd_sample_reconciles_only_the_intended_workload" {
  command = plan

  variables {
    cluster_api = {
      kubeconfig_path = "/synthetic/kubeconfig"
      api_host        = "https://api.example.invalid:6443"
    }
    argo_cd_chart_archive  = "/synthetic/argo-cd.tgz"
    argo_cd_sample_enabled = true
  }

  assert {
    condition = (
      one(kubernetes_manifest.argo_cd_sample_project[0].manifest.spec.sourceRepos) == "https://github.com/lexedwards/homelab.git" &&
      one(kubernetes_manifest.argo_cd_sample_project[0].manifest.spec.destinations).namespace == "argo-cd-sample" &&
      one(kubernetes_manifest.argo_cd_sample_project[0].manifest.spec.clusterResourceBlacklist).kind == "*" &&
      one(kubernetes_manifest.argo_cd_sample_project[0].manifest.spec.namespaceResourceWhitelist).kind == "Deployment" &&
      kubernetes_role_binding_v1.argo_cd_sample[0].metadata[0].namespace == "argo-cd-sample"
    )
    error_message = "The project and role binding must limit reconciliation to the private sample."
  }

  assert {
    condition = (
      kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.source.targetRevision == "refs/heads/main" &&
      kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.syncPolicy.automated.selfHeal &&
      !kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.syncPolicy.automated.prune
    )
    error_message = "The sample must reconcile the reviewed branch and correct drift without pruning."
  }
}
