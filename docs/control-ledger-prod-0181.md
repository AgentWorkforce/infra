# Production Control ledger check before 0.5.102

A read-only check to run before production Control goes from 0.5.92 to
0.5.102. It passes only when the ledger holds the 167 reviewed files of 0.5.92
unchanged and exactly these six are pending: 0172, 0177, 0178, 0179, 0180 and
0181. It never migrates, and a pass does not authorize the upgrade.

The older [0179 check](control-ledger-prod-0179.md) knows only four of the
six files, and reports every failure as `diagnostic_failed`.

## Files

| File | Holds |
| --- | --- |
| `scripts/selfhost/ledger-prod-0181/probe.cjs` | the program the Job runs |
| `scripts/selfhost/ledger-prod-0181/ledger.sql` | the 173 file names and SHA-256 hashes, and the one SELECT |
| `scripts/selfhost/ledger-prod-0181/preflight.job.json` | the Job template, with example names |
| `scripts/selfhost/ci_ledger_prod_0181.py` | the pinned target, the hashes and the controller |
| `.github/workflows/selfhost-ci-ledger-prod-0181.yml` | the reusable workflow |

The only caller is `.github/workflows/prod-control-ledger-0181.yml` on the
bound site repository's main branch. It has the same guards as the
[connection check](control-connection-prod.md): manual, main only, first
attempt only, a pinned caller, the protected environment and the deployment
lock. Each run needs the owner's own authorization.

## Set the target

`TARGET` in the controller names the database that the migration Secret must
point to: the session pooler, port 5432. The first run (2026-12-29) still
expected the direct host and ended in `target_mismatch`, without connecting.
Its receipt showed the right project and database at a pooler host, and
`TARGET` now holds that host's hash.

| Field | Value |
| --- | --- |
| `connection` | `direct` (`db.<project>.supabase.co:5432`), `session_pooler` (`*.pooler.supabase.com:5432`) or `transaction_pooler` (same host, port 6543) |
| `database_host_sha256` | SHA-256 of the lowercase host name in the Secret |
| `project_host_sha256` | SHA-256 of `db.<project>.supabase.co`, for every connection type |
| `database` | the database name |

Many customers share one pooler host, so its name alone does not identify the
database. For a pooler the check also takes the project from the user name
(`role.project`) and compares it with `project_host_sha256`.

After a change to `TARGET`, the SQL or the program:

1. Run `python3 scripts/selfhost/ci_ledger_prod_0181.py pins` and copy
   `RUNNER_SHA` and `JOB_SHA` into the controller. The tests and the workflow
   refuse old hashes.
2. After the merge, run `python3 scripts/selfhost/ci_ledger_prod_0181.py
   descriptor --namespace <n> --secret <s> --ca <c>` for the site's
   `diagnostic.json`, and pin the site workflow to the merged commit.

## Results

Actions keeps only `ledger-receipt.json`. A pass has `ok`, `probe_stage:
complete` and `metadata_revalidated: true`. If `metadata_revalidated` is
false, the result is inconclusive: the controller did not finish comparing the
Secret and CA after the check. They changed or could not be read, or the run
failed earlier. `controller_stage` names the step.

| `probe_stage` | Meaning |
| --- | --- |
| `target_mismatch` | The Secret points elsewhere. Nothing was looked up or connected. `target` gives the connection type found, whether the type, host, project and database each match, and the SHA-256 of the host found. |
| `dns`, `network`, `timeout`, `tls`, `authentication`, `database`, `connect` | The connection failed at that step |
| `identity_mismatch`, `read_only`, `session_settings`, `primary`, `server_version` | Connected, but the session is not the expected one |
| `ledger_missing`, `ledger_permission`, `ledger_timeout`, `ledger_query`, `ledger_shape` | The ledger could not be read |
| `ledger_mismatch` | The ledger was read and is not as expected. `ledger` gives the count of each state and which of the six files are pending or already applied. |
| `unclassified` | No valid result. Inspect the build before anything else. |

`target` holds everything that `TARGET` needs, except a new database name or
project, for which it only says that they differ. The host name, user,
password and unexpected file names are never reported.

## Read-only and TLS

TLS is as in the connection check: the mounted CA, host name verification, TLS
1.2 or newer and an authorized socket. The URI's own options are ignored.

All SQL runs in one `REPEATABLE READ READ ONLY` transaction with local
timeouts. The check reads the settings back in that transaction before it
reads the ledger. On a direct connection it also sets and verifies
`default_transaction_read_only`, as before. It does not do that on a pooler,
which drops startup options and may give the same backend to another client
later: a setting for the whole session could make that client read-only.

## Does the pooler mode matter?

For this check, no. A pooler keeps one transaction on one backend in both modes.

For the upgrade, it can. Control's migrator applies all files in one
transaction and takes its lock with `pg_advisory_xact_lock`, which belongs to
that transaction.

| Migration Job | Direct | Session pooler (5432) | Transaction pooler (6543) |
| --- | --- | --- | --- |
| Without `--bounded-timeouts` | works | works | works: one transaction, transaction lock |
| With `--bounded-timeouts` | works | works, see below | **do not use** |

`--bounded-timeouts` sets its three limits for the session, before `BEGIN`. In
transaction mode `BEGIN` may run on another backend, without the limits. The
limits can also stay on the first backend and stop another client's queries
after 10 seconds. In session mode the client keeps one backend, so the limits
hold. Supavisor clears them for the next client only when its
`server_reset_query` is set. A client with the same user can otherwise
receive them.

`pg_dump`, which the deployment runs before the upgrade, also needs a direct or
session connection (see [the CI deploy guide](selfhost-ci-deploy.md)). If the
Secret holds a port 6543 URL, change it before the upgrade.

This comes from Control's source at 0.5.102 and Supavisor's public source on
2026-12-29. It was not tested against a live pooler, and the hosted pooler's
version and settings are not known here.

## Tests

`python3 -m unittest discover -s scripts/selfhost/tests -p 'test_ledger_prod_0181.py'`
runs everything on fakes. With `RUN_DISPOSABLE_LEDGER_PG=1` and PostgreSQL 17
binaries it also runs the SQL on a throwaway cluster, as CI does.

## Verify all six checksums after the upgrade

The post-migration check has a separate manual caller and a separate result.
Keep the original preflight caller and descriptor intact. The two checks use
the same pinned session pooler, project, reader image, SQL inventory and
transaction protections. The original preflight still requires six pending
files. Its rendered runner and Job hashes are unchanged.

For the protected site, use the following pair only after review.

- `.github/workflows/prod-control-ledger-0181-applied.yml` calls
  `.github/workflows/selfhost-ci-ledger-prod-0181-applied.yml` at the
  reviewed Infra commit. Pin `tools-ref` to that same commit.
- Generate the site's `diagnostic.json` in
  `environments/<protected-environment>/diagnostics/control-ledger-0181/applied`
  with `python3 scripts/selfhost/ci_ledger_prod_0181_applied.py descriptor`
  and the same three private resource flags as above. Keep those values
  private. The applied entry point also supports `pins` for offline review.

Obtain the owner's authorization for one manual dispatch of the reviewed
main commit. Confirm the upgrade receipt, stable inputs and no competing
operation. The workflow uses the existing protected deployment lock,
accepts only attempt one and creates at most one Job with no backoff.
The check cannot consume an approval token itself. A separate dispatch
requires new authorization. On failure or interruption, inspect the
original receipt and build. Do not rerun the Job or replay the upgrade.

Require a successful build and a matching `ledger-receipt.json` with kind
`control-fixed-prod-ledger-0181-applied-v1`, a Job UID, `ok=true`,
`metadata_revalidated=true` and `probe_stage=complete`. Both the probe and
controller require 167 baseline matches, exactly the six reviewed names
under `already_applied` and zero pending, missing, extra or drifted rows.
The checksums correspond to Control source
`d232213763fcd558fecf32281b9eef3e9288f04d`. A later inventory needs its
own review. The receipt covers the migration ledger at one database
snapshot. It cannot establish deployed image identity, effective runtime
grants, schema contents or application readiness.
