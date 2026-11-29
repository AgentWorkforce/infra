# examples/hosted-sessions-db-readonly

A read-only login role on the hosted sessions database for operational checks: the migration ledger, admission
and cohort aggregates, and lock and activity views. It replaces use of the owner's Supabase management token
(#owner-decisions 252646880748613632). **Code only.** Applying it needs the owner's separate go, and the credential
is issued by the applying job, never by hand or over Relay.

## Privileges

The sessions tables have row-level security, so a plain grant would read zero rows silently. The role therefore
gets **no table privileges and no `USAGE` on `sessions`**. It gets only:

- `CONNECT` on the database, and `USAGE` on a private `<role>_ops` schema.
- `EXECUTE` on these `SECURITY DEFINER` functions in `<role>_ops`. They are owned and run by the applying
  principal, and they return aggregates or booleans only, never an org, workspace, user or session id, and never
  row content:

| Function | Returns |
|---|---|
| `migration_ledger()` | `name, sha256` of every ledger row |
| `buffer_admission_summary()` | admission rows, distinct orgs |
| `admission_gap_summary()` | orgs in `session_index`; unadmitted; unadmitted seed-only; unadmitted with a row in a gate table |
| `admission_gap_by_table()` | per gate table (and seed epochs): unadmitted orgs with a row there (table names only) |
| `orgs_admitted(org_ids text[])` | requested, admitted (counts; the caller supplies at most 500 ids) |
| `session_index_recent(since timestamptz)` | pointers created since (no "unindexed" count: `indexed_at` defaults to `now()`, so it isn't a searchable-yet signal) |
| `session_index_summary()` | live-row estimate (`pg_stat_user_tables`), distinct orgs, distinct org/workspace pairs |
| `session_activity()` | `pg_stat_activity` for **this database only**: pid, user, application, backend type, state, times, wait event, `backend_xid`/`backend_xmin`. **Never** query text or client address |

What the role can learn: aggregate counts, ledger names and hashes, and per-backend session metadata for this
database. `orgs_admitted` is by design a **membership check**: a caller can test up to 500 guessed org ids per call
for admission. It returns counts, never ids, and it's the consumer's stated check.

How the functions are hardened:
- Every function first saves the caller's `search_path`, pins `pg_catalog, pg_temp`, and restores the caller's
  path before returning. `set_config(..., true)` is transaction-local, so without the restore the pin would leak
  into the caller's next statement; the provider can't set a function `SET` clause. Privileged lookups run only
  after the pin.
- Every name in the bodies is schema-qualified, and the functions take no caller-built SQL.
- The 47 gate tables are compiled into static SQL from validated identifiers.
- A table-reading function **raises an error instead of returning a count** if its owner can't see past RLS.
- PUBLIC's default `EXECUTE` is revoked on the whole schema, and the role can't call the internal
  `_assert_owner_reads` helper.

The role has no `pg_read_all_stats`, which would expose every role's SQL text and any literals in it. A plain view
couldn't replace it, because `pg_stat_activity` checks the caller's rights. `pg_locks` and the catalog (`pg_proc`,
`pg_class`, `pg_attribute`, `pg_trigger`, `aclexplode`, `to_regclass`, `to_regprocedure`, ...) need no grant.

**Not granted:** any table or column privilege, any write, `CREATE`, `TEMPORARY`, role memberships, superuser,
role or database creation, replication, or RLS bypass. The default limits:
- connection limit 3 (1 to 10 allowed);
- `statement_timeout` 30 s (1 s to 300 s);
- `idle_in_transaction_session_timeout` 60 s (1 s to 600 s). An idle read transaction would hold back xmin and
  block vacuum.

These are session defaults (guards), not hard bounds. `default_transaction_read_only` isn't set, because the
provider has no argument for it; the role has no write privilege anywhere.

The password is a write-only argument (`password_wo`, an ephemeral variable, Terraform/OpenTofu 1.11+, provider
1.26+). It is sent to Postgres and never stored in plan or state. Rotate it by bumping `password_wo_version`.

## Prerequisites (verify before any apply; not yet evidenced for the hosted database)

PostgreSQL gives every role PUBLIC's privileges, and this root makes no cluster- or database-wide revocations. The
boundary above holds only if the hosted database already has:

1. **No `TEMPORARY` for PUBLIC** on the sessions database: `has_database_privilege('public', '<db>', 'TEMP')` is
   false.
2. **No `CREATE` for PUBLIC** on `public` or `sessions`.
3. **No `EXECUTE` for PUBLIC on application routines** in `sessions`, existing and future (default privileges),
   above all `SECURITY DEFINER` writers, which run with their owner's rights. This role has `USAGE` on
   `sessions`, so this role's no-`EXECUTE` guarantee **depends on the pipeline's sessions function boundary**
   (`hoopdb_sessions_function_boundary_supabase.sql`) being installed. The applying job should assert this zero
   count before granting:
   `SELECT p.oid::regprocedure FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'sessions' AND has_function_privilege('public', p.oid, 'EXECUTE')`,
   which must return no rows. That checks existing routines only.
   3a. **The function owner itself** (the applying principal) needs the same creator-wide default revoke:
   `ALTER DEFAULT PRIVILEGES FOR ROLE <applying principal> REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC`. The root
   grants the role schema `USAGE` only after revoking PUBLIC and granting `EXECUTE`. But a later replacement, or
   a failed apply with `USAGE` already in place, could expose a newly created ops function without this revoke.
   This root doesn't set it, because it would change the owner's defaults everywhere; verify it in
   `pg_default_acl` before apply. Future routines are covered only by each
   creator's default privileges, and only the creator-wide form
   (`ALTER DEFAULT PRIVILEGES FOR ROLE <creator> REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC`, **without** `IN SCHEMA`)
   removes PostgreSQL's built-in PUBLIC `EXECUTE`. Verify it for every role that creates routines in `sessions`:
   `pg_default_acl` must hold a global (`defaclnamespace = 0`) function entry for that role that leaves PUBLIC out.
4. **No grants to PUBLIC** on `sessions` tables, and no other grants this role would inherit.
5. **The applying principal** owns and runs the functions, so it needs:
   - visibility of all sessions (`pg_read_all_stats` or `pg_monitor`);
   - `SELECT` on the tables the functions read;
   - RLS bypass (`BYPASSRLS`, or ownership without `FORCE ROW LEVEL SECURITY`). Without it the functions refuse;
     they never return a misleading zero;
   - `CREATE` on the database for the ops schema, and `CREATEROLE`.
6. **TLS:** the applying job connects with `PGSSLMODE=verify-full` (and the CA), because the new password travels
   over that connection.

Also before apply:
- name the applying job and its secret sink;
- confirm the connection target and TLS (`PGHOST`/`PGPORT`/`PGDATABASE`/`PGUSER`/`PGPASSWORD`/`PGSSLMODE`; note
  `PGDATABASE` defaults to `postgres`);
- confirm the applying principal can `CREATEROLE`, grant `pg_read_all_stats` and grant on the `sessions` objects;
- bind the generated password to both its delivery and `password_wo_version`.

The root neither issues nor delivers the credential.

## Tests

- `tests/readonly.tftest.hcl` (mock provider) checks:
  - the role flags, limits and no memberships;
  - that grants are CONNECT plus ops `USAGE` only;
  - the exact function set, and that each is `SECURITY DEFINER` plpgsql with search_path pinned first;
  - that every table-reading function asserts RLS visibility, and that `session_activity` returns no SQL text and
    only this database;
  - the 500-id cap, PUBLIC revoked and the helper not executable;
  - input validation, including overlap with the separately read tables.
- `tests/effective_acl.sh` (docker `postgres:16`; it skips without docker) uses a fixture that mirrors the real
  migrations' columns and RLS, with seeded rows. It applies the root as a **non-superuser** with `BYPASSRLS`, like
  the hosted principal must have, then proves, as the login:
  - every function's exact results;
  - that direct table reads, writes, `TEMP`, `CREATE`, application routines (including one created after the
    creator-wide default revoke) and the helper are all denied with SQLSTATE 42501;
  - that other roles' SQL text is hidden, and `session_activity` shows this database's sessions only;
  - that an outsider with schema `USAGE` is still refused;
  - that every function pins search_path and none is PUBLIC-executable;
  - that a function **refuses** once its owner loses RLS bypass.

  Neither test attests the hosted database's actual ACLs, login, issuance or delivery.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.11 |
| postgresql | >= 1.26, < 2.0 |

### Providers

| Name | Version |
| ---- | ------- |
| postgresql | >= 1.26, < 2.0 |

### Resources

| Name | Type |
| ---- | ---- |
| [postgresql_function.assert_owner_reads](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/function) | resource |
| [postgresql_function.check](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/function) | resource |
| [postgresql_grant.connect](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.execute](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.ops_usage](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.public_revoke](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_role.readonly](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/role) | resource |
| [postgresql_schema.ops](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/schema) | resource |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| database | Name of the hosted sessions database (the one the pipeline's runtime roles connect to). Private tfvars. | `string` | n/a | yes |
| password\_wo | Login password, write-only: sent to Postgres and never stored in plan or state. Supplied by the applying CI job; rotate by changing password\_wo\_version. | `string` | n/a | yes |
| connection\_limit | Concurrent connections the role may hold. | `number` | `3` | no |
| idle\_in\_transaction\_timeout\_ms | idle\_in\_transaction\_session\_timeout for the role: an idle open transaction would hold back xmin and block vacuum. | `number` | `60000` | no |
| org\_id\_tables | sessions.* tables the admission gate scans (ingest\_*, upload\_*): the gap functions count unadmitted orgs that have a row in them (counts only, never ids). Names only, from the pipeline's schema; the pattern admits any ingest\_*/upload\_* name, so the reviewed list is the actual scope. | `list(string)` | ```[ "ingest_acquisition_enrollment", "ingest_acquisition_grants", "ingest_acquisition_operations", "ingest_acquisition_owners", "ingest_acquisition_revoked_grants", "ingest_acquisition_revoked_lineages", "ingest_batches", "ingest_buffer_outbox", "ingest_claim_attempts", "ingest_claim_sessions", "ingest_control_receipts", "ingest_custody_imports", "ingest_custody_records", "ingest_fence_owners", "ingest_fence_versions", "ingest_history_mask_pages", "ingest_history_native_locations", "ingest_history_plans", "ingest_history_pointer_refs", "ingest_history_privacy_outbox", "ingest_history_required_scopes", "ingest_history_scope_builds", "ingest_history_scope_current", "ingest_history_scope_keys", "ingest_history_scope_owners", "ingest_history_scope_versions", "ingest_history_states", "ingest_history_summaries", "ingest_lazy_native_slots", "ingest_lazy_user_seals", "ingest_publication_attempts", "ingest_publication_frontiers", "ingest_publication_generations", "ingest_publication_heads", "ingest_record_revisions", "ingest_seed_captures", "ingest_seed_fence_baselines", "ingest_session_ownership", "ingest_stage_intents", "ingest_tenant_slots", "upload_consent_holds", "upload_consent_origins", "upload_consent_policies", "upload_consent_sessions", "upload_deletions", "upload_erasure_rearm", "upload_resets" ]``` | no |
| password\_wo\_version | Bump to send a new password\_wo (rotation). | `number` | `1` | no |
| role\_name | Login role for read-only operational checks; its functions live in <role\_name>\_ops. | `string` | `"sessions_readonly"` | no |
| statement\_timeout\_ms | Default statement\_timeout for the role's sessions. A session can SET a different value, so it is a default guard, not a hard bound. | `number` | `30000` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| functions | The check functions the role may call, in the <role>\_ops schema. |
| role\_name | The read-only role's name (the credential is issued by the applying job, never output). |
<!-- END_TF_DOCS -->
