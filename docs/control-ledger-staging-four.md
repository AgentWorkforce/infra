# Staging ledger check from 167 to 171

Use this check only for a reviewed direct upgrade from Control 256643b2.
All 167 prior filenames and checksums must match and only 0172, 0177, 0178
and 0179 may be pending. The approved operator must confirm the actual
predecessor and select one sequence before any dispatch. A system already
on 170 files needs the [170-file check](control-ledger-0179.md).

The current SQL inventory comes from 0211c1b3993ba34abdbe71ee5962316c67527c5a.
Repin and revalidate when the landed release source is known. The existing
0.5.94 read-only driver checks ledger membership. Independently verify the
migration connection, backup, capacity, live release and Job, migration
timeouts, rollback access and the final candidate's startup behavior.

The proposed no-input callers for enterprise-onboarding main are
`staging-control-four-preflight.yml` and `staging-control-four-reconciliation.yml`.
Pin reusable workflow and tools to the same landed Infra commit. Commit
only the corresponding diagnostic.json in each staging directory under
diagnostics/control-ledger-staging-four. Each invocation requires its own
operator approval, protected staging environment and first attempt.
Use the [fixed observation contract](control-ledger-preflight.md).

Preflight requires all four pending. Reconciliation accepts only that same
state or all 171 applied. Confirm backend exit and lock release independently.
When state is partial, unknown, or changed, preserve the evidence and stop.
No result authorizes retry, promotion, migration or activation.
