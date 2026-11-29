mock_provider "postgresql" {}

variables {
  database    = "sessions_test"
  password_wo = "test-only-not-a-secret"
}

run "least_privilege_defaults" {
  command = plan

  assert {
    condition     = postgresql_role.readonly.login && !postgresql_role.readonly.superuser && !postgresql_role.readonly.create_role && !postgresql_role.readonly.create_database && !postgresql_role.readonly.replication && !postgresql_role.readonly.bypass_row_level_security
    error_message = "A login role with no superuser, create, replication or RLS-bypass powers."
  }
  assert {
    condition     = length(postgresql_role.readonly.roles) == 0 && !postgresql_role.readonly.inherit
    error_message = "No role memberships (no pg_read_all_stats: it would expose every role's SQL text)."
  }
  assert {
    condition     = postgresql_role.readonly.connection_limit == 3 && postgresql_role.readonly.statement_timeout == 30000 && postgresql_role.readonly.idle_in_transaction_session_timeout == 60000
    error_message = "Connection, statement and idle-in-transaction limits default to 3, 30s and 60s."
  }
  assert {
    condition     = toset(postgresql_grant.connect.privileges) == toset(["CONNECT"]) && toset(postgresql_grant.ops_usage.privileges) == toset(["USAGE"]) && postgresql_grant.ops_usage.schema == "sessions_readonly_ops"
    error_message = "Database CONNECT and USAGE on the private ops schema only: no sessions schema, no table grants."
  }
  assert {
    condition     = toset(keys(postgresql_function.check)) == toset(["session_activity", "migration_ledger", "buffer_admission_summary", "admission_gap_summary", "admission_gap_by_table", "orgs_admitted", "session_index_recent", "session_index_summary"])
    error_message = "Exactly the consumer's checks, plus session activity."
  }
  assert {
    condition     = alltrue([for f in postgresql_function.check : f.security_definer && f.language == "plpgsql" && length(regexall("set_config\\('search_path', 'pg_catalog, pg_temp', true\\)", f.body)) == 1])
    error_message = "Every check is SECURITY DEFINER plpgsql that pins search_path to pg_catalog, pg_temp first."
  }
  assert {
    condition     = alltrue([for f in postgresql_function.check : length(regexall("set_config\\('search_path', caller_path, true\\)", f.body)) == 1])
    error_message = "Every check restores the caller's search_path before returning."
  }
  assert {
    condition     = alltrue([for k, f in postgresql_function.check : k == "session_activity" || length(regexall("_assert_owner_reads", f.body)) == 1])
    error_message = "Every table-reading check refuses (raises) when its owner cannot see past RLS."
  }
  assert {
    condition     = length(regexall("(?i)\\b(query|client_addr|client_hostname)\\b", postgresql_function.check["session_activity"].returns)) == 0 && length(regexall("current_database", postgresql_function.check["session_activity"].body)) == 1
    error_message = "session_activity returns no SQL text or client address, and only this database's sessions."
  }
  assert {
    condition     = alltrue([for k, f in postgresql_function.check : length(regexall("(?i)returns|table\\((.*)(org_id|workspace_id|user_id|session_id)", f.returns)) == 0 || k == "session_activity"])
    error_message = "No check returns an org, workspace, user or session id."
  }
  assert {
    condition     = postgresql_grant.public_revoke.role == "public" && length(postgresql_grant.public_revoke.privileges) == 0 && toset(postgresql_grant.execute.privileges) == toset(["EXECUTE"]) && !contains(postgresql_grant.execute.objects, "_assert_owner_reads")
    error_message = "PUBLIC EXECUTE is revoked on the ops schema; the role may execute the checks, never the helper."
  }
  assert {
    condition     = length(regexall("FROM sessions\\.", postgresql_function.check["admission_gap_summary"].body)) == 50
    error_message = "The gap summary covers the 47 default gate tables plus session_index, admission and seed epochs."
  }
}

run "orgs_admitted_is_capped" {
  command = plan
  assert {
    condition     = length(regexall("cardinality\\(org_ids\\) > 500", postgresql_function.check["orgs_admitted"].body)) == 1
    error_message = "orgs_admitted refuses more than 500 ids."
  }
}

run "refuses_bad_inputs" {
  command = plan
  variables {
    org_id_tables        = ["session_index", "x"]
    connection_limit     = 50
    statement_timeout_ms = 0
    role_name            = "Bad-Name"
  }
  expect_failures = [var.org_id_tables, var.connection_limit, var.statement_timeout_ms, var.role_name]
}

run "fixed_tables_cannot_be_gate_tables" {
  command = plan
  variables {
    org_id_tables = ["ingest_seed_source_epochs", "ingest_batches", "ingest_batches"]
  }
  expect_failures = [var.org_id_tables]
}

run "empty_gate_inventory_refused" {
  command = plan
  variables {
    org_id_tables = []
  }
  expect_failures = [var.org_id_tables]
}
