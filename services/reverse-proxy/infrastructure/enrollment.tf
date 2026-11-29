variable "openbao_reader" {
  description = "Private metadata from the proxy access root's reader output. Null leaves the guest unenrolled."
  type = object({
    address       = string
    auth_mount    = string
    role_name     = string
    role_id       = string
    reader_policy = string
    secret_path   = string
  })
  default   = null
  sensitive = true

  validation {
    condition = var.openbao_reader == null ? true : try(
      can(regex("^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$", var.openbao_reader.address)) &&
      can(regex("^[a-z][a-z0-9-]*$", var.openbao_reader.auth_mount)) &&
      can(regex("^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$", var.openbao_reader.role_id)) &&
      var.openbao_reader.role_name == "reverse-proxy-routes" &&
      var.openbao_reader.reader_policy == "reverse-proxy-routes-read" &&
      can(regex("^[a-z][a-z0-9-]*/data/[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$", var.openbao_reader.secret_path)) &&
      !contains(["sys", "auth", "identity", "cubbyhole"], split("/", var.openbao_reader.secret_path)[0]),
      false
    )
    error_message = "Supply the unchanged proxy access root reader output, without a token or SecretID."
  }
}

variable "enrollment_known_hosts_file" {
  description = "Independently verified guest SSH host key or host CA file; required when enrollment is enabled."
  type        = string
  default     = null
  sensitive   = true

  validation {
    condition     = var.openbao_reader == null || try(fileexists(pathexpand(var.enrollment_known_hosts_file)), false)
    error_message = "Automatic enrollment requires an independently verified guest known-hosts file."
  }
}

variable "openbao_issuer_token" {
  description = "Ephemeral token with only the proxy's wrapped SecretID issuer policy. Required for first enrollment only."
  type        = string
  default     = null
  ephemeral   = true
  sensitive   = true
}

variable "enrollment_revision" {
  description = "Change to retry the enrollment hook without replacing the VM or rotating an existing identity."
  type        = string
  default     = "1"
  nullable    = false
}

resource "terraform_data" "reader_enrollment" {
  count = nonsensitive(var.openbao_reader != null) ? 1 : 0
  triggers_replace = [
    sha256(jsonencode(var.openbao_reader)),
    try(filesha256(pathexpand(var.enrollment_known_hosts_file)), null),
    var.enrollment_revision,
  ]

  lifecycle {
    replace_triggered_by = [proxmox_virtual_environment_vm.proxy]
  }

  provisioner "local-exec" {
    command = "bash \"${path.module}/scripts/enroll-reader.sh\""
    environment = {
      PROXY_SSH_TARGET  = "${var.cloud_user}@${local.primary_ipv4}"
      PROXY_KNOWN_HOSTS = pathexpand(var.enrollment_known_hosts_file)
      PROXY_PIN_SHA256  = self.triggers_replace[1]
      PROXY_READER      = jsonencode(var.openbao_reader)
      BAO_ADDR          = var.openbao_reader.address
      BAO_AUTH_MOUNT    = var.openbao_reader.auth_mount
      BAO_TOKEN         = var.openbao_issuer_token == null ? "" : var.openbao_issuer_token
    }
  }
}
