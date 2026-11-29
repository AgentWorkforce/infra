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
    condition     = toset(postgresql_role.readonly.roles) == toset(["pg_read_all_stats"])
    error_message = "The only membership is pg_read_all_stats (other roles' sessions in pg_stat_activity)."
  }
  assert {
    condition     = postgresql_role.readonly.connection_limit == 3 && postgresql_role.readonly.statement_timeout == 30000
    error_message = "Connection and statement limits default to 3 and 30s."
  }
  assert {
    condition     = toset(postgresql_grant.connect.privileges) == toset(["CONNECT"]) && toset(postgresql_grant.schema_usage.privileges) == toset(["USAGE"])
    error_message = "Database CONNECT and schema USAGE only: no CREATE, no TEMPORARY."
  }
  assert {
    condition     = alltrue([for g in postgresql_grant.columns : g.object_type == "column" && toset(g.privileges) == toset(["SELECT"]) && g.schema == "sessions" && length(g.columns) > 0])
    error_message = "Every table grant is column-level SELECT in the sessions schema; never a whole table."
  }
  assert {
    condition = (
      toset(postgresql_grant.columns["__96bulls_migrations"].columns) == toset(["name", "sha256"]) &&
      toset(postgresql_grant.columns["session_index"].columns) == toset(["org_id", "created_at", "indexed_at"]) &&
      toset(postgresql_grant.columns["ingest_buffer_admission"].columns) == toset(["org_id", "count"]) &&
      toset(postgresql_grant.columns["ingest_seed_source_epochs"].columns) == toset(["org_id"]) &&
      length(postgresql_grant.columns) == 4
    )
    error_message = "The fixed grants are exactly the consumer's stated columns."
  }
}

run "admission_gate_tables_get_org_id_only" {
  command = plan
  variables {
    org_id_tables = ["ingest_uploads", "upload_manifests"]
  }
  assert {
    condition     = length(postgresql_grant.columns) == 6 && toset(postgresql_grant.columns["ingest_uploads"].columns) == toset(["org_id"]) && toset(postgresql_grant.columns["upload_manifests"].columns) == toset(["org_id"])
    error_message = "Each admission-gate table adds org_id only."
  }
}

run "refuses_other_tables_and_bad_limits" {
  command = plan
  variables {
    org_id_tables        = ["session_index"]
    connection_limit     = 50
    statement_timeout_ms = 0
    role_name            = "Bad-Name"
  }
  expect_failures = [var.org_id_tables, var.connection_limit, var.statement_timeout_ms, var.role_name]
}

run "fixed_grants_cannot_be_overridden" {
  command = plan
  variables {
    org_id_tables = ["ingest_buffer_admission", "ingest_uploads", "ingest_uploads"]
  }
  expect_failures = [var.org_id_tables]
}
