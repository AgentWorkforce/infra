# examples/hosted-sessions-db-readonly

A read-only login role on the hosted sessions database for operational checks: the migration ledger, admission
and cohort aggregates, and lock and activity views. It replaces use of the owner's Supabase management token
(#owner-decisions 252646880748613632). **Code only.** Applying it needs the owner's separate go, and the credential
is issued by the applying job, never by hand or over Relay.

## Privileges

- **Column-level `SELECT` only**, never whole tables. That still allows reading the granted columns' individual
  values, not only aggregates, but those columns are org ids, timestamps, counts and migration names and hashes,
  never content:
  - `sessions.__96bulls_migrations (name, sha256)`
  - `sessions.session_index (org_id, created_at, indexed_at)`
  - `sessions.ingest_buffer_admission (org_id, count)`
  - `sessions.ingest_seed_source_epochs (org_id)`
  - `org_id` on each admission-gate `sessions.ingest_*` / `upload_*` table listed in `org_id_tables`. The pattern
    admits any such name, so the reviewed tfvars list is the actual scope. These fixed tables can't be listed
    there, and the fixed grants always win.
- **Session activity without SQL text:** the role has no `pg_read_all_stats`, which would expose every role's
  current SQL text and any literals in it. Instead, `<role>_ops.session_activity()` is a no-argument
  `SECURITY DEFINER` function owned by the applying principal. It returns `pg_stat_activity`'s operational
  columns for every session: pid, user, application, backend type, state, start, transaction, query and
  state-change times, wait event, and `backend_xid` / `backend_xmin`. It never returns `query` or the client
  address. Only this role may `EXECUTE` it; PUBLIC's default `EXECUTE` is revoked. It covers the drain and
  long-transaction checks. (A plain view would not: `pg_stat_activity` checks the caller's rights, not the view
  owner's.)
- **Catalog views** (`pg_locks`, `pg_settings`, `pg_roles`, `pg_proc`, `pg_class`, `pg_stat_user_tables`, ...) and
  `to_regclass` / `to_regprocedure` need no grant.
- **Not granted here:** `EXECUTE` on any other function, any write, `CREATE`, `TEMPORARY`, role memberships,
  superuser, role or database creation, replication, or row-level-security bypass.
- **Limits:**
  - connection limit 3 by default (1 to 10 allowed);
  - `statement_timeout` 30 s (1 s to 300 s);
  - `idle_in_transaction_session_timeout` 60 s (1 s to 600 s). An idle open read transaction would hold back xmin
    and block vacuum on the hot ingest tables.

  The timeouts are session defaults the role could `SET` differently: guards, not hard bounds.
  `default_transaction_read_only` isn't set, because the provider has no argument for it. Writes are already
  impossible because no write privilege exists.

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
   which must return no rows.
4. **No grants to PUBLIC** on `sessions` tables, and no other grants this role would inherit.
5. **The applying principal can see all sessions** (`pg_read_all_stats` or `pg_monitor`), because it owns
   `session_activity()` and the function runs with its rights.

Also before apply:
- name the applying job and its secret sink;
- confirm the connection target and TLS (`PGHOST`/`PGPORT`/`PGDATABASE`/`PGUSER`/`PGPASSWORD`/`PGSSLMODE`; note
  `PGDATABASE` defaults to `postgres`);
- confirm the applying principal can `CREATEROLE`, grant `pg_read_all_stats` and grant on the `sessions` objects;
- bind the generated password to both its delivery and `password_wo_version`.

The root neither issues nor delivers the credential.

## Tests

- `tests/readonly.tftest.hcl` (mock provider): the declared grants, flags, defaults (including the 47
  admission-gate tables) and invalid inputs. The activity function is `SECURITY DEFINER`, never returns query text
  or client address, and has PUBLIC `EXECUTE` revoked.
- `tests/effective_acl.sh` (docker `postgres:16`; it skips without docker): applies this root to a throwaway
  database set up with the prerequisites, then proves as the role that:
  - the stated reads work;
  - other columns, whole rows, writes, `TEMP`, `CREATE` in `public`/`sessions`, and an application
    `SECURITY DEFINER` routine are all denied;
  - the role has no memberships and can't see other roles' SQL text;
  - `session_activity()` shows other roles' state, transaction start and xmin, and is denied to other roles;
  - both timeouts are in effect.

  A negative control shows the role gaining `TEMP` and the routine once PUBLIC's defaults are back, which is why
  the prerequisites matter. Neither test attests the hosted database's actual ACLs, login, issuance or delivery.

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
| [postgresql_function.activity](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/function) | resource |
| [postgresql_grant.activity_execute](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.activity_public_revoke](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.columns](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.connect](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.ops_usage](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.schema_usage](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_role.readonly](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/role) | resource |
| [postgresql_schema.ops](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/schema) | resource |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| database | Name of the hosted sessions database (the one the pipeline's runtime roles connect to). Private tfvars. | `string` | n/a | yes |
| password\_wo | Login password, write-only: sent to Postgres and never stored in plan or state. Supplied by the applying CI job; rotate by changing password\_wo\_version. | `string` | n/a | yes |
| connection\_limit | Concurrent connections the role may hold. | `number` | `3` | no |
| idle\_in\_transaction\_timeout\_ms | idle\_in\_transaction\_session\_timeout for the role: an idle open transaction would hold back xmin and block vacuum. | `number` | `60000` | no |
| org\_id\_tables | sessions.* tables the admission gate scans (ingest\_*, upload\_*), on which the role may read only org\_id (existence checks). Names only, from the pipeline's schema. The pattern admits any ingest\_*/upload\_* name, so the reviewed tfvars list is the actual scope. | `list(string)` | ```[ "ingest_acquisition_enrollment", "ingest_acquisition_grants", "ingest_acquisition_operations", "ingest_acquisition_owners", "ingest_acquisition_revoked_grants", "ingest_acquisition_revoked_lineages", "ingest_batches", "ingest_buffer_outbox", "ingest_claim_attempts", "ingest_claim_sessions", "ingest_control_receipts", "ingest_custody_imports", "ingest_custody_records", "ingest_fence_owners", "ingest_fence_versions", "ingest_history_mask_pages", "ingest_history_native_locations", "ingest_history_plans", "ingest_history_pointer_refs", "ingest_history_privacy_outbox", "ingest_history_required_scopes", "ingest_history_scope_builds", "ingest_history_scope_current", "ingest_history_scope_keys", "ingest_history_scope_owners", "ingest_history_scope_versions", "ingest_history_states", "ingest_history_summaries", "ingest_lazy_native_slots", "ingest_lazy_user_seals", "ingest_publication_attempts", "ingest_publication_frontiers", "ingest_publication_generations", "ingest_publication_heads", "ingest_record_revisions", "ingest_seed_captures", "ingest_seed_fence_baselines", "ingest_session_ownership", "ingest_stage_intents", "ingest_tenant_slots", "upload_consent_holds", "upload_consent_origins", "upload_consent_policies", "upload_consent_sessions", "upload_deletions", "upload_erasure_rearm", "upload_resets" ]``` | no |
| password\_wo\_version | Bump to send a new password\_wo (rotation). | `number` | `1` | no |
| role\_name | Login role created for read-only operational checks (migration ledger, admission and cohort aggregates, lock and activity views). | `string` | `"sessions_readonly"` | no |
| statement\_timeout\_ms | Default statement\_timeout for the role's sessions. A session can SET a different value, so it is a default guard, not a hard bound. | `number` | `30000` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| column\_grants | Table => columns the role may SELECT in the sessions schema. |
| role\_name | The read-only role's name (the credential is issued by the applying job, never output). |
<!-- END_TF_DOCS -->
