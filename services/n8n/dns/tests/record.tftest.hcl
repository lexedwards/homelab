mock_provider "technitium" {}

variables {
  technitium_server_url = "https://dns.example.invalid"
  private_gateway       = { zone = "private.example.invalid", address = "10.203.0.15" }
}

run "publishes_only_the_private_n8n_address_without_overwriting" {
  command = plan
  assert {
    condition = (
      technitium_record.n8n.zone == "private.example.invalid" &&
      technitium_record.n8n.name == "n8n.private.example.invalid" &&
      technitium_record.n8n.type == "A" &&
      technitium_record.n8n.value == "10.203.0.15" &&
      !technitium_record.n8n.overwrite
    )
    error_message = "The DNS root must publish only the n8n address without replacing an existing recordset."
  }
}

run "rejects_a_public_address" {
  command = plan
  variables {
    private_gateway = { zone = "private.example.invalid", address = "203.0.113.15" }
  }
  expect_failures = [var.private_gateway]
}
