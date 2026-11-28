variable "bucket" {
  description = "Bucket from the approved publisher scope."
  type        = string
  sensitive   = true
  nullable    = false
}

variable "object_key" {
  description = "Exact key from the approved publisher scope. Do not reuse another publisher's key."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^routes/[a-z]([a-z0-9-]{0,58}[a-z0-9])?\\.json$", var.object_key))
    error_message = "Supply one assigned route key, not a prefix, bucket URL or wildcard."
  }
}

variable "declaration_file" {
  description = "Operator-protected file containing a small, secret-free JSON route or withdrawal declaration."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(jsondecode(file(var.declaration_file)))
    error_message = "Supply an existing JSON declaration file."
  }
}

resource "aws_s3_object" "route" {
  bucket       = var.bucket
  key          = var.object_key
  source       = var.declaration_file
  source_hash  = filesha256(var.declaration_file)
  content_type = "application/json"

  lifecycle {
    prevent_destroy = true

    postcondition {
      condition     = try(length(self.version_id) > 0 && self.version_id != "null", false)
      error_message = "The object store did not return a version ID. Do not approve an unversioned route."
    }
  }
}

output "release" {
  description = "Object version and expected SHA-256 from the local source. Verify the downloaded bytes before activation."
  sensitive   = true
  value = {
    object_key      = aws_s3_object.route.key
    version_id      = aws_s3_object.route.version_id
    expected_sha256 = aws_s3_object.route.source_hash
  }
}
