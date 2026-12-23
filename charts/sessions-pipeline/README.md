# Sessions pipeline

## Search preflight (OpenSearch)

An OpenSearch problem used to surface as a search-indexer CrashLoopBackOff. Each
cause the chart can see before rollout now fails the install with one line that
names the cause and the fix (`searchPreflight` in `values.yaml`, on by default):

- **URL.** A bare host (the VPC endpoint copied without `https://`, optionally
  with a port or a trailing slash) is corrected to `https://<host>` in
  `searchIndexer.search.opensearch.url`, `sessionReadApi.search.opensearch.url`
  and the umbrella's `site.opensearchUrl`. `http://`, a path, credentials or a
  query still fail the render with the existing message.
- **Hook.** A `pre-install,pre-upgrade` Job per OpenSearch workload,
  `<release>-search-preflight-indexer` and `<release>-search-preflight-reader`,
  runs **as that workload's ServiceAccount** with its own image (Bun) and
  scheduling, so EKS Pod Identity injects the credentials the workload would get.
  It checks, in order:

| Check | PASS | FAIL prints |
| --- | --- | --- |
| `credentials` | Pod Identity credentials from the agent | no association: `aws eks create-pod-identity-association --cluster-name <c> --region <r> --namespace <ns> --service-account <sa> --role-arn <ROLE>`; IRSA only (the services sign only with Pod Identity); the agent refused (role trust policy must allow `pods.eks.amazonaws.com` `sts:AssumeRole` + `sts:TagSession`); agent not running |
| `identity` | `sts:GetCallerIdentity`, the role ARN | invalid credentials. STS unreachable is a WARN (the workloads never call STS) |
| `network`, `tls` | TCP and verified TLS to the endpoint's port (443 unless the URL names one) | timeout: the domain's security group (or a NetworkPolicy) drops that port from the pods; DNS (a VPC endpoint resolves only in its VPC); refused; certificate does not name the host |
| `health`, `mget`, `bulk` (indexer) | signed cluster health, `_mget` and a `_bulk` probe on `<prefix>-transcript-events` | FGAC 403: the `relayhistory_indexer` role body and `rolesmapping` (role ARN with and without its IAM path) to `PUT`, naming the missing permission (`indices:data/read/mget`, #572); domain access policy 403; SigV4 scope/region |
| `search` (reader) | signed read-only search on `<prefix>-*` | FGAC 403 with the `relayhistory_reader` body and mapping; the same policy/region cases. Before any index exists the search covers no shard, so it is a `WARN index` (not proven) |

The probe creates nothing in OpenSearch: `_mget` and `_search` are reads, and
the `_bulk` probe, sent only right after `_mget` answered for the existing index,
is an update without upsert of an id that does not exist. (Only an index deleted
in the instant between those two requests could be auto-created by that update,
if the domain allows `action.auto_create_index`.) On a
fresh install the bootstrap Job has not created the index yet, and OpenSearch
lets `_mget`/`_bulk` on a missing index through unchecked, so the preflight
prints `WARN indexer index: ... not proven yet` and passes; the same checks run
as `helm test` Pods (`searchPreflight.helmTest`) once the index exists, and on
every `helm upgrade`. The role bodies and messages match
`scripts/support/diagnose-install.py --only search` / `--only pod-identity` and
`terraform/modules/aws/search/README.md`
(ci/sessions-pipeline-search-preflight keeps them equal).

When the chart creates the ServiceAccount (`serviceAccount.create`,
`serviceAccountCreate`) and none of that name exists yet (a fresh install, or the
`helm upgrade --install` that retries a failed first install, which never
created it), a hook creates one of the same name for the Job (`lookup` decides;
a live ServiceAccount is never shadowed or deleted). Helm deletes it when the
hook phase ends, before it creates the release's own (Pod Identity associations
name the ServiceAccount, not its UID). So after a failed install, fix the cause
and run the same command again as `helm upgrade` (or `helm upgrade --install`):
the failed release is kept, and no uninstall is needed.

Installs and upgrades run the hooks themselves; there is no separate command.
Read their result (both workloads; the Job names are
`<release>-search-preflight-indexer` and `-reader`, with `<release>-search-preflight`
cut to 45 characters for long release names, so select them by label):

```sh
kubectl -n <namespace> logs -l app.kubernetes.io/name=search-preflight --prefix --tail=-1   # after a failed install/upgrade
helm test <release> -n <namespace> --logs                                                # again, after the index exists
```

A failed Job and the test Pods are kept for their logs (Helm does not manage hook
objects); after turning the preflight off, delete them with
`kubectl -n <namespace> delete job,pod,configmap -l app.kubernetes.io/name=search-preflight,app.kubernetes.io/instance=<release>`.

| Value | Default | |
| --- | --- | --- |
| `searchPreflight.enabled` | `true` | Renders only for an OpenSearch backend (SigV4, so AWS); Postgres search (GKE, AKS, kind) renders nothing. |
| `searchPreflight.warnOnly` | `false` | Report failures without blocking the install. |
| `searchPreflight.helmTest` | `true` | The same checks as `helm test` Pods. |
| `searchPreflight.eksClusterName`, `eksRegion`, `indexerRoleArn`, `readerRoleArn` | empty | Fill the printed `create-pod-identity-association` lines (`eksRegion`: the cluster's region when OpenSearch is in another; empty uses the OpenSearch region and says so). |

The hooks run the workload's runtime: Bun for the indexer (services image), and
`sessionReadApi.probeRuntime` for the reader (`node` for a Node-only image).

Like agent-relay's `databaseGuard`, the hooks carry
`agentworkforce.dev/preflight: "true"`: `--no-hooks` drops them.
`agent-relay-upgrade.sh --first-install` (`helm install --no-hooks`) still creates a
Helm release, so run `helm test` after it. `helm template` + apply (Alchemy) creates
no release and no test Pods: check OpenSearch there with
`scripts/support/diagnose-install.py --only search` and `--only pod-identity` after the apply.

## AWS RDS native customer profile

`profiles/aws-rds-native.yaml` composes the release shape used on EKS with
Amazon RDS, S3 through Pod Identity, OpenSearch, the read API, ingest edge, and
search indexer. It contains no customer origin, bucket, search endpoint, subnet
CIDR, CA hash, or approved services digest. Those values belong in a private
release overlay, and the chart refuses to render without them.

```bash
helm template agent-relay . -n agent-relay \
  -f profiles/aws-rds-native.yaml \
  -f /approved/private/release-values.yaml
```

The release overlay must set one reviewed services artifact under `worker`,
`alleyoop`, `sessionReadApi`, `ingestEdge`, and `searchIndexer`; the same public
History origin for read and ingest; the S3 bucket/region; OpenSearch settings;
the RDS CA SHA-256; the actual in-cluster Control Service URL used for token
introspection; and the ALB subnet peers admitted by the read API NetworkPolicy.
The chart rejects a missing or mismatched services digest before rendering.
Database credentials remain in existing Secrets created from the managed-RDS
bootstrap output. No customer credential belongs in either values file.

Before starting its child, the search-indexer bootstrap waits for the image's
complete migration ledger checksums and PASS generation. It tries the Sessions
migrator's existing PostgreSQL advisory lock for each read-only probe and releases
it before sleeping, so a bootstrap that starts first cannot block the migrator.
The prerequisite wait shares `searchIndexer.bootstrap.roleWaitSeconds` and
`rolePollSeconds` with the runtime-role activation wait; the Job deadline remains
the outer bound. After readiness, the bootstrap retains the lock across its child. This is deliberately not a
Helm hook: hookless installers render and apply the same resources. The Job has
`backoffLimit: 0`; its guard retries only PostgreSQL `XX000` catalog races
(`tuple concurrently updated` / `concurrent catalog update`) and `40P01`
deadlocks in the same Pod, using `searchIndexer.bootstrap.catalogRetry`. A
deadlock happens on upgrades: a changed bootstrap Job runs its idempotent DDL
and grants while the previous release's indexer and consumers still hold locks
on the same tables, and PostgreSQL rolls the victim transaction back. Permission, configuration and
other database failures remain immediate failures for operator inspection.
On the RDS-native profile the guard first waits, within the Job's deadline, for
`rds-setup.sh post` to activate `search_consumer_runtime`; it does not hold the
migrator lock while waiting. Thus the documented `pre` → Helm/migrate → `post`
sequence converges without deleting and recreating a pre-post failed Job.

The guard has source-only orchestration tests in
`ci/sessions-pipeline-profiles/search-indexer-bootstrap-guard.test.mjs`. Its
optional `.postgres.test.mjs` companion checks both real advisory-lock acquisition
orders and bounded failure against a disposable local Unix-socket PostgreSQL
fixture owned by the test runner (TCP disabled, `bootstrap_guard_test` user).
Set `SEARCH_BOOTSTRAP_PG_TEST_SOCKET` for that fixture and, when pg is not in the
normal module search path, `SEARCH_BOOTSTRAP_PG_TEST_MODULE`. Never point it at an
installation database; the tests replace only their fixture schema.

That artifact must be qualified as one unit. It must include the schema through
migration `046010`, the fresh-install read grants on `search_index`, and the
session-query read path selected by `READ_API_SESSION_QUERY=true`. The ingest
edge defaults `claimLockBusy: true`; the artifact must include pipeline #484
before claiming 429/Retry-After behavior for claim lock contention. An older
image can ignore that setting; no services image is selected by this change.
This does not remove the synchronous SQL claim or enable async admission.
The artifact must also come from relayhistory-pipeline `fe62ed80` or a reviewed
successor and implement `GET /v1/coordination/overlaps`; sessions-pipeline
defaults that endpoint on whenever `sessionReadApi.enabled=true`, rendering
`READ_API_COORDINATION_OVERLAPS_ENABLED=true` and
`READ_API_COORDINATION_OVERLAPS_BACKEND=postgres`. The Dashboard view is a
separate default-off selection. A digest that starts but
lacks any of those contracts is not acceptable: session list/search will answer
501, events reads will answer 503, or the Dashboard Overlaps tab will stay
hidden on 404. Record the merged source revision, successful publish run,
immutable destination digest, and a fresh-RDS read acceptance result in the
private release packet.

Migration `20261105047000_coordination_fact_readers` creates two partial
coordination-reader indexes. A fresh installation can let the migration build
them directly because the target tables are empty. Before running that migration
against a populated database, the database owner must prebuild the exact indexes
outside a transaction, one statement at a time:

```sql
CREATE INDEX CONCURRENTLY session_event_facts_coordination_writes_idx
  ON sessions.session_event_facts USING btree (org_id, workspace_id, ts, row_id)
  WHERE (cardinality(files_touched) > 0);
CREATE INDEX CONCURRENTLY session_output_facts_coordination_outcomes_idx
  ON sessions.session_output_facts USING btree (org_id, workspace_id, ts, row_id)
  WHERE (fact_kind = ANY (ARRAY['commit'::text, 'outcome'::text]));
```

Verify both indexes are valid and ready, then run the migration so it adopts
their exact definitions. Do not use the blocking-index override in production.

The profile disables the in-cluster HoopDb and MinIO, disables the legacy
alleyoop Deployment, and uses dedicated Pod Identity ServiceAccounts. The
disabled alleyoop subchart owns the native ingest edge's ServiceAccount object;
the edge selects that same name. The S3 bucket initializer is disabled because
Terraform owns bucket creation/versioning and the workload identity has object
permissions only. Run `scripts/selfhost/rds-setup.sh pre` before Helm and `post`
only after the HoopDb migration Job succeeds.

Session descriptions are deliberately a second activation. After the first
owner signs in, read the real workspace ID and add it to
`worker.nativeBrief.workspaceIds`; the value is a bounded explicit list and
never `"*"`. Repeat the render and acceptance checks when adding a workspace.

## Output facts, Output and the daily digest

`GET /v1/sessions/output`, `GET /v1/digest/daily` and coordination overlaps
all read the Postgres output facts of migration
`20261105045040_selfhost_output_facts` (commit, branch and file facts per
session). Three switches produce and serve them; the `aws-rds-native` profile
turns all three on:

| Value | Default | Renders |
| --- | --- | --- |
| `searchIndexer.outputFacts.enabled` (or `nativeConsumer.outputFacts.enabled`) | `false` | `RELAYHISTORY_SELFHOST_OUTPUT_FACTS=true` on the consumer: every indexing pass also writes the session's facts, in the same transaction as its directory events |
| `sessionReadApi.output.enabled` | `false` | `READ_API_OUTPUT_ENABLED=1`, `READ_API_OUTPUT_BACKEND=postgres` |
| `sessionReadApi.digest.enabled` | `false` | `READ_API_DIGEST_ENABLED=1`, `READ_API_DIGEST_BACKEND=postgres` |

The digest narrative model (`sessionReadApi.digest.narrative.model`) stays
unset by default, so the read API makes no model call and no session content
leaves the cluster. The digest statistics are still served; the narrative is
`provider_not_configured`. See
[the session read API guide](https://github.com/AgentWorkforce/infra/blob/main/docs/self-hosted-session-read-api.md#output-and-the-daily-digest)
before setting a model.

**Database prerequisites.** None beyond the profile's normal install. The
migration grants the four facts writers to `search_consumer_runtime` and the
readers to `bulls96_read_api`, both of which `scripts/selfhost/rds-setup.sh`
already provisions; turning the writer on needs no extra role or grant. The
services image must contain migration `045040` (any artifact that serves
coordination overlaps does).

**Coverage watermark.** The read API answers a window only after the
workspace has a coverage watermark
(`sessions.output_facts_workspace_state.complete_since`). Until then every
Output and digest window answers 501 `output_backfill_incomplete` /
`digest_backfill_incomplete`, and a window that starts before it answers
`*_before_watermark`. The only writer of the watermark is the output facts
bootstrap Job, which the chart renders when
`searchIndexer.outputFacts.bootstrap.enabled=true` (default off; there is no
equivalent Job for `nativeConsumer`, run it there per the pipeline runbook
`runbooks/selfhost-output-facts-bootstrap.md`).

The Job runs `SERVICE=session-pipeline-output-facts-bootstrap` from the same
services image as the indexer, as the schema owner from
`searchIndexer.bootstrap.existingSecret` (`search-indexer-owner` in the
profile). It queues every live session that owes facts for the running
indexer, waits up to `deadlineSeconds` (default 7200) for them, then marks each
workspace whose sessions all have complete facts, with `complete_since` set to
its earliest session. A watermark is never moved once written. The Job only
marks workspaces that already have sessions, so on a fresh install:

1. Install with the writer on (the profile default) and finish
   `rds-setup.sh post`. Facts are written from the first upload onward.
2. After the first sessions of a workspace have arrived, add this to the
   private values overlay and apply it with the release's normal
   `helm upgrade ... --no-hooks` command:

   ```yaml
   sessions-pipeline:          # omit this level when installing this chart directly
     searchIndexer:
       outputFacts:
         bootstrap:
           enabled: true
           runId: "1"
   ```

   Then wait for it:
   `kubectl wait --for=condition=complete --timeout=2h job -l app.kubernetes.io/component=output-facts-bootstrap`.
3. When another workspace starts uploading, change `runId` and run it again.

The Job name is a hash of its spec and `runId`: a reapply with the same values
never reruns it, and a new `runId` renders a new Job. `backoffLimit` is 0
because its non-zero exits need an operator: 2 means refused (missing
migration, consumer bootstrap not run, or not the owner identity; nothing was
written), 3 means some workspaces still owe facts (check the indexer, then
rerun; `allowPartial: true` turns 3 into 0 and leaves those workspaces
unmarked). Running it against a database that already holds history is a
database-owner decision: it only queues work for the indexer and inserts
watermark rows, but record that approval in the release packet.

Verify as the reader role inside a tenant transaction:
`SELECT * FROM sessions.output_facts_coverage_for('<workspace>', '<from>', '<to>')`
returns a non-null `complete_since` and `incomplete = 0`.

## Transcript search v2 rollout

Use a qualified services image containing relayhistory-pipeline `7ee12610` or
a reviewed successor, and apply its transcript relevance migration before the
new writer or reader. Keep `searchIndexer.search.backendId`, `keyPrefix`,
`completeSince`, OpenSearch prefix and ServiceAccount stable across versions.
The [pipeline runbook](https://github.com/AgentWorkforce/relayhistory-pipeline/blob/main/docs/transcript-search-v2.md)
defines the backfill checks and reader qualification.
For an existing OpenSearch domain, run `scripts/selfhost/opensearch-roles.sh`
to add the indexer `_analyze` grant, then use its `--check` mode to verify it.

1. Keep `searchIndexer.enabled=true` and the reader on v1. Set
   `searchIndexer.search.opensearch.eraseBothVersions=true` before v2 exists.
   When byte erasure is enabled, also set
   `operatorSessionErase.bytes.opensearch.eraseBothVersions=true`. An explicit
   `indexVersion=1` on each makes the rollout state visible; leaving it unset
   retains v1.
2. Set `searchIndexer.v2.enabled=true`, `v2.bootstrapOnly=true`, and optionally
   `v2.numberOfShards` (default 3). The Job-first phase also requires
   `searchIndexer.bootstrap.enabled=true` and
   `searchIndexer.bootstrap.existingSecret` set to the owner-connection Secret.
   Wait for the separate v2 bootstrap Job to
   complete. Then set `v2.bootstrapOnly=false`; the Job name stays the same
   while the v2 Deployment starts under the existing indexer ServiceAccount.
   During overlap, the indexer preflight still probes v1; the v2 bootstrap Job
   verifies v2 index creation, mapping, shard settings and `_analyze` under
   that ServiceAccount. Once v1 is disabled, the indexer preflight probes v2.
3. After v2 catches up and the reader is qualified, set
   `sessionReadApi.search.opensearch.indexVersion=2`. Keep v1 through the
   rollback window. To roll back, set the reader back to 1. Clients must
   discard v2 cursors and restart pagination from the first page in exact mode.
4. After the rollback window, set `searchIndexer.enabled=false` while keeping
   `v2.enabled=true`. Set `operatorSessionErase.bytes.opensearch.indexVersion=2`
   and set `operatorSessionErase.bytes.opensearch.eraseBothVersions=false`.
   The v2 writer retains the output-facts
   bootstrap Job when configured; change its `runId` for a new workspace.

For PostgreSQL search, keep `searchIndexer.enabled=true` and
`searchIndexer.bootstrap.enabled=true`. Set
`searchIndexer.search.postgres.backfillFoldOrgId` and
`backfillFoldWorkspaceId` together for each existing workspace and rerun
the consumer bootstrap Job after the migration. These values reach only that
Job. Change them for the next workspace, and complete the fold backfill before
switching the reader.

## Native canonical consumer (default off)

`nativeConsumer` supplies a dedicated canonical pointer/Postgres-search consumer
and optional owner bootstrap Job after qualifying the merged source/image and
migration generation. See [the operator contract](https://github.com/AgentWorkforce/infra/blob/main/docs/self-hosted-native-consumer.md)
for its two-pool TLS requirements, separate owner/runtime Secrets, indexer drain
and prepare/serve bootstrap order. No install profile enables it.

## Scrub-engine and reader ruleset contract

`global.scrubEngine` is one strict contract inherited by every self-host
workload and Job that runs the Services image, including ingest, read API,
publication, worker, search consumer and bootstrap entry points. Its three
fields default to empty strings and emit nothing, preserving the prior engine
and reader behavior:

```yaml
global:
  scrubEngine:
    engine: ""
    required: ""
    readerMaxRuleset: ""
```

For an existing install, phase 1 sets only `readerMaxRuleset: "10"`; verify
every Services workload is Ready or complete before phase 2 sets both `engine`
and `required` to `wasm-bindgen`. The chart then emits the exact
`SCRUB_ENGINE=wasm-bindgen`, `SCRUB_ENGINE_REQUIRED=wasm-bindgen`, and
`READER_MAX_RULESET=10` triple everywhere. A fresh install with an empty
Sessions database may start directly on the full triple because all readers
start before any object exists.

The chart refuses any engine other than empty or `wasm-bindgen`, a required
engine that differs from the selection, a non-string ceiling, and a wasm-bindgen
selection below ceiling 10. Legacy per-component `readerMaxRuleset` values are
retained as fallbacks for compatibility; when the shared ceiling is set, they
must be unset or equal it. Keep ceiling 10 during rollback while ruleset-10
objects exist. Rendering the contract does not qualify an image or prove its
runtime scrubber.

## Upload credential renewal route

When `nativeRouting.enabled=true`, `/v1/auth/token/refresh` always routes
exactly to the ingest edge, in both Control-only and independent reader modes.
The edge returns `401 refresh_not_supported`; Desktop then renews its upload
credential from its current Control sign-in. Sending this POST to the reader
returns `405` and leaves expired uploads retrying as an outage. Descendant paths
continue to use the reader; this adds no public internal issuer route.

## Capture policy upload check

`ingestEdge.capturePolicyUploads` sets the ingest edge's capture policy check on
batch uploads (`RELAYHISTORY_SELFHOST_CAPTURE_POLICY_UPLOADS`, pipeline
`selfhost-config.ts`):

- `null` (the default): renders nothing; the ingest edge uses `report`.
- `report`: a violating upload is logged (`capture_policy_upload_violation`)
  and accepted.
- `enforce`: it is refused, 409 `capture_policy_stale` (no or an older
  `X-Agent-Relay-Capture-Policy-Revision`) or 422
  `capture_policy_session_predates_policy` (under `sharing_mode: new`, a
  session whose first activity predates the organization's
  `sharing_mode_since`). Older sessions are refused on the server even when a
  Desktop sends them.
- Any other value fails the render. `ingestEdge.extraEnv` stays refused.

Only identities whose organization policy sets a key are checked. The 422 check
needs the organization owner to have SAVED `sharing_mode: new` on the Policies
page: a deployment default (relay-control `sharing.defaultMode`) has no
`sharing_mode_since`. Set relay-control `capturePolicyUploads` to the same value
so the direct-upload credentials ask is checked too. Needs a services image from
pipeline #532 or later; an older image ignores the variable.

## session.created.v1 producer (default off)

`ingestEdge.sessionCreated` configures the ingest edge's session.created.v1
producer (relayhistory-pipeline `src/session-ingest/session-created-v1.ts`).
The default renders nothing, byte-identical to the chart before it existed.
`ingestEdge.extraEnv` stays refused, so the three variables below come only
from this block.

| Value | Default | Renders on the ingest edge |
| --- | --- | --- |
| `ingestEdge.sessionCreated.enabled` | `false` (nothing) | `true`: `SESSION_CREATED_V1_ENABLED=true` and the two below. Must be a boolean. |
| `ingestEdge.sessionCreated.controlUrl` | `""` | `SESSION_CREATED_V1_CONTROL_URL`: Control's main HTTP origin, bare (no path, query or trailing slash) |
| `ingestEdge.sessionCreated.secret.name` / `.key` | `""` / `secret` | `SESSION_CREATED_V1_CONTROL_SECRET` from that Secret key (`secretKeyRef`, never a literal) |

- With `enabled: true` the render fails unless `controlUrl` and
  `secret.name`/`key` are set. `secret` takes exactly `name` and `key`, and
  must be a Secret of its own: not the runtime, Locker, Control client TLS,
  upload witness, verifier, analytics, operator session erase, upstream
  assertion or shepherd Secret (the agent-relay umbrella also keeps it off
  `relay-control.introspection.tlsSecret`). It holds the same value as
  relay-control's `SESSION_CREATED_INTAKE_SECRET` (at least 32 bytes). Set that
  on relay-control with `SESSION_CREATED_INTAKE_ENABLED=true` and
  `SESSION_AUDIENCE_FENCES_ENABLED=true` through `relay-control.extraEnv`, the
  secret with `valueFrom.secretKeyRef`.
- `controlUrl` is validated like `ingestEdge.relaycontrol.url`: `https://<host>[:port]`,
  or `http://<svc>.<ns>.svc[.cluster.local][:port]` only with
  `ingestEdge.allowInClusterHttp: true`. The edge already renders that flag as
  `ALLOW_IN_CLUSTER_HTTP`, and the producer reads it to admit the http Service
  origin, for example `http://relay-control.<ns>.svc.cluster.local`.
- The producer POSTs to `<controlUrl>/internal/v1/events/session-created`,
  which Control serves on its main HTTP router: the relay-control Service's
  `http` port (`service.port`, default 80). The `8443` introspection listener
  (`introspection.tlsSecret`) answers 404 there. The render refuses it: here
  when `controlUrl` equals the internal-trust `ingestEdge.relaycontrol.url`, and
  in the agent-relay umbrella for any `:8443` origin of the Control Service
  while the listener is on (relay-control then refuses `service.port: 8443`).
  Without the listener, `8443` may be Control's main port and is accepted.
- NetworkPolicy: the ingest edge's own policy (`ingestEdge.networkPolicy`) is
  ingress-only, so it needs no egress rule. relay-control's policy admits its
  `http` port from `networkPolicy.ingressFrom` (every same-namespace pod when
  empty, as in the shipped profiles). If you narrow that list, admit the ingest
  edge pods (`app.kubernetes.io/name: session-ingest-edge`) on Control's `http`
  port too.
- The producer mints and sends on either ledger (`ingestEdge.ledger: sql` or
  `s3`). While it is on, the same ingest edge also serves
  `POST /v1/delivery/live-start`. In native mode the shipped ingresses (EKS
  ALB, GKE, Traefik) already route the `/v1/delivery` prefix to the ingest
  edge, so it is reachable with no chart change. In gate-only mode
  (`global.relaygate.gateOnly.enabled`) relaygate fronts `/v1/delivery` and
  forwards only the routes it knows (others answer
  `relaygate_route_not_proxied`), so it needs a matching relaygate passthrough
  first: a relaygate change, not a chart setting. It needs a services image
  that contains the producer and its migration; an older image ignores the
  variables.

## S3 upload ledger (decision 0005, default off)

Pipeline decision 0005 (`docs/decisions/0005-s3-native-upload-ledger.md`) moves
upload accounting (batch idempotency, stored revisions, ownership, deletion
fences, re-arm markers) from SQL into objects under each user's admission
directory. Both values below are off by default, and the default render is
byte-identical to the chart before they existed.

### `ingestEdge.ledger: sql | s3`

- `sql` (default) renders nothing and keeps the SQL ledger.
- `s3` renders `INGEST_LEDGER=s3` on the ingest edge. Every admission path of
  that process (sync, the async consumer and direct-upload promotion) then claims
  and commits through `ledger-s3.ts`. Needs a services image built from
  pipeline main `8b2430c7` or later.
- Only the ingest edge gets `INGEST_LEDGER`. It is the only workload in this
  chart that admits uploads through the upload ledger
  (`src/session-ingest/selfhost-server.ts`). The legacy `alleyoop-ingest`
  (`src/alleyoop/ingest.ts`, the pipeline chunk/manifest routes), the worker
  components and the read API never call `ledger-sql.ts` or `ledger-s3.ts`.
  The read API and the eraser still read SQL `upload_deletions`. That is why
  `s3` keeps the database requirement (see the control mirror below).
- The render fails, as the binary fails at startup
  (`selfhost-config.ts` `selfhostLedger`), when `s3` is combined with features
  whose state is SQL-only:
  - `ingestEdge.sessionSelection: true` (`RELAYHISTORY_SELFHOST_SESSION_SELECTION`);
  - the operator session erase (`global.operatorSessionErase.fenceEnforced`,
    `operatorSessionErase.api.enabled`, `operatorSessionErase.bytes.enabled`),
    unless the install opts into the direct-to-S3 erase path below
    (`operatorSessionErase.stages: scoped` with `ingestEdge.s3EraseFence: true`).
  - Upload consent (`INGEST_UPLOAD_CONSENT`) is never rendered by this chart and
    `ingestEdge.extraEnv` is refused, so it is always `off` here.
- With `s3`, `ingestEdge.maxPerUser` and `maxPerOrg` no longer bound the sync
  path. The S3 ledger has no tenant slots.
- The ingest's Locker credential also needs GetObject and conditional PutObject
  (`If-None-Match: *` and `If-Match`) under
  `<keyRoot>/.admission-inbox/*/ledger/` (`batches/`, `revisions/`, `owners/`,
  `rearm/`) and on `…/upload-fences.json`. A reset also needs ListBucket on
  `…/ledger/owners/`, and the markers need GetObject on
  `<keyRoot>/.ledger/fence-authority.json` and
  `<keyRoot>/.ledger/fence-authority/*`. Nothing in the S3 ledger is ever
  deleted (pipeline `docs/selfhost-composition.md`).

### Operator session erase on the direct-to-S3 path (default off)

relayhistory-pipeline `docs/operator-session-erase-runtime.md` ("Direct-to-S3
path", pipeline main `ccb0f38f` or later) erases sessions on the S3 ledger with
async admission and direct desktop upload. Two values opt in, and only
together:

| Value | Default | Renders on the ingest edge |
| --- | --- | --- |
| `operatorSessionErase.stages` | `global` (nothing) | `scoped`: `SESSION_ERASE_STAGES=scoped` |
| `ingestEdge.s3EraseFence` | `false` (nothing) | `true`: `INGEST_S3_ERASE_FENCE=on` |

With both, every admission path of the ingest edge (sync, async accept before
staging, the async consumer and upload promotion) refuses an erased session
409 `operator_session_erased`, and the eraser proves only the org-scoped
staged prefixes. That is the writer-drain protocol async admission and direct
upload lacked, so the chart then lifts its `admission.mode=sync`,
`uploadDirect.mode=off` and S3-ledger erase refusals, and the agent-relay
umbrella lifts its `relay-control.historyUpload.mode=off` refusal.

The render fails, as the binary does at startup, unless all of these hold:
`global.operatorSessionErase.fenceEnforced`, `operatorSessionErase.bytes.enabled`,
`global.operatorSessionErase.workerTransition.enabled`, `ingestEdge.ledger: s3`
and `ingestEdge.locker.provider: s3`. A scoped pass completes
`erased_unverified`, so `global.operatorSessionErase.unverifiedOutcome.enabled`
(with `compatibleReceiptReaders`) is required too. Either value alone fails the
render with its own message. With Control's grants on, the umbrella also
requires `relay-control.historyUpload.bucket`/`keyRoot` equal to
`ingestEdge.locker.bucket`/`keyRoot`, and an edge that promotes every upload
Control grants:

| `relay-control.historyUpload.mode` | `ingestEdge.uploadDirect.mode` | Render |
| --- | --- | --- |
| `on` | `on` | allowed |
| `on` | `allowlist` or `off` | refused |
| `allowlist` | `on` | allowed |
| `allowlist` | `allowlist` | allowed, but the chart cannot compare the lists |
| `allowlist` | `off` | refused |

The edge leaves an upload from an excluded workspace current in
`<keyRoot>/.upload-inbox/` (`history_upload_direct_excluded`). Scoped erase does
not cover the upload inbox and the lifecycle rule expires only noncurrent
versions, so an erased session's bytes would stay there. With `allowlist` on
both sides (Control lists user IDs, the edge `org:`/`ws:` entries), **every
Control-allowlisted user's workspace must be on the edge allowlist**.

Known limit: `fenceEnforced` still refuses a ClickHouse reader
(`sessionReadApi.search.clickhouse.enabled`), so scoped erase is not available
on an install whose reader is ClickHouse.

Outside the chart, the Locker bucket needs the inbox lifecycle rule:
NoncurrentVersionExpiration with NoncurrentDays 1 on exactly
`<keyRoot>/.admission-inbox/` and `<keyRoot>/.upload-inbox/`, and no other
rule that expires anything under the key root (with the Terraform examples,
keep `sessions_bucket_noncurrent_version_expiration_days = 0`). The examples'
sessions bucket module replaces the whole lifecycle configuration on apply and
cannot express the inbox rule yet, so a rule added by hand is removed by the
next apply: re-check it after every apply. The eraser fails each pass
(`staged_lifecycle_missing`) until the rule is in force. The
eraser identity, its IAM role and the `bulls96_session_erase_search` login are
provisioned as for any erase install (docs/operator-session-erase-upgrade.md).

### Operator steps on self-host

With `s3`, **no org is admitted until a fence-authority marker covers it.**
Until then, every claim for that org is a retry, and its sync uploads answer
503. The chart never writes a marker. An operator writes one only after every
condition below holds. The fields are exactly:

```json
{"v":1,"fenceBackfill":"complete","revisionBackfill":"complete","ownershipBackfill":"complete","controlMirror":"on","rearmSweeper":"live","workerHttpAdmission":"off","writtenAtMs":<ms>}
```

- **Per org (use this first):** `<keyRoot>/.ledger/fence-authority/<org>.json`.
  Add `"orgId":"<org>"`, which must equal the org in the key.
- **Deployment-wide:** `<keyRoot>/.ledger/fence-authority.json`, with no
  `orgId`. Use it only after the full backfill of every org.

What each field asserts (`ledger-s3.ts` `FenceAuthorityDoc`), and what it means
on self-host:

1. **`workerHttpAdmission: "off"`.** The field names the hosted Worker's HTTP
   upload path, whose ledger is SQL (`INGEST_LEDGER=s3` refuses there). This
   chart has no such Worker. The condition behind the field still applies: nothing
   else may admit these users through a SQL ledger any more. For example, no other
   ingest release or replica with `ledger: sql` may serve the same bucket and key
   root. It must hold **before** the revision and ownership backfills run. An
   admission made after them would be missing from the S3 index and owner
   stubs.
2. **`fenceBackfill`, `revisionBackfill`, `ownershipBackfill: "complete"`.**
   Each user's SQL deletions and resets (`upload_deletions`, `upload_resets`)
   must be in their fence. SQL `ingest_record_revisions` must be in the revision
   index, and SQL `ingest_session_ownership` (and every session with SQL
   revisions) must be in owner stubs. These copies run after step 1. This chart
   ships no backfill Job. If the SQL tables hold nothing for the users the marker
   covers (for example, an ingest that never ran with `ledger: sql`), there is
   nothing to copy. Verify that against the database rather than assume it.
3. **`controlMirror: "on"`.** Every control route must write the S3 fence before
   SQL, so no deletion lands in SQL alone. On self-host the ledger's own controls
   do this: with `INGEST_LEDGER=s3`, selection and reset write the S3 fence first
   and then reconcile SQL `upload_deletions` (`withSqlControlMirror`). A failure
   on either side fails the control. It holds once every ingest replica serving
   these users runs `ledger: s3`. A replica on `sql` writes controls to SQL only.
4. **`rearmSweeper: "live"`.** The re-arm sweeper runs against this bucket and
   key root, armed and not in dry run (`rearmSweeper.enabled: true`,
   `dryRun: false`). With `rearmSweeper.orgs` set, it is live only for the
   listed orgs. The deployment-wide marker needs `orgs` empty.

Kill switch (pipeline `docs/selfhost-composition.md`, "Stopping admission"):

- To stop one org, write an **invalid** marker (for example `{}`) at its per-org
  key. Deleting it is not enough while a valid deployment-wide marker exists.
- To stop every org, delete or invalidate the deployment-wide marker **and**
  every per-org marker.

Either way, already-claimed batches still commit, and each warm instance stops
within its 60 s cache.

Suggested order:

1. Set `ledger: s3` and enable `rearmSweeper` in the same upgrade. The sweeper
   requires `ledger: s3`, and nothing is admitted yet. A first pass with
   `dryRun: true` is optional, but it is not live.
2. Set `dryRun: false`.
3. Confirm step 1 of the list above, then run and verify the backfills.
4. Write the per-org marker.

Enabling any of this on an environment is a deliberate operator decision.

### Re-arm sweeper (`rearmSweeper`)

A commit that a deletion, disable or reset reached after its claim writes a
re-arm marker under `…/ledger/rearm/`. The sweeper
(`rearm-sweeper.ts`) erases that session's canonical copy again and records
completion. It is a precondition of the marker's `rearmSweeper: "live"`.

- **Shape.** A CronJob (`<release>-rearm-sweeper`). The default schedule is
  `*/5 * * * *` with `concurrencyPolicy: Forbid`, `backoffLimit: 0` and
  `activeDeadlineSeconds: 1800`. It runs one pass of
  `bun run /app/src/session-ingest/rearm-sweeper-main.ts`. The image's
  `SERVICE=s3-ledger-rearm-sweeper` entry runs `--loop` for a Deployment, so the
  CronJob runs the one-shot main directly.
- **Exit codes and resume.** A pass exits:
  - `0` when complete;
  - `3` when incomplete or a marker failed;
  - `2` when refused or misconfigured, for example `access_denied` on a
    401/403;
  - `4` on any other failure.

  A real pass saves its position in a durable cursor at
  `<keyRoot>/.ledger/rearm-sweeper/cursor-<hash>.json`, so a failed or killed
  Job resumes on the next tick. Alert on failed Jobs, and on the `corrupt` count
  in the one JSON line each pass logs.
- **Targets.** Image, bucket, region, endpoint, `ALLOW_IN_CLUSTER_HTTP` and key
  root are taken from `ingestEdge`. They are never set separately, because
  "live" means this bucket and key root. Optional:
  - `orgs` (`INGEST_REARM_ORGS`);
  - `dryRun` (`INGEST_REARM_DRY_RUN=1`, no write and no delete, so not live);
  - `concurrency` (1-16) and `maxMarkers` (1-10000).
  - `orgReceipts` (`INGEST_REARM_ORG_RECEIPTS=on`): also write a pass receipt per
    fully swept org, timed by that org's key range, so a long or resumed every-org
    pass still proves each org (needs a services image with per-org coverage
    receipts; about one small object per covered org per pass).
- **Credentials.** `credentials.mode` is `secret` (the default) or
  `podIdentity`:
  - `secret`: set a dedicated `existingSecret`. The chart mounts it as files and
    sets `INGEST_REARM_CREDENTIALS=keys` with `INGEST_REARM_S3_*_FILE`. The render
    refuses the ingest runtime, Locker writer and upload witness Secrets, because
    this credential deletes object versions.
  - `podIdentity`: the chart sets `INGEST_REARM_CREDENTIALS=podIdentity` and
    nothing else, and mounts no Secret (`existingSecret` must stay empty). The EKS
    Pod Identity agent injects `AWS_CONTAINER_CREDENTIALS_FULL_URI` and
    `AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE`, and the endpoint must be the trusted
    Pod Identity address. The binary reads them through the same helper as every
    Locker client (`src/shared/locker.ts`).
    - It needs `serviceAccountName` with its own Pod Identity association. The
      render refuses the ingest's ServiceAccount, because the sweeper's role
      deletes object versions.
    - It needs a services image built from pipeline main `9be2ad8e`
      (relayhistory-pipeline #602) or later. An older image refuses the mode at
      startup and exits `2`.
    - A pass ends 5 minutes before the Pod's credentials expire, and refuses to
      start (`credentials_expiring`, exit `2`) if they are already that close.
    - An error from the container credential endpoint exits `4` (retryable, the
      next tick tries again). A missing or untrusted endpoint exits `2`.
  - `webIdentity` (IRSA) is refused: the binary has no web identity mode.
  - `serviceAccountName` (and `createServiceAccount`) give the Pod its own
    identity in either mode.
- **Requirements.** `ingestEdge.enabled: true`, `ingestEdge.ledger: s3` and
  `ingestEdge.locker.provider: s3`. The sweeper lists and deletes S3 object
  versions.

#### Re-arm sweeper IAM

Derived from the operations in `rearm-sweeper.ts`, `rearm-sweeper-main.ts` and
the shared eraser (`neon-s3-erasure/eraser.ts`), matching the pipeline's
`docs/selfhost-composition.md`:

- `s3:ListBucket` on the bucket, **unconditioned**. A prefix condition turns the
  HEAD of a missing completion record into a 403, which aborts the pass with
  `access_denied`.
- `s3:GetObject` (GET and HEAD) on:
  - `<keyRoot>/.admission-inbox/*/ledger/rearm/*` (markers and their
    `.done/`/`.corrupt/` records);
  - `<keyRoot>/.admission-inbox/*/ledger/owners/*`;
  - `<keyRoot>/.admission-inbox/*/upload-fences.json`;
  - `<keyRoot>/.ledger/rearm-sweeper/*`;
  - the canonical `…/manifest.json` (deriving an unstamped owner stub's machine).
- `s3:PutObject` (conditional) on:
  - `<keyRoot>/.admission-inbox/*/ledger/rearm/*.done/*`;
  - `<keyRoot>/.admission-inbox/*/ledger/rearm/*.corrupt/*`;
  - `<keyRoot>/.ledger/rearm-sweeper/*` (the cursor).
- `s3:ListBucketVersions` on the bucket, and `s3:DeleteObjectVersion` on the
  canonical layout. This covers each session's transcript directory
  `<keyRoot>/<org>/v1/ws=…/m=srv_…/h=…/` and its live pointer
  `<keyRoot>/<org>/live-sessions/v1/ws=…/m=srv_…/h=…/`.
- With SSE-KMS on the bucket, the matching `kms:Decrypt` and
  `kms:GenerateDataKey` grants on the key.
- The same policy applies to the static-key user (`secret`) or to the Pod
  Identity role (`podIdentity`).

The sweeper never deletes a ledger object, never writes SQL and never writes
search. For index and search rows, `rearm-sweeper.ts` relies on the
`ObjectRemoved:Delete` events of its version deletes reaching the indexer.
Whether a self-host consumer receives those events depends on that install's
bucket notifications. This chart does not configure them.

## Search reconcile cadence

`searchIndexer.reconcile.intervalSeconds` is optional (null by default). With a
qualified services image that supports `CONSUMER_RECONCILE_EVERY_SECONDS`, set an
integer from 10 to 1799 to shorten the existing self-host S3/Postgres or OpenSearch
consumer's poll interval. It stays below the unchanged 30 minute lookback. This
setting is emitted only on the runtime consumer and is excluded from the
bootstrap Job identity; it changes neither a partial-read guard nor pending
retry/dead-letter state. Unset preserves the image's legacy cadence.

Image 892/bda9 does not understand this seconds setting: first qualify and pin an
image with the producer change. A shorter poll interval is not a latency
guarantee: source listing/index work, upload admission, retries and backlog must
fit the end-to-end budget. Changing the consumer image can rotate the existing
image-bound bootstrap Job and needs normal plan review; cadence alone does not.

`worker.nativeBrief.sweepSeconds` already controls the native summary sweep.
Its first native SQL sweep can arm work as due now; do not treat the legacy
idle default of 600 seconds as its first-summary delay. Fresh-work fairness, model capacity
and the live creation-to-read/summary proof remain separate requirements.
The nativeBrief image must match the migration image and active sibling worker
images; the chart deliberately refuses an independent brief image override.

## Bounded consumer repair

`searchIndexer.boundedRepair.enabled=true` renders
`CONSUMER_BOUNDED_REPAIR_ENABLED=true` only on the runtime search indexer.
It requires `searchIndexer.enabled=true` and a qualified services image with the
bounded repair contract. Default false renders no flag. Bootstrap environments,
Job identities, credentials, IAM and the existing processing guards are unchanged.
Changing the services image remains a separate bootstrap/rollout review.

The source contract bounds each discovery/repair turn's work counts while
retaining durable progress and ordinary retries. It does not enable committed
discovery, reserve fresh execution capacity, repair the unmanaged mutable-manifest
commit-authority gap or guarantee native read/summary latency. Qualify the selected
image and backend separately; do not run a legacy consumer against the same
backend while opting into bounded repair. Roll back by disabling the flag;
retain existing retry/dead-letter state.

## Reserved first-summary capacity

`worker.nativeBrief.firstSummary.enabled=true` pairs the existing brief worker
(backfill lane) with a dedicated fresh Deployment. Both use the same qualified
nativeBrief image, workspace list, database/CA/model credentials and model.
Existing migration and active-sibling image equality remains required.
`windowSeconds` defaults to 120 (1..3600) and `freshReplicas` to 1 (1..10); each fresh
replica reserves one active model call. Use the existing `sweepSeconds` setting
(e.g. 5), then validate capacity and creation-to-recorded-summary time under load.

The pair needs a services image implementing FIRST_SUMMARY_LANE and WINDOW_SECONDS.
The deployed 892 image does not implement them. Provider historical creation time,
not upload time, determines freshness. No privacy/revision/lease/quota guard is
weakened; source scheduler proof is not a live latency guarantee. A continuously
changing source can still refuse stale model output. Roll back both lanes together
by disabling firstSummary; the existing worker resumes the all-work lane.

The old Deployment selector stays unchanged. The new Deployment has a distinct
component selector and, when configured, its own equally scoped model/analytics
egress policies. Defaults add no Deployment, lane env, secret or policy.

Shared caps retain their documented concurrent-worker softness; adding fresh
replicas increases that existing concurrency bound. Provision and validate the
model budget for the selected replica count.

`worker.nativeBrief.firstSummary.reservedDailyAttempts` defaults to `0`, preserving
equal caps. A positive reserve requires the pair and must be a strict integer
smaller than the configured positive `globalDailyCap`. The backfill lane receives
`globalDailyCap - reservedDailyAttempts`; the fresh lane keeps the existing global
cap (default 2000), and both retain the existing per-session cap (default 10).
This partitions headroom inside the existing spend ceiling; it never adds model
attempts. Both workers still count the same install-wide attempt total, so fresh
attempts can make backfill stop sooner. Existing concurrent-admission softness
remains; this is not an atomic budget reservation. The source treats zero cap as
deny-all, not unlimited; the chart keeps its existing positive-cap validation and
refuses a reserve that would leave backfill with zero attempts. Disable the pair
only after resetting the reserve to zero. All other model/lease/privacy guards
and selectors remain unchanged.

## Bounded partial-search policy

`sessionReadApi.search.partialSessions` keeps its existing unset, `refuse` and
`skip` behavior. The explicit `skip-bounded` mode requires a separately qualified
new service image; the hosted Lambda does not support it. That source mode
recomputes a bounded partial-session exclusion set on every page and rechecks
before returning. Overflow, an undecided check or newly partial IDs outside the
excluded set refuse with 503 rather than return unexcluded rows. Incomplete
metadata carries only `reason: session_partial`, not session IDs or counts.
This is not an atomic cross-store or per-hit epoch/ABA guarantee. The chart
only selects the enum; it does not change defaults, images or backend guards.

### Azure SAS socket stage-worker key root

For a qualified services image with Node Locker custom-stage handlers,
`worker.locker.azure.auth: sas-socket` renders `PIPELINE_KEY_PREFIX` once on
Bob Costas, Referee and the metadata indexer. `worker.locker.azure.keyPrefix`
defaults to `96bulls` and must equal `ingestEdge.keyRoot`, the bare root without
an org suffix. A different root is supported only by the stage-worker subset:
set both values and leave the canonical session read API disabled. An enabled
canonical reader (`sessionReadApi.extraEnv` with `LOCKER_BUCKET`) still requires
the literal `PIPELINE_KEY_PREFIX=96bulls`; the writer and stage root must also
be `96bulls`. The chart refuses custom-root stage compositions with that reader,
including a reader left on the default root while the writer uses a custom one.
The custom-root stage fixture does not qualify a complete canonical-reader install.
Remove manual
`PIPELINE_KEY_PREFIX` entries from `worker.extraEnv` or those components' `env`;
the chart refuses duplicates and indirect values. In SAS socket mode,
`worker.secretKeys.lockerAzureAccountKey` must be empty, and
`worker.sessionAnalysis.enabled`, `worker.components.coordination-advisor.enabled`
and `worker.components.session-brief.enabled` must be false. The three stage
workers can be enabled. Image defaults are unchanged.
This does not add Azure support to brief, analysis, advisor or erase paths.

### Exact session-list filters (default off)

`sessionReadApi.sessionListFilters.enabled: true` renders
`READ_API_SESSION_LIST_FILTERS=true` only on the runtime Read API. The leaf
`session-read-api` chart uses `sessionListFilters.enabled`. False (the default)
omits the variable and preserves the image's existing list-filter refusals.
The value must be a boolean; the managed variable cannot be set through
`extraEnv`. Jobs, bootstrap identity, consumers and other reader flags are
unchanged by this option.

Enable only after adopting a qualified services image that supports the exact
list-filter contract and verifying migration
`20261105062400_session_directory_exact_filters.sql` and its required RPCs/role
grants through that image's normal migration and verification path. The image
must implement exact full project identity and inclusive `since`/`until` filters
before pagination on `GET /v1/sessions`. This chart does not install that schema,
select a new image, enable the option in any profile, or qualify native latency.
Do not infer compatibility from rendering this opt-in against an older image.


Gate-only History routing admits Exact `GET /v1/session-intel/work-groups`
through relaygate for scope `sessions` or `all`. The umbrella pins relaygate
v0.1.3, digest `sha256:c3d758429b538f2f9c2abf6590ef69ba530d0c3b1de99d5882378b31a636a9a2`,
from corrected source `701c76b2daca9753849088ed9fa9327677089e1d` (#61).
The leaf chart's external gate must include that source or a reviewed equivalent;
**b67e552 and #60/5813c63 alone are insufficient**. See the
[work-group route and verified release evidence](https://github.com/AgentWorkforce/infra/blob/main/docs/self-hosted-relaygate.md#work-group-reads)
for gate-off behavior, private-listener boundaries and the EO staging allowlist.
