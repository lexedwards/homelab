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
mock_provider "external" {
  mock_data "external" {
    defaults = { result = { content = "c3ludGhldGljLWNoYXJ0" } }
  }
}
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

run "argo_cd_sample_uses_the_release_ref_only_for_the_digest" {
  command = plan

  variables {
    cluster_api = {
      kubeconfig_path = "/synthetic/kubeconfig"
      api_host        = "https://api.example.invalid:6443"
    }
    argo_cd_chart_archive  = "/synthetic/argo-cd.tgz"
    argo_cd_sample_enabled = true
    argo_cd_sample_release = {
      chart_repository = "ghcr.io/example/chart"
      chart_digest     = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
      image_repository = "ghcr.io/example/image"
    }
  }

  assert {
    condition = (
      length(kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.sources) == 2 &&
      kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.sources[0].repoURL == "oci://ghcr.io/example/chart" &&
      kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.sources[0].targetRevision == "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" &&
      kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.sources[0].helm.valuesObject.imageRepository == "ghcr.io/example/image" &&
      one(kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.sources[0].helm.fileParameters).path == "$release/digests/argo-cd-sample.digest" &&
      kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.sources[1].targetRevision == "refs/heads/release-pins" &&
      !can(kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.sources[1].path) &&
      !can(kubernetes_manifest.argo_cd_sample_application[0].manifest.spec.source)
    )
    error_message = "The release ref must feed only the digest file to the reviewed, digest-pinned OCI chart."
  }
}

run "argo_cd_reporter_reads_only_the_sample_and_mounts_its_app_key" {
  command = plan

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
    argo_cd_chart_archive  = "/synthetic/argo-cd.tgz"
    argo_cd_sample_enabled = true
    argo_cd_sample_release = {
      chart_repository = "ghcr.io/example/chart"
      chart_digest     = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
      image_repository = "ghcr.io/example/image"
    }
    argo_cd_sample_reporter = {
      image                  = "ghcr.io/example/tools@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
      github_app_id          = 101
      github_installation_id = 102
      key_path               = "kv/data/kubernetes/gitops-test"
    }
  }

  assert {
    condition = (
      one(one(kubernetes_role_v1.argo_cd_reporter["application"].rule).resource_names) == "argo-cd-sample" &&
      one(one(kubernetes_role_v1.argo_cd_reporter["application"].rule).verbs) == "get" &&
      kubernetes_role_binding_v1.argo_cd_reporter["rollout"].metadata[0].namespace == "argo-cd-sample" &&
      alltrue([for rule in kubernetes_role_v1.argo_cd_reporter["rollout"].rule :
        length(setsubtract(rule.verbs, toset(["get", "list"]))) == 0
      ]) &&
      one(output.argo_cd_reporter_key_enrollment.secret_paths) == "kv/data/kubernetes/gitops-test"
    )
    error_message = "The reporter must be read-only in the two intended namespaces and enroll only its exact key record."
  }

  assert {
    condition = (
      kubernetes_manifest.argo_cd_reporter[0].manifest.spec.concurrencyPolicy == "Forbid" &&
      one([
        for volume in kubernetes_manifest.argo_cd_reporter[0].manifest.spec.jobTemplate.spec.template.spec.volumes :
        volume.csi.driver if volume.name == "github"
      ]) == "secrets-store.csi.k8s.io"
    )
    error_message = "Reporter jobs must serialize observations and mount the App key through CSI."
  }
}
