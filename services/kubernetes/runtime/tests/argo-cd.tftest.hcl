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
      length(kubernetes_manifest.argo_cd) == 0 &&
      length(kubernetes_secret_v1.argo_cd_destination) == 0 &&
      length(kubernetes_role_v1.argo_cd_talos) == 0 &&
      length(kubernetes_manifest.argo_cd_reporter) == 0 &&
      length(kubernetes_role_binding_v1.argo_cd_talos) == 0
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

run "talos_requires_the_platform" {
  command = plan
  variables {
    argo_cd_talos_enabled = true
  }
  expect_failures = [var.argo_cd_talos_enabled]
}

run "talos_destination_is_namespace_scoped" {
  command = plan
  variables {
    cluster_api = {
      kubeconfig_path = "/synthetic/kubeconfig"
      api_host        = "https://api.example.invalid:6443"
    }
    argo_cd_chart_archive = "/synthetic/argo-cd.tgz"
    argo_cd_talos_enabled = true
  }
  assert {
    condition = (
      one(kubernetes_secret_v1.argo_cd_destination).data.namespaces == "talos" &&
      one(kubernetes_secret_v1.argo_cd_destination).data.clusterResources == "false" &&
      length(kubernetes_manifest.argo_cd_sample_application) == 0 &&
      one(kubernetes_role_binding_v1.argo_cd_talos).metadata[0].namespace == "talos" &&
      one(one(kubernetes_role_binding_v1.argo_cd_talos).subject).namespace == "argocd" &&
      one(one(kubernetes_role_binding_v1.argo_cd_talos).subject).name == "argocd-application-controller" &&
      one(kubernetes_role_v1.argo_cd_talos).metadata[0].namespace == "talos" &&
      toset([for rule in one(kubernetes_role_v1.argo_cd_talos).rule :
        "${one(rule.api_groups)}/${one(rule.resources)}:${join(",", sort(rule.verbs))}"
        ]) == toset([
        "apps/deployments:create,get,list,patch,watch", "/services:create,get,list,patch,watch",
        "apps/replicasets:get,list,watch", "/pods:get,list,watch",
      ])
    )
    error_message = "Only the Argo controller may reconcile Talos Deployments and Services and observe their children."
  }
}

run "talos_and_sample_share_one_cluster_registration" {
  command = plan
  variables {
    cluster_api = {
      kubeconfig_path = "/synthetic/kubeconfig"
      api_host        = "https://api.example.invalid:6443"
    }
    argo_cd_chart_archive  = "/synthetic/argo-cd.tgz"
    argo_cd_talos_enabled  = true
    argo_cd_sample_enabled = true
  }
  assert {
    condition = (
      one(kubernetes_secret_v1.argo_cd_destination).data.namespaces == "argo-cd-sample,talos" &&
      one(kubernetes_secret_v1.argo_cd_destination).data.server == "https://kubernetes.default.svc" &&
      toset([for rule in one(kubernetes_role_v1.argo_cd_sample).rule :
        "${one(rule.api_groups)}/${one(rule.resources)}:${join(",", sort(rule.verbs))}"
        ]) == toset([
        "apps/deployments:create,get,list,patch,watch", "/services:list,watch",
        "apps/replicasets:get,list,watch", "/pods:get,list,watch",
      ]) &&
      one(kubernetes_manifest.argo_cd_sample_project[0].manifest.spec.namespaceResourceWhitelist).kind == "Deployment"
    )
    error_message = "The shared cache needs Service list/watch in the sample namespace without Service writes."
  }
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
      kubernetes_role_binding_v1.argo_cd_sample[0].metadata[0].namespace == "argo-cd-sample" &&
      one(kubernetes_secret_v1.argo_cd_destination).data.namespaces == "argo-cd-sample" &&
      alltrue([for rule in one(kubernetes_role_v1.argo_cd_sample).rule : !contains(rule.resources, "services")]) &&
      length(kubernetes_role_v1.argo_cd_talos) == 0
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
      kubernetes_manifest.argo_cd_reporter["sample"].manifest.spec.concurrencyPolicy == "Forbid" &&
      one([
        for volume in kubernetes_manifest.argo_cd_reporter["sample"].manifest.spec.jobTemplate.spec.template.spec.volumes :
        volume.csi.driver if volume.name == "github"
      ]) == "secrets-store.csi.k8s.io"
    )
    error_message = "Reporter jobs must serialize observations and mount the App key through CSI."
  }
}

run "talos_reporter_has_an_independent_identity_and_private_destination" {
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
    argo_cd_talos_enabled  = true
    argo_cd_sample_enabled = true
    argo_cd_sample_release = {
      chart_repository = "ghcr.io/example/chart"
      chart_digest     = "sha256:${sha256("sample")}"
      image_repository = "ghcr.io/example/image"
    }
    argo_cd_sample_reporter = {
      image                  = "ghcr.io/example/tools@sha256:${sha256("tools")}"
      github_app_id          = 101
      github_installation_id = 102
      key_path               = "kv/data/kubernetes/gitops-test"
    }
    argo_cd_talos_reporter = {
      image                  = "ghcr.io/example/tools@sha256:${sha256("tools")}"
      github_app_id          = 201
      github_installation_id = 202
      key_path               = "kv/data/kubernetes/talos-test"
      github_repository      = "example/delivery"
      chart_repository       = "ghcr.io/example/app/charts/app"
      chart_digest           = "sha256:${sha256("chart")}"
      image_repository       = "ghcr.io/example/app"
      database_host          = "db.example.invalid"
      otlp_endpoint          = "http://collector.example.invalid:4318"
      installation_ids       = ["123", "456"]
    }
  }

  assert {
    condition = (
      length(kubernetes_manifest.argo_cd_reporter) == 2 &&
      one(output.argo_cd_talos_reporter_key_enrollment.secret_paths) == "kv/data/kubernetes/talos-test" &&
      one(output.argo_cd_reporter_key_enrollment.secret_paths) == "kv/data/kubernetes/gitops-test" &&
      one(kubernetes_role_binding_v1.argo_cd_reporter["talos-rollout"].subject).namespace == "talos-reporter" &&
      kubernetes_role_v1.argo_cd_reporter["talos-rollout"].metadata[0].namespace == "talos" &&
      one(one(kubernetes_role_v1.argo_cd_reporter["talos-application"].rule).resource_names) == "talos" &&
      toset([for rule in kubernetes_role_v1.argo_cd_reporter["talos-rollout"].rule :
        "${one(rule.resources)}:${join(",", rule.resource_names)}:${join(",", rule.verbs)}"
      ]) == toset(["services:talos:get", "deployments:talos:get", "replicasets::list", "pods::list"])
    )
    error_message = "Each reporter needs a separate key, account and read-only rollout scope."
  }

  assert {
    condition = (
      kubernetes_manifest.argo_cd_reporter["talos"].manifest.spec.suspend &&
      kubernetes_manifest.argo_cd_reporter["talos"].manifest.spec.concurrencyPolicy == "Forbid" &&
      kubernetes_manifest.argo_cd_reporter_network["talos"].manifest.metadata.namespace == "talos-reporter" &&
      { for setting in one(kubernetes_manifest.argo_cd_reporter["talos"].manifest.spec.jobTemplate.spec.template.spec.containers).env :
        setting.name => setting.value
        } == {
        GITOPS_APPLICATION            = "talos"
        GITOPS_CHART_DIGEST           = var.argo_cd_talos_reporter.chart_digest
        GITOPS_CHART_REPOSITORY       = "oci://ghcr.io/example/app/charts/app"
        GITOPS_GITHUB_APP_ID          = "201"
        GITOPS_GITHUB_APP_KEY_FILE    = "/run/gitops/github-app.pem"
        GITOPS_GITHUB_INSTALLATION_ID = "202"
        GITOPS_GITHUB_REPOSITORY      = "example/delivery"
        GITOPS_HELM_VALUES = jsonencode({
          databaseHost    = "db.example.invalid"
          installationIds = ["123", "456"]
          otlpEndpoint    = "http://collector.example.invalid:4318"
          nodeSelector = {
            "homelab.io/role"                                      = "worker"
            "homelab.node-restriction.kubernetes.io/secrets-ready" = "true"
          }
        })
        GITOPS_IMAGE_REPOSITORY = "ghcr.io/example/app"
      }
    )
    error_message = "Talos must start suspended and bind the private policy and Checks installation."
  }
}

run "talos_reporter_cannot_share_the_gateway_credential" {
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
    argo_cd_chart_archive         = "/synthetic/argo-cd.tgz"
    argo_cd_talos_enabled         = true
    gateway_dns01_credential_path = "kv/data/kubernetes/shared"
    argo_cd_talos_reporter = {
      image                  = "ghcr.io/example/tools@sha256:${sha256("tools")}"
      github_app_id          = 201
      github_installation_id = 202
      key_path               = "kv/data/kubernetes/shared"
      github_repository      = "example/delivery"
      chart_repository       = "ghcr.io/example/app/charts/app"
      chart_digest           = "sha256:${sha256("chart")}"
      image_repository       = "ghcr.io/example/app"
      database_host          = "db.example.invalid"
      otlp_endpoint          = "http://collector.example.invalid:4318"
      installation_ids       = ["123"]
    }
  }
  expect_failures = [var.argo_cd_talos_reporter]
}
