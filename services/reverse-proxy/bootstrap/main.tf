provider "aws" {
  region                      = var.s3_region
  s3_use_path_style           = true
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true

  endpoints {
    s3 = var.s3_endpoint
  }
}

resource "aws_s3_bucket" "routes" {
  bucket        = var.route_bucket
  force_destroy = false

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "routes" {
  bucket = aws_s3_bucket.routes.id
  versioning_configuration {
    status = "Enabled"
  }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "routes" {
  bucket = aws_s3_bucket.routes.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

locals {
  bucket_scope = {
    endpoint = var.s3_endpoint
    region   = var.s3_region
    bucket   = aws_s3_bucket.routes.bucket
  }
  route_prefix = "routes/"
  route_keys   = { for id in var.route_ids : id => "${local.route_prefix}${id}.json" }
}
