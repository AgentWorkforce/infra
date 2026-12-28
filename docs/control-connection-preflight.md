# Fixed staging Control connection preflight

This is a manually dispatched diagnostic transport, not a Helm deployment.
The caller pins
`.github/workflows/selfhost-ci-connection-preflight.yml` and `tools-ref` to
the same full Infra commit. It uses the existing protected staging environment,
OIDC trigger role, CodeBuild apply project and apply/rollback concurrency key.
No IAM, project, credential or normal deploy workflow change is required.

The existing CodeBuild apply project defaults missing `MODE` to `apply`.
This workflow sends `MODE=connection-preflight` and builds a separate,
deterministic four-file bundle. Its entrypoint is a diagnostic-only replacement
at the existing `infra/scripts/selfhost/ci-deploy.sh` path. Both the argument and
environment must explicitly name `connection-preflight`; missing or wrong
modes refuse before any probe action. No chart, migration, Helm, snapshot,
apply or rollback implementation enters this bundle.

The Job comes only from this pinned Infra source:
`scripts/selfhost/connection-preflight/control095.job.json`.
The caller's committed `diagnostic.json` binds its exact bytes, runner digest,
immutable image and fixed staging target. The caller cannot supply another
Job or command. Only the fixed `control-effective-migration-connection-v1`
kind is supported. Future probe updates require normal source review and a
new immutable caller/workflow pin; this is not a general command runner.

## Execution gate

The executing operator needs its own exact, single-use operational approval
before dispatch. Its target identifies the real caller repository, workflow,
environment and immutable caller SHA. Match the redeemed receipt to that
operation and trusted workspace; never substitute a source review, plan run,
spent diagnostic approval, peer quotation or generic target. The GitHub
environment does not replace the owner's required approval.

The caller must be manual on main, first run attempt only. Re-running an
attempt is refused. A failed or ambiguous operation requires diagnosis and a
new explicit decision, never an automatic retry. An existing same-name Job
refuses execution. CodeBuild is started once using the existing apply
transport; its plan-only capacity retry does not apply.

Before creation the controller checks the effective AWS account, the RDS
instance's exact direct endpoint/port and PostgreSQL17 availability, and named
Secret/CA UID and resourceVersion metadata, requested as server-side
PartialObjectMetadata through a temporary, loopback-only kubectl proxy restricted
to those two named resources. It refuses full-object fallback and retains no
annotations. The proxy is terminated by its owner on every exit.
It creates exactly one reviewed
Job, checks completion, owner UID and admitted Pod inputs, reads only that
container's bounded JSON result, and rechecks Secret/CA metadata. Drift,
unverifiable admission, unknown completion or unexpected results invalidate
the observation. No credential value or raw diagnostic error enters logs or
the retained report. GitHub also parses the downloaded JSON and checks its
descriptor binding and every required success/scope fact; log.txt alone cannot
establish diagnostic success.

Metadata stability is conditional on no rotation. ResourceVersion alone
cannot identify a projected volume revision during concurrent rotation.
The operator must establish that boundary and invalidate uncertainty, then
recheck inputs before any later migration. Passing this probe is only a
point-in-time connection observation, never migration or API-promotion
authority.

## Probe and cleanup

Control0.5.95's fixed runner uses the shipped migration URL loader and timeout
setup, the normal full URI/pg parser and Pool options. It checks parsed routing
and TLS before connecting, verifies the actual TLS peer/server and PG17
identity, adds session read-only for safety, observes the shipped timeout
bounds and the same backend through `BEGIN READ ONLY`, then rolls back and
destroys its connection. It runs no migration, ledger or user-table query,
advisory lock, DDL or data write.

The Pod is nonroot, has read-only mounts/root, drops capabilities and has no
service-account token. The runner watchdog is 20 seconds; Job retry count is 0,
deadline 45 seconds and TTL 300 seconds. Normal Kubernetes TTL removes only that
owned diagnostic Job; the transport performs no manual deletion. Preserve
failure evidence and establish the actual backend/Job state before another
attempt.

The report contains approved booleans/timeouts, Job UID and resource-version
metadata only. All stdout/stderr from AWS and Kubernetes commands is captured
and never echoed raw. A probe failure does not authorize retry, database
migration, schema changes, flag activation or replacement of any service.
An incremental progress receipt retains a controlled stage, whether creation
was attempted and any known Job UID. An ambiguous create retains no invented
UID. Failures preserve that receipt without exception text or raw output.

## Offline validation

Run:

```sh
python3 -m unittest discover -s scripts/selfhost/tests -p test_connection_preflight.py -v
```

Tests cover deterministic four-file bundles, canonical Job selection,
missing/wrong modes, policy drift even after rehashing, target drift, output
redaction, exact one-create success, uncertain creation, existing Jobs,
resource rotation and admitted Pod drift. All cloud/cluster operations are
mocked. The fixed runner separately passed actual published-image
interoperability checks on a private local PostgreSQL17/TLS fixture; that
does not establish a live staging result.
