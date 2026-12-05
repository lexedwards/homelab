terraform {
  required_version = ">= 1.11.0"
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "= 3.3.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "= 3.5.0"
    }
    vault = {
      source  = "hashicorp/vault"
      version = "= 5.13.0"
    }
  }
}

provider "helm" {
  kubernetes = {
    config_path = var.cluster_api.kubeconfig_path
    host        = var.cluster_api.api_host
    insecure    = false
  }
}

provider "kubernetes" {
  config_path = var.cluster_api.kubeconfig_path
  host        = var.cluster_api.api_host
  insecure    = false
}

provider "vault" {
  address          = var.openbao.endpoint
  skip_child_token = true
  skip_tls_verify  = false
}
