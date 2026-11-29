# A read-only login role for operational checks on the hosted sessions database, replacing use of the owner's
# Supabase management token (#owner-decisions 252646880748613632). Code only: applying it needs the owner's
# separate go, and its credential is issued through the applying job, never by hand or over Relay.
#
# The sessions tables have row-level security, so a plain grant would read zero rows silently. The role therefore
# gets NO table privileges and no USAGE on the sessions schema. It gets EXECUTE on a few SECURITY DEFINER functions
# in a private <role>_ops schema, each returning only the aggregates or booleans one check needs (the consumer's
# list, neon-exit-lead-2), never an org, workspace, user or session id and never row content. The functions run as
# the applying principal. Every one first pins search_path to pg_catalog, pg_temp (set_config as the first
# statement: the provider's postgresql_function cannot set proconfig), names every object schema-qualified, and
# raises an error instead of returning zero if its owner cannot see past RLS on a table it reads.

locals {
  ops  = "${var.role_name}_ops"
  gate = var.org_id_tables
  # Enter: remember the caller's search_path, then pin a trusted one. Leave: restore the caller's, so the pin
  # (transaction-local without a function SET clause) never leaks into the caller's next statement.
  pin       = "caller_path := pg_catalog.current_setting('search_path'); PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);"
  leave     = "PERFORM pg_catalog.set_config('search_path', caller_path, true);"
  rls_check = "PERFORM ${local.ops}._assert_owner_reads(%s);"
  # The admission-gate union (org_id from each gate table), generated from validated identifiers: static SQL.
  gate_union = join(" UNION ", [for t in local.gate : "SELECT g.org_id FROM sessions.${t} AS g"])
  gate_array = join(", ", [for t in local.gate : "'sessions.${t}'::pg_catalog.regclass"])
  all_tables = concat(["sessions.session_index", "sessions.ingest_buffer_admission", "sessions.ingest_seed_source_epochs"], [for t in local.gate : "sessions.${t}"])
  all_array  = join(", ", [for t in local.all_tables : "'${t}'::pg_catalog.regclass"])

  functions = {
    session_activity = {
      args    = []
      returns = "TABLE(pid integer, usename name, application_name text, backend_type text, state text, backend_start timestamptz, xact_start timestamptz, query_start timestamptz, state_change timestamptz, wait_event_type text, wait_event text, backend_xid xid, backend_xmin xid)"
      body    = <<-SQL
        DECLARE
          caller_path text;
        BEGIN
          ${local.pin}
          -- This database only; never query text or client address.
          RETURN QUERY SELECT a.pid, a.usename, a.application_name, a.backend_type, a.state, a.backend_start,
                 a.xact_start, a.query_start, a.state_change, a.wait_event_type, a.wait_event, a.backend_xid,
                 a.backend_xmin
            FROM pg_catalog.pg_stat_activity AS a
           WHERE a.datid = (SELECT d.oid FROM pg_catalog.pg_database AS d WHERE d.datname = pg_catalog.current_database());
          ${local.leave}
        END
      SQL
    }
    migration_ledger = {
      args    = []
      returns = "TABLE(name text, sha256 text)"
      body    = <<-SQL
        DECLARE
          caller_path text;
        BEGIN
          ${local.pin}
          ${format(local.rls_check, "ARRAY['sessions.__96bulls_migrations'::pg_catalog.regclass]")}
          RETURN QUERY SELECT m.name, m.sha256 FROM sessions.__96bulls_migrations AS m ORDER BY m.name;
          ${local.leave}
        END
      SQL
    }
    buffer_admission_summary = {
      args    = []
      returns = "TABLE(rows bigint, orgs bigint)"
      body    = <<-SQL
        DECLARE
          caller_path text;
        BEGIN
          ${local.pin}
          ${format(local.rls_check, "ARRAY['sessions.ingest_buffer_admission'::pg_catalog.regclass]")}
          RETURN QUERY SELECT pg_catalog.count(*), pg_catalog.count(DISTINCT a.org_id) FROM sessions.ingest_buffer_admission AS a;
          ${local.leave}
        END
      SQL
    }
    admission_gap_summary = {
      args    = []
      returns = "TABLE(index_orgs bigint, unadmitted bigint, seed_only bigint, blocked_other bigint)"
      body    = <<-SQL
        DECLARE
          caller_path text;
        BEGIN
          ${local.pin}
          ${format(local.rls_check, "ARRAY[${local.all_array}]")}
          RETURN QUERY
          WITH idx AS (SELECT DISTINCT i.org_id FROM sessions.session_index AS i),
               un AS (SELECT x.org_id FROM idx AS x WHERE NOT EXISTS (SELECT 1 FROM sessions.ingest_buffer_admission AS a WHERE a.org_id = x.org_id)),
               gate AS (${local.gate_union}),
               seed AS (SELECT DISTINCT s.org_id FROM sessions.ingest_seed_source_epochs AS s)
          SELECT (SELECT pg_catalog.count(*) FROM idx),
                 (SELECT pg_catalog.count(*) FROM un),
                 (SELECT pg_catalog.count(*) FROM un WHERE EXISTS (SELECT 1 FROM seed WHERE seed.org_id = un.org_id) AND NOT EXISTS (SELECT 1 FROM gate WHERE gate.org_id = un.org_id)),
                 (SELECT pg_catalog.count(*) FROM un WHERE EXISTS (SELECT 1 FROM gate WHERE gate.org_id = un.org_id));
          ${local.leave}
        END
      SQL
    }
    admission_gap_by_table = {
      args    = []
      returns = "TABLE(table_name text, unadmitted_orgs bigint)"
      body    = <<-SQL
        DECLARE
          caller_path text;
        BEGIN
          ${local.pin}
          ${format(local.rls_check, "ARRAY[${local.all_array}]")}
          RETURN QUERY
          WITH idx AS (SELECT DISTINCT i.org_id FROM sessions.session_index AS i),
               un AS (SELECT x.org_id FROM idx AS x WHERE NOT EXISTS (SELECT 1 FROM sessions.ingest_buffer_admission AS a WHERE a.org_id = x.org_id))
          ${join("\n          UNION ALL ", [for t in concat(["ingest_seed_source_epochs"], local.gate) : "SELECT '${t}'::text, (SELECT pg_catalog.count(*) FROM un WHERE EXISTS (SELECT 1 FROM sessions.${t} AS g WHERE g.org_id = un.org_id))"])};
          ${local.leave}
        END
      SQL
    }
    orgs_admitted = {
      args    = [{ name = "org_ids", type = "text[]" }]
      returns = "TABLE(requested bigint, admitted bigint)"
      body    = <<-SQL
        DECLARE
          caller_path text;
        BEGIN
          ${local.pin}
          IF org_ids IS NULL OR pg_catalog.cardinality(org_ids) > 500 THEN
            RAISE EXCEPTION 'orgs_admitted: pass 1 to 500 org ids' USING ERRCODE = '22023';
          END IF;
          ${format(local.rls_check, "ARRAY['sessions.ingest_buffer_admission'::pg_catalog.regclass]")}
          RETURN QUERY SELECT pg_catalog.count(DISTINCT r.id),
                 pg_catalog.count(DISTINCT r.id) FILTER (WHERE EXISTS (SELECT 1 FROM sessions.ingest_buffer_admission AS a WHERE a.org_id = r.id))
            FROM pg_catalog.unnest(org_ids) AS r(id);
          ${local.leave}
        END
      SQL
    }
    session_index_recent = {
      args    = [{ name = "since", type = "timestamptz" }]
      returns = "TABLE(created bigint)"
      body    = <<-SQL
        DECLARE
          caller_path text;
        BEGIN
          ${local.pin}
          ${format(local.rls_check, "ARRAY['sessions.session_index'::pg_catalog.regclass]")}
          -- No "unindexed" count: indexed_at defaults to now(), so it is not a searchable-yet signal.
          RETURN QUERY SELECT pg_catalog.count(*) FROM sessions.session_index AS i WHERE i.created_at >= since;
          ${local.leave}
        END
      SQL
    }
    session_index_summary = {
      args    = []
      returns = "TABLE(live_estimate bigint, distinct_orgs bigint, distinct_workspaces bigint)"
      body    = <<-SQL
        DECLARE
          caller_path text;
        BEGIN
          ${local.pin}
          ${format(local.rls_check, "ARRAY['sessions.session_index'::pg_catalog.regclass]")}
          RETURN QUERY SELECT (SELECT s.n_live_tup FROM pg_catalog.pg_stat_user_tables AS s WHERE s.relid = 'sessions.session_index'::pg_catalog.regclass),
                 pg_catalog.count(DISTINCT i.org_id), pg_catalog.count(DISTINCT (i.org_id, i.workspace_id))
            FROM sessions.session_index AS i;
          ${local.leave}
        END
      SQL
    }
  }
}

resource "postgresql_role" "readonly" {
  name                                = var.role_name
  login                               = true
  inherit                             = false
  roles                               = []
  connection_limit                    = var.connection_limit
  statement_timeout                   = var.statement_timeout_ms
  idle_in_transaction_session_timeout = var.idle_in_transaction_timeout_ms # an idle read transaction holds back xmin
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

resource "postgresql_schema" "ops" {
  database = var.database
  name     = local.ops
  # Owned by the applying principal; PUBLIC gets no USAGE on a new schema.
}

# Fails loudly when the owner (the applying principal) cannot read a table past RLS: a zero would read as "clear".
resource "postgresql_function" "assert_owner_reads" {
  database         = var.database
  schema           = postgresql_schema.ops.name
  name             = "_assert_owner_reads"
  returns          = "void"
  language         = "plpgsql"
  volatility       = "STABLE"
  security_definer = true
  arg {
    name = "tables"
    type = "regclass[]"
  }
  body = <<-SQL
    DECLARE
      t pg_catalog.regclass;
      me pg_catalog.oid;
      bypass boolean;
      caller_path text := pg_catalog.current_setting('search_path');
    BEGIN
      PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);
      -- Privileged lookups only after the pin.
      SELECT r.oid, r.rolsuper OR r.rolbypassrls INTO me, bypass FROM pg_catalog.pg_roles AS r WHERE r.rolname = pg_catalog."current_user"();
      FOREACH t IN ARRAY tables LOOP
        IF NOT pg_catalog.has_table_privilege(t, 'SELECT') THEN
          RAISE EXCEPTION 'readonly ops: % is not readable by the function owner', t USING ERRCODE = '42501';
        END IF;
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_class AS c WHERE c.oid = t AND c.relrowsecurity
                     AND NOT bypass AND (c.relowner <> me OR c.relforcerowsecurity)) THEN
          RAISE EXCEPTION 'readonly ops: row-level security on % hides rows from the function owner; refusing to return a count', t USING ERRCODE = '42501';
        END IF;
      END LOOP;
      PERFORM pg_catalog.set_config('search_path', caller_path, true);
    END
  SQL
}

resource "postgresql_function" "check" {
  for_each         = local.functions
  database         = var.database
  schema           = postgresql_schema.ops.name
  name             = each.key
  returns          = each.value.returns
  language         = "plpgsql"
  volatility       = "STABLE"
  security_definer = true
  dynamic "arg" {
    for_each = each.value.args
    content {
      name = arg.value.name
      type = arg.value.type
    }
  }
  body       = each.value.body
  depends_on = [postgresql_function.assert_owner_reads]
}

# The role reaches the schema only after PUBLIC's EXECUTE is revoked and its own EXECUTE is in place, so a partial
# apply never leaves it able to call a function that is still PUBLIC-executable. Replacements are covered by the
# owner's creator-wide default revoke (README prerequisite 3a), verified before apply.
resource "postgresql_grant" "ops_usage" {
  database    = var.database
  role        = postgresql_role.readonly.name
  schema      = postgresql_schema.ops.name
  object_type = "schema"
  privileges  = ["USAGE"]
  depends_on  = [postgresql_grant.public_revoke, postgresql_grant.execute]
}

# PUBLIC's default EXECUTE is revoked on every function in the ops schema (helper included); only the role gets
# EXECUTE, and only on the check functions.
resource "postgresql_grant" "public_revoke" {
  database    = var.database
  role        = "public"
  schema      = postgresql_schema.ops.name
  object_type = "function"
  privileges  = []
  depends_on  = [postgresql_function.check, postgresql_function.assert_owner_reads]
}

resource "postgresql_grant" "execute" {
  database    = var.database
  role        = postgresql_role.readonly.name
  schema      = postgresql_schema.ops.name
  object_type = "function"
  objects     = keys(local.functions)
  privileges  = ["EXECUTE"]
  depends_on  = [postgresql_grant.public_revoke]
}
