mock_provider "github" {}

variables {
  import_existing = false
}

run "on_list_keeps_established_format" {
  command = plan
  variables {
    mode = "on"
    orgs = [
      { id = "org_b", basis = "baseline" },
      { id = "org_a", basis = "baseline" },
    ]
  }
  assert {
    condition     = nonsensitive(github_actions_environment_variable.delivery_inbox_bridge.value) == "{\"version\":1,\"mode\":\"on\",\"orgs\":[\"org_b\",\"org_a\"]}"
    error_message = "The value must keep key order, list order and compact JSON."
  }
  assert {
    condition     = output.summary.org_count == 2 && output.summary.baseline_count == 2 && output.summary.wave_count == 0
    error_message = "Summary counts are wrong."
  }
  assert {
    condition     = github_actions_environment_variable.delivery_inbox_bridge.environment == "production" && github_actions_environment_variable.delivery_inbox_bridge.repository == "relayhistory-cloud"
    error_message = "Targets the production environment of relayhistory-cloud."
  }
}

run "wave_appends_with_ttl" {
  command = plan
  variables {
    mode                = "on"
    witness_ttl_seconds = 1814400
    orgs = [
      { id = "org_b", basis = "baseline" },
      { id = "org_new", basis = "wave", evidence = "receipt-1" },
    ]
  }
  assert {
    condition     = nonsensitive(github_actions_environment_variable.delivery_inbox_bridge.value) == "{\"version\":1,\"mode\":\"on\",\"orgs\":[\"org_b\",\"org_new\"],\"witnessTtlSeconds\":1814400}"
    error_message = "A wave org is appended and the TTL is the last key."
  }
}

run "off_has_two_keys" {
  command = plan
  variables {
    mode = "off"
  }
  assert {
    condition     = nonsensitive(github_actions_environment_variable.delivery_inbox_bridge.value) == "{\"version\":1,\"mode\":\"off\"}"
    error_message = "An off list has exactly version and mode."
  }
}

run "mode_has_no_default" {
  command = plan
  variables {
    mode = "maybe"
  }
  expect_failures = [var.mode]
}

run "wave_without_evidence_fails" {
  command = plan
  variables {
    mode = "on"
    orgs = [{ id = "org_new", basis = "wave" }]
  }
  expect_failures = [var.orgs]
}

run "duplicate_org_fails" {
  command = plan
  variables {
    mode = "on"
    orgs = [{ id = "org_a", basis = "baseline" }, { id = "org_a", basis = "baseline" }]
  }
  expect_failures = [var.orgs]
}

run "non_segment_org_fails" {
  command = plan
  variables {
    mode = "on"
    orgs = [{ id = ".hidden", basis = "baseline" }]
  }
  expect_failures = [var.orgs]
}

run "on_without_orgs_fails" {
  command = plan
  variables {
    mode = "on"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "off_with_orgs_fails" {
  command = plan
  variables {
    mode = "off"
    orgs = [{ id = "org_a", basis = "baseline" }]
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "ttl_below_floor_fails" {
  command = plan
  variables {
    mode                = "on"
    witness_ttl_seconds = 86400
    orgs                = [{ id = "org_a", basis = "baseline" }]
  }
  expect_failures = [var.witness_ttl_seconds]
}

run "non_production_fails" {
  command = plan
  variables {
    mode        = "off"
    environment = "dev"
  }
  expect_failures = [var.environment]
}

run "oversize_fails_without_printing_ids" {
  command = plan
  variables {
    mode = "on"
    orgs = [for i in range(300) : { id = format("secretorg%04d", i), basis = "baseline" }]
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}
