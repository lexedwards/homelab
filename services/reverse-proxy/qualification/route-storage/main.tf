terraform {
  required_version = ">= 1.11.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.73.0"
    }
  }
}

variable "endpoint" {
  type = string

  validation {
    condition     = can(regex("^http://127\\.0\\.0\\.1:[0-9]+$", var.endpoint))
    error_message = "Use the disposable RustFS listener on loopback."
  }
}

provider "aws" {
  region                      = "us-east-1"
  s3_use_path_style           = true
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true

  endpoints {
    s3 = var.endpoint
  }
}

resource "aws_s3_object" "route" {
  bucket       = "fixture-routes"
  key          = "routes/example.json"
  source       = "${path.module}/route.json"
  source_hash  = filemd5("${path.module}/route.json")
  content_type = "application/json"
}

output "version_id" {
  value = aws_s3_object.route.version_id
}
