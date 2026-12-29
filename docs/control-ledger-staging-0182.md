# Staging Control ledger checks for migration 0182

These checks compare Control 0.5.102 at `d232213763fcd558fecf32281b9eef3e9288f04d`
with `34a569fa9ef6442494b57c7de16c61c325a21335`. Compare both migration
directories with the actual releases before dispatch. Regenerate and review
the inventory and pins if any filename or checksum changes.

| Purpose | Required result |
| --- | --- |
| preflight | All 173 prior checksums match. Only `0182_mcp_chat_callback_timing.sql` is pending. |
| applied | All 174 checksums match, including 0182. None pending. |

Any extra file, missing baseline, checksum drift, wrong phase or incomplete
evidence fails. A successful check authorizes no migration, promotion or retry.

## Protected callers

Use separate no-input enterprise-onboarding workflows on main named
`staging-control-0182-preflight.yml` and `staging-control-0182-applied.yml`.
Pin both `selfhost-ci-ledger-staging-0182.yml` and tools-ref to the same
landed Infra SHA. Generate each diagnostic.json from that commit with
`python3 -B scripts/selfhost/ci_ledger_staging_0182.py descriptor PURPOSE`
and commit it under
`environments/agentrelay-staging/diagnostics/control-ledger-staging-0182/PURPOSE/`.
The permissionless gate checks the paired path and caller. Each operation
needs its own approval, first attempt, protected staging environment and
the shared deployment lock. Coordinate with other staging operators.
Confirm the migration backend has exited and released locks before the applied check.

The [fixed staging transport](control-ledger-preflight.md) runs only the
pinned reader with verified direct TLS, a bounded read-only transaction and
rollback. The 0.5.94 image supplies the PostgreSQL driver. Independently verify
the candidate migration connection, backup, timeouts, runtime image, health
and rollback readiness. Confirm no Secret or CA rotation across the checks.
The successful receipt includes the observed metadata versions. Rotation
invalidates the evidence. If the check fails, preserve the available stage and
Job UID and investigate. An absent receipt cannot exclude a created Job.
The Job expires 300 seconds after completion.

## Offline verification

Run `RUN_DISPOSABLE_LEDGER_PG=1 python3 -B scripts/selfhost/tests/test_ledger_staging_0182.py -v`
with PG17 binaries, Node and PyYAML. The tests use a private local socket
and simulated AWS and Kubernetes responses.
