# examples/hosted-sessions-db-readonly

A read-only login role on the hosted sessions database for operational checks: the migration ledger, admission
and cohort aggregates, and lock and activity views. It replaces use of the owner's Supabase management token
(#owner-decisions 252646880748613632). **Code only.** Applying it needs the owner's separate go, and the credential
is issued by the applying job, never by hand or over Relay.

## Privileges

- **Column-level `SELECT` only**, never whole tables. Aggregates and existence checks need no row content:
  - `sessions.__96bulls_migrations (name, sha256)`
  - `sessions.session_index (org_id, created_at, indexed_at)`
  - `sessions.ingest_buffer_admission (org_id, count)`
  - `sessions.ingest_seed_source_epochs (org_id)`
  - `org_id` on each admission-gate `sessions.ingest_*` / `upload_*` table listed in `org_id_tables`
- **`pg_read_all_stats`**, so `pg_stat_activity` shows other roles' sessions (drain and long-transaction checks).
- **Catalog views** (`pg_locks`, `pg_settings`, `pg_roles`, `pg_proc`, `pg_class`, `pg_stat_user_tables`, ...) and
  `to_regclass` / `to_regprocedure` need no grant.
- **Not granted:** function `EXECUTE`, any write, `CREATE`, `TEMPORARY`, superuser, role or database creation,
  replication, or row-level-security bypass. There is a 3-connection limit and a 30 s `statement_timeout`.

The password is a write-only argument (`password_wo`, Terraform/OpenTofu 1.11+): it is sent to Postgres and never
stored in plan or state. Rotate it by bumping `password_wo_version`.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.11 |
| postgresql | >= 1.25, < 2.0 |

### Providers

| Name | Version |
| ---- | ------- |
| postgresql | >= 1.25, < 2.0 |

### Resources

| Name | Type |
| ---- | ---- |
| [postgresql_grant.columns](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.connect](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_grant.schema_usage](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/grant) | resource |
| [postgresql_role.readonly](https://registry.terraform.io/providers/cyrilgdn/postgresql/latest/docs/resources/role) | resource |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| database | Name of the hosted sessions database (the one the pipeline's runtime roles connect to). Private tfvars. | `string` | n/a | yes |
| password\_wo | Login password, write-only: sent to Postgres and never stored in plan or state. Supplied by the applying CI job; rotate by changing password\_wo\_version. | `string` | n/a | yes |
| connection\_limit | Concurrent connections the role may hold. | `number` | `3` | no |
| org\_id\_tables | sessions.* tables the admission gate scans (ingest\_*, upload\_*), on which the role may read only org\_id (existence checks). Names only, from the pipeline's schema. | `list(string)` | `[]` | no |
| password\_wo\_version | Bump to send a new password\_wo (rotation). | `number` | `1` | no |
| role\_name | Login role created for read-only operational checks (migration ledger, admission and cohort aggregates, lock and activity views). | `string` | `"sessions_readonly"` | no |
| statement\_timeout\_ms | statement\_timeout for the role, so a check can never hold locks or load for long. | `number` | `30000` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| column\_grants | Table => columns the role may SELECT in the sessions schema. |
| role\_name | The read-only role's name (the credential is issued by the applying job, never output). |
<!-- END_TF_DOCS -->
