mock_provider "vault" {}

variables {
  openbao_address = "https://bao.example.invalid"
}

run "no_enrollment_by_default" {
  command = plan
  assert {
    condition     = length(vault_policy.database_enrollment) == 0
    error_message = "Inventory access must not provision a database writer."
  }
}

run "separate_service_policy" {
  command = plan
  variables {
    database_enrollment = { service = "receiver", host = "db.example.invalid" }
  }
  assert {
    condition = nonsensitive(
      vault_policy.database_enrollment[0].name == "database-receiver-enroll" &&
      vault_policy.administrator.policy == file("administrator.hcl")
    )
    error_message = "Enrollment must not extend standing operator permissions."
  }
}

run "reject_wildcard" {
  command = plan
  variables {
    database_enrollment = { service = "receiver/*", host = "db.example.invalid" }
  }
  expect_failures = [var.database_enrollment]
}

run "reject_connection_options" {
  command = plan
  variables {
    database_enrollment = { service = "receiver", host = "db.example.invalid?sslmode=disable" }
  }
  expect_failures = [var.database_enrollment]
}
