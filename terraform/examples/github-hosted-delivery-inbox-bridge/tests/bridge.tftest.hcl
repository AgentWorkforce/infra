mock_provider "github" {}

variables {
  import_existing = false
  # The authoritative live list the proposed membership is checked against (protected CI sets it in production).
  live_baseline_value = "{\"version\":1,\"mode\":\"on\",\"orgs\":[\"org_b\",\"org_a\"]}"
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

run "wave_appends_with_ttl_and_approved_removal" {
  command = plan
  variables {
    mode                = "on"
    witness_ttl_seconds = 1814400
    orgs = [
      { id = "org_b", basis = "baseline" },
      { id = "org_new", basis = "wave", evidence = "receipt-1" },
    ]
    approved_removals = [{ id = "org_a", evidence = "removal-receipt-1" }]
  }
  assert {
    condition     = output.summary.addition_count == 1 && output.summary.removal_count == 1
    error_message = "One addition and one approved removal against the live list."
  }
  assert {
    condition     = nonsensitive(github_actions_environment_variable.delivery_inbox_bridge.value) == "{\"version\":1,\"mode\":\"on\",\"orgs\":[\"org_b\",\"org_new\"],\"witnessTtlSeconds\":1814400}"
    error_message = "A wave org is appended and the TTL is the last key."
  }
}

run "off_has_two_keys" {
  command = plan
  variables {
    mode                = "off"
    live_baseline_value = "{\"version\":1,\"mode\":\"off\"}"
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

run "partial_list_refused" {
  # Dropping a live org without an approved removal.
  command = plan
  variables {
    mode = "on"
    orgs = [{ id = "org_b", basis = "baseline" }]
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "new_org_labeled_baseline_refused" {
  # An org that is not live is an addition, whatever its label, and needs wave + evidence.
  command = plan
  variables {
    mode = "on"
    orgs = [
      { id = "org_b", basis = "baseline" },
      { id = "org_a", basis = "baseline" },
      { id = "org_c", basis = "baseline" },
    ]
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "new_org_labeled_baseline_with_evidence_refused" {
  command = plan
  variables {
    mode = "on"
    orgs = [
      { id = "org_b", basis = "baseline" },
      { id = "org_a", basis = "baseline" },
      { id = "org_c", basis = "baseline", evidence = "receipt-2" },
    ]
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "approved_removal_of_a_kept_org_refused" {
  command = plan
  variables {
    mode              = "on"
    orgs              = [{ id = "org_b", basis = "baseline" }, { id = "org_a", basis = "baseline" }]
    approved_removals = [{ id = "org_a", evidence = "removal-receipt-1" }]
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "removal_without_evidence_refused" {
  command = plan
  variables {
    mode              = "on"
    orgs              = [{ id = "org_b", basis = "baseline" }]
    approved_removals = [{ id = "org_a", evidence = " " }]
  }
  expect_failures = [var.approved_removals]
}

run "unreadable_live_value_refused" {
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_b", basis = "baseline" }]
    live_baseline_value = "not json"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}


run "missing_baseline_refused" {
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = null
  }
  expect_failures = [var.live_baseline_value]
}

run "empty_baseline_refused" {
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "  "
  }
  expect_failures = [var.live_baseline_value]
}

run "unknown_mode_baseline_refused" {
  # A mode other than on/off is not a bridge document.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"maybe\",\"orgs\":[\"org_b\"]}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "on_without_orgs_baseline_refused" {
  # on without an org list.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"on\"}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "on_with_empty_orgs_baseline_refused" {
  # on with an empty org list.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"on\",\"orgs\":[]}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "non_string_org_baseline_refused" {
  # A non-string org.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"on\",\"orgs\":[\"org_b\",5]}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "wrong_version_baseline_refused" {
  # An unsupported version.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":2,\"mode\":\"on\",\"orgs\":[\"org_b\"]}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "extra_key_baseline_refused" {
  # An unknown key.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"on\",\"orgs\":[\"org_b\"],\"extra\":true}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "off_with_extra_key_baseline_refused" {
  # off with more than two keys.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"off\",\"orgs\":[]}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "bad_ttl_baseline_refused" {
  # A witness lifetime outside 14-30 days.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"on\",\"orgs\":[\"org_b\"],\"witnessTtlSeconds\":60}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "non_object_baseline_refused" {
  # Valid JSON that is not a bridge object.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "[\"org_b\"]"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "baseline_with_ttl_accepted" {
  command = plan
  variables {
    mode                = "on"
    witness_ttl_seconds = 1814400
    orgs                = [{ id = "org_b", basis = "baseline" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"on\",\"orgs\":[\"org_b\"],\"witnessTtlSeconds\":1814400}"
  }
  assert {
    condition     = output.summary.addition_count == 0 && output.summary.removal_count == 0
    error_message = "A valid on document with a witness lifetime is accepted."
  }
}

run "object_orgs_baseline_refused" {
  # orgs as a JSON object: its values must not be treated as members.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "org_new", basis = "wave", evidence = "r1" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"on\",\"orgs\":{\"slot\":\"fixture\"}}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}

run "object_orgs_baseline_member_not_trusted" {
  # Even labeled baseline, "fixture" is not a live member when orgs is an object.
  command = plan
  variables {
    mode                = "on"
    orgs                = [{ id = "fixture", basis = "baseline" }]
    live_baseline_value = "{\"version\":1,\"mode\":\"on\",\"orgs\":{\"slot\":\"fixture\"}}"
  }
  expect_failures = [github_actions_environment_variable.delivery_inbox_bridge]
}
