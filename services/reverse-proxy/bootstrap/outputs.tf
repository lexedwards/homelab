output "publishers" {
  description = "Exact object scope for each independently enrolled publisher; contains no credentials."
  sensitive   = true
  value = {
    for id, key in local.route_keys : id => merge(local.bucket_scope, {
      object_key = key
      policy = {
        Version = "2012-10-17"
        Statement = [{
          Effect   = "Allow"
          Action   = ["s3:GetObject", "s3:GetObjectTagging", "s3:PutObject"]
          Resource = ["${aws_s3_bucket.routes.arn}/${key}"]
        }]
      }
    })
  }
  depends_on = [
    aws_s3_bucket_versioning.routes,
    aws_s3_bucket_server_side_encryption_configuration.routes,
  ]
}

output "reader" {
  description = "Version-only scope for the proxy to fetch approved releases; contains no credentials."
  sensitive   = true
  value = merge(local.bucket_scope, {
    policy = {
      Version = "2012-10-17"
      Statement = [{
        Effect   = "Allow"
        Action   = ["s3:GetObjectVersion"]
        Resource = ["${aws_s3_bucket.routes.arn}/${local.route_prefix}*"]
      }]
    }
  })
  depends_on = [
    aws_s3_bucket_versioning.routes,
    aws_s3_bucket_server_side_encryption_configuration.routes,
  ]
}
