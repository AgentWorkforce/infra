# Fixed staging ledger observation

This separate manual-on-main diagnostic uses the existing protected staging
CodeBuild transport and apply/rollback lock. It performs one fixed read-only
ledger query. It does not run a migration, Helm, snapshot, DDL, user-table query,
advisory lock, credential change, backend termination or automatic retry.
The connection diagnostic remains a separate immutable workflow/caller pin.

The canonical reconciliation Job and runner are unchanged from their reviewed
artifacts: Job c1934cbd, runner f1b9a2e3 and SQL ab4f626a. The preflight Job
changes only its name to avoid colliding with a later reconciliation Job.
Both use the previously published immutable Control 0.5.94 image as a pg
driver only. The fixed runner pins direct routing, verified TLS and startup
read-only/time bounds; it deliberately reconstructs a constrained connection.
It is not proof of the normal full-URI Control 0.5.95 migration connection.
That requires the separate effective-connection diagnostic and stable inputs.

The committed descriptor and canonical Job come from pinned reviewed source.
The caller cannot supply SQL, commands or a Job. The five-file bundle contains
only the fixed entrypoint, ledger policy, shared controller, descriptor and
Job. Both MODE and the entrypoint argument must explicitly name ledger-preflight.
The existing apply project's default mode refuses before any probe action.

Two purposes use the same fixed query with distinct acceptance:

- Preflight accepts only all 167 exact baseline checksums and exactly the
  three expected migrations pending. Already applied, mixed, drifted, missing,
  extra or ambiguous results fail.
- Reconciliation classifies only all 167 baseline matches plus either all
  three pending or all three exact newly applied. Neither result authorizes
  retry or API promotion. Before dispatch the operator must separately prove
  the prior migration backend is gone and its locks released, then preserve
  the required snapshot/schema evidence. This ledger query cannot establish
  those preconditions or schema correctness.

Each run needs the executing operator's own exact single-use approval for the
real caller/workflow/environment/landed caller SHA and the selected purpose.
A spent preflight receipt cannot authorize reconciliation. A successful
connection diagnostic, source review or green CI is not execution authority.

The shared controller checks the effective AWS account/direct PG17 endpoint,
server-side PartialObjectMetadata for the two named inputs, one create with
zero retries, admitted Job/Pod restrictions, bounded classified output and
stable input metadata. It retains sanitized result/progress receipts and
verifies the downloaded JSON against the descriptor and purpose. Uncertain
creation or absent receipts never establishes no creation or safe retry.
No raw errors, credential values, annotations or ledger rows are retained.

Metadata stability remains conditional on no rotation. The operator must
establish that boundary and recheck before any later migration. Kubernetes
TTL removes only the owned completed diagnostic Job after 300 seconds; there
is no manual deletion path.

Offline tests cover both classifications, strict pending-only preflight,
wrong modes, exact unchanged runner/SQL, canonical deterministic bundles,
caller purpose/path mismatch, full mocked controller/receipt checks and
ambiguous creation without retry. The existing connection-controller tests
also run after the shared extraction. The unchanged fixed SQL previously
passed private PostgreSQL17 fixture checks; no live staging execution is
established by this source change.
