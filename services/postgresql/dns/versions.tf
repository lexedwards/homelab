terraform {
  required_version = ">= 1.11.0"

  required_providers {
    technitium = {
      source  = "registry.terraform.io/darkhonor/technitium"
      version = "= 1.3.0"
    }
  }
}
