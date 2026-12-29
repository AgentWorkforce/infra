# Fixed production ledger observation

Only the two fixed manual callers on main can use the reusable workflow. Their paths are prod-control-ledger-0179-preflight.yml and prod-control-ledger-0179-reconciliation.yml under .github/workflows. Each must pin selfhost-ci-ledger-prod-0179.yml and tools-ref to the same reviewed commit. Keep the descriptor in the matching preflight or reconciliation directory under environments/<protected-environment>/diagnostics/control-ledger-0179. No caller can supply SQL, a Job or a command.

The permissionless caller check binds the ordered deployment inputs with SHA-256 before the protected job can start. Private resource names stay in the approved site descriptor. Both public Job templates use example names. The renderer verifies an exact digest of the private namespace, Secret and CA ConfigMap names before substitution. It then checks the complete rendered Job bytes against a separate fixed digest. Do not apply a template directly.

The protected production environment serializes with apply and rollback. The build uses an explicit diagnostic mode, checks the account, role, project settings and current EKS context, compares input metadata before and after, and allows one create. The staging workflow and its RDS identity and metadata checks are unchanged.

The private baseline is 256643b2e505a43e1d746ed01d30f221f56842da. Candidate 62c46941322012c19ebfc611b0644a43b5e4665d has exactly 171 migrations. All 167 baseline files match. The four additions are 0172_human_inbox_dedupe_replays, 0177_relay_task_loop_closure, 0178_human_inbox_dedupe_replays_created and 0179_approval_preference_shadow. A later source requires independent revalidation of the exact ledger and candidate pin.

The two canonical Jobs share the fixed read-only query and reader from db65df5c. Only the target pin, identity labels, checksum manifest and counts change. The database must be relaycontrol on the exact direct Supabase host bound by the SHA-256 of the lower-case hostname, verified TLS with the mounted CA, port 5432, writable primary PostgreSQL 17 with a read-only session. URI options cannot override the constrained reader. This checks neither ordinary migration-CLI behavior nor effective runtime privileges. Preflight accepts all four pending only. Reconciliation accepts all pending or all applied. Mixed, missing, extra, drifted or ambiguous results fail. Neither result authorizes any action.

## Offline tests

From scripts/selfhost with PostgreSQL 17 binaries on PATH, use a disposable local cluster.

    RUN_DISPOSABLE_LEDGER_PG=1 python3 -B -m unittest discover -s tests -p 'test_ledger*0179.py'

The local tests create private Unix-socket clusters. No cloud configuration is needed.

## Required operational evidence

The reusable workflow grants no authorization. Verify the exact main caller SHA, successful checks, project identity, direct connection support, CA and network reachability. Confirm that no credential or CA rotation is underway and preserve independent operator access outside Control. Obtain separate single-use owner authorization for each purpose and exact run. Never dispatch through an alternative transport, retry a failed Job or reuse a prior approval.

Keep the sanitized report, Job identity and progress receipt. Verify the reported purpose and result independently. For an ambiguous result or failed build, stop and investigate before any further action. Confirm the migration backend is gone and all its locks have been released before requesting reconciliation. Backup, privileges, migration and rollback require separate evidence and authorization.
