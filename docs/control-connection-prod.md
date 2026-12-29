# Fixed production connection identity check

This is a separate single-use diagnostic. It makes one driver connection and
runs one fixed identity SELECT. It cannot inspect the migration ledger, run
DDL, change a service, promote an API or authorize another attempt.

The sole caller is `.github/workflows/prod-control-connection.yml` on the
bound site repository's main branch. Pin the reusable workflow and tools-ref
to the same reviewed commit. The private descriptor lives under
`environments/<protected-environment>/diagnostics/control-connection/preflight`.
Only the reviewed namespace, Secret and ConfigMap bindings can render the
canonical Job. Private identifiers stay in the site. The public Job is an
example template and must never be applied directly.

## Scope and gates

Before dispatch, check the exact two commits, rendered Job and runner hashes,
the protected environment, project and cluster, no competing operation or
credential rotation, and the owner's separate authorization for this run.
Use the existing apply project's fixed diagnostic mode. The permissionless
caller check runs before the protected job, which shares the deployment lock.
The controller uses metadata-only requests and verifies the Secret and CA
references before and after the observation. It does not export their values.
An input rotation invalidates the observation.

The image digest is the same as the previous production observation. This
checks that image's reader only. The probe ignores URI options, enforces the
pinned direct host and port, uses the mounted CA and hostname validation
with TLS 1.2 or newer, and requires an authorized encrypted socket. The
identity query verifies database and username, primary PostgreSQL 17 and
both session read-only settings. It proves neither the migration CLI's
behavior nor privileges, schema state or a different candidate image.

## Outcomes

The Job has no backoff, a 45-second deadline and 300-second TTL. The
controller inspects the original UID even if waiting for Complete timed
out. It checks the terminal Job, admitted pod, exit status and bounded
result before recording a stage. The build stores a progress receipt before
metadata revalidation. A failed probe always fails the workflow.
Only a successful comparison of both metadata snapshots sets
`metadata_revalidated` to true. A false value leaves the probe category
inconclusive, including when an input rotated or a metadata read failed.

Actions retains only the filtered connection receipt. It contains a Job UID
when known, a controller stage, a probe category and explicit negative
authorization flags. A category identifies a step or recognized driver code,
not a root-cause diagnosis.

- Input failures include driver_load, credential_mount, ca_mount, ca_format,
  uri_format and target_mismatch.
- Connection failures include dns, network, timeout, tls, authentication,
  database and connect for unrecognized connection errors.
- Identity and close failures include identity_query, identity_mismatch,
  read_only, primary, server_version and disconnect.
- Only complete with a passing build and verified report is successful.
  Missing or invalid evidence is inconclusive. An unclassified result
  never substitutes for a successful probe.

On failure or interruption, preserve the receipt and inspect the original
build's outcome. No retry, alternate endpoint, weaker TLS, raw pod output,
manual deletion or further operation is authorized by this workflow.

## Offline verification

Run `python3 -B -m unittest discover -s scripts/selfhost/tests -p 'test_connection*.py'`.
The runner tests use fake modules and synthetic error values. The controller
tests use fake cloud and cluster boundaries. No live connection is required.
The canonical embedded probe must match `scripts/selfhost/connection-prod/probe.cjs`
byte for byte.
