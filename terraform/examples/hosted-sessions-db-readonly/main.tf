# A read-only login role for operational checks on the hosted sessions database, replacing use of the owner's
# Supabase management token (#owner-decisions 252646880748613632). Code only: applying it needs the owner's
# separate go, and its credential is issued through the applying job, never by hand or over Relay.
#
# Least privilege, from the consumer's stated reads (neon-exit-lead-2):
# - column-level SELECT only, never whole tables. It allows reading the granted columns' individual values (not only
#   aggregates); the granted columns are org ids, timestamps, counts and migration names/hashes, never content;
# - no pg_read_all_stats: that would expose every role's current SQL text. Instead, one SECURITY DEFINER function
#   (owned by the applying principal, which must itself see all sessions) returns pg_stat_activity's operational
#   columns only, never query text or client address, for the drain and long-transaction checks;
# - catalog views (pg_locks, pg_settings, pg_roles, pg_proc, pg_class, pg_stat_user_tables, ...) are readable by any
#   role and need no grant; neither do to_regclass / to_regprocedure;
# - no function EXECUTE grants, nothing writable, no CREATE, no TEMP granted here. PUBLIC's defaults (database TEMP,
#   routine EXECUTE) still apply to every role, so the hosted database must meet the README prerequisites, checked
#   before apply; this root makes no cluster- or database-wide revocations itself.

locals {
  schema = "sessions"
  fixed_grants = {
    "__96bulls_migrations"      = ["name", "sha256"]
    "session_index"             = ["org_id", "created_at", "indexed_at"]
    "ingest_buffer_admission"   = ["org_id", "count"]
    "ingest_seed_source_epochs" = ["org_id"]
  }
  # The fixed grants win over the admission-gate list (validation refuses an overlap, this keeps it safe anyway).
  column_grants = merge({ for t in var.org_id_tables : t => ["org_id"] }, local.fixed_grants)
}

resource "postgresql_role" "readonly" {
  name              = var.role_name
  login             = true
  inherit           = false
  roles             = []
  connection_limit  = var.connection_limit
  statement_timeout = var.statement_timeout_ms
  # An idle open transaction holds back backend_xmin and blocks vacuum on the hot ingest tables.
  idle_in_transaction_session_timeout = var.idle_in_transaction_timeout_ms
  password_wo                         = var.password_wo
  password_wo_version                 = var.password_wo_version

  superuser                 = false
  create_database           = false
  create_role               = false
  replication               = false
  bypass_row_level_security = false
}

resource "postgresql_grant" "connect" {
  database    = var.database
  role        = postgresql_role.readonly.name
  object_type = "database"
  privileges  = ["CONNECT"] # no CREATE, no TEMPORARY
}

resource "postgresql_grant" "schema_usage" {
  database    = var.database
  role        = postgresql_role.readonly.name
  schema      = local.schema
  object_type = "schema"
  privileges  = ["USAGE"] # no CREATE
}

resource "postgresql_grant" "columns" {
  for_each    = local.column_grants
  database    = var.database
  role        = postgresql_role.readonly.name
  schema      = local.schema
  object_type = "column"
  objects     = [each.key]
  columns     = each.value
  privileges  = ["SELECT"]
}

# --- Session activity without query text ---

resource "postgresql_schema" "ops" {
  database = var.database
  name     = "${var.role_name}_ops"
  # Owned by the applying principal; PUBLIC gets no USAGE on a new schema.
}

resource "postgresql_function" "activity" {
  database         = var.database
  schema           = postgresql_schema.ops.name
  name             = "session_activity"
  returns          = "TABLE(pid integer, usename name, application_name text, backend_type text, state text, backend_start timestamptz, xact_start timestamptz, query_start timestamptz, state_change timestamptz, wait_event_type text, wait_event text, backend_xid xid, backend_xmin xid)"
  language         = "sql"
  volatility       = "STABLE"
  security_definer = true
  # Fully qualified, no arguments, no query or client_addr columns: nothing a caller can steer.
  body = <<-SQL
    SELECT a.pid, a.usename, a.application_name, a.backend_type, a.state, a.backend_start, a.xact_start,
           a.query_start, a.state_change, a.wait_event_type, a.wait_event, a.backend_xid, a.backend_xmin
      FROM pg_catalog.pg_stat_activity AS a
  SQL
}

resource "postgresql_grant" "ops_usage" {
  database    = var.database
  role        = postgresql_role.readonly.name
  schema      = postgresql_schema.ops.name
  object_type = "schema"
  privileges  = ["USAGE"]
}

resource "postgresql_grant" "activity_public_revoke" {
  database    = var.database
  role        = "public"
  schema      = postgresql_schema.ops.name
  object_type = "function"
  objects     = [postgresql_function.activity.name]
  privileges  = [] # revoke PostgreSQL's default PUBLIC EXECUTE
}

resource "postgresql_grant" "activity_execute" {
  database    = var.database
  role        = postgresql_role.readonly.name
  schema      = postgresql_schema.ops.name
  object_type = "function"
  objects     = [postgresql_function.activity.name]
  privileges  = ["EXECUTE"]
}
