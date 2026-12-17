# Session read API chart preparation

`readerMaxRuleset` manages the read API's `READER_MAX_RULESET` ceiling. It
defaults to `null` and omits the binding. Explicit `8`, `9`, or `10` opts into
strict marker and chunk checks; `extraEnv` cannot override it. Use a qualified
image containing the reviewed #489 compatibility and binding fixes, before a
writer emits newer objects. The value neither selects writer output nor enables
the reader. Retain the required explicit ceiling while newer objects remain.

This is default-off chart plumbing for merged pipeline
[#317](https://github.com/AgentWorkforce/relayhistory-pipeline/pull/317) (reviewed
at `a7d7a5db`) and [#318](https://github.com/AgentWorkforce/relayhistory-pipeline/pull/318)
(reviewed at `441e4862`). It does not enable a read service, change relaycontrol
routing, grant database privileges or establish a new runtime proof.

The session read API now has its own chart, `charts/session-read-api`, which installs on its own. The sessions-pipeline chart carries it as a default-off dependency under `sessionReadApi.*`. The old `readApi` key refuses to render with a migration message, so two readers cannot run; the Deployment and Service keep the name `<release>-read-api`. Move the old block, taking Postgres TLS from `extraEnv` to `postgres.tlsProfile` and `postgresCa`, and do not use `--reuse-values` for this upgrade. With `enabled:false`
(the default), it renders no read API objects. Enabling it requires an explicit
compatible image digest, a configuration Secret, public HTTPS origin with multi-label DNS (no credentials, IP/single-label/local
host, path, query or fragment; optional port 1–65535),
workspace allowlist and an explicit auth mode. `completeSince` defaults to
`epoch` for a new self-host store populated only by its own ingest: the store is
complete from inception. It renders `READ_API_COMPLETE_SINCE`, not
`SESSION_READ_COMPLETE_SINCE`. The installation timestamp is not a coverage floor;
using it refuses detail for older sessions and can return `501 history_floor`
for unbounded searches. When importing partial legacy history, explicitly set
the earliest ISO timestamp from which coverage is complete and align the
indexer's floor. Preserve that explicit value on upgrades; do not claim epoch
coverage for a partial import.

The standalone reader keeps `coordinationOverlaps.enabled: false`. The
sessions-pipeline adapter overrides it to `true` when the reader is enabled and
renders both `READ_API_COORDINATION_OVERLAPS_ENABLED=true` and
`READ_API_COORDINATION_OVERLAPS_BACKEND=postgres`. This requires a qualified
services image from relayhistory-pipeline `fe62ed80` or a reviewed successor and
migration `20261105047000_coordination_fact_readers`. The Dashboard view remains
separately default off.

`sessionShareTranscript.enabled` is also default off. It is chart wiring for
Pipeline's proposed `GET /v1/sessions/{id}/share-transcript`, not an available
runtime feature. No released image includes this route yet; keep it off.
When eventually enabled, the chart renders `READ_API_SESSION_SHARE_TRANSCRIPT_ENABLED=true` and
`READ_API_SHARE_VERIFIED_WORKSPACES` only on the read API. The latter is a
comma-separated list of exact `<org id>/<workspace id>` pairs whose full
uploader identity history an operator verified. Workspace-only entries,
wildcards and an empty enabled list are refused. The route needs `LOCKER_BUCKET`
in the existing canonical `extraEnv` layout, migration `20261216060000` applied
with separate approval, and the workspace in `directoryWorkspaces`.

Enable the route only through the `sessions-pipeline` release with
`ingestEdge.enabled=true`. Set literal `sessionReadApi.extraEnv` entries for
`INGEST_LEDGER` and `PIPELINE_KEY_PREFIX` equal to the resolved
`ingestEdge.ledger` and `ingestEdge.keyRoot`. The chart refuses missing,
nonliteral or mismatched entries. The read API pod uses these literals, so
changing either one changes its pod template and rolls the pods. A standalone
read API cannot prove the ingest match and refuses the route. This supports
both SQL and S3 ledgers without changing either. The release also generates
an immutable ConfigMap as an upgrade guard; pods do not read it. To change
ledger or key root, first upgrade with Share off and wait for the read API
rollout to finish with no old pod left. Then change the ingest setting and
upgrade, and finally enable Share in another upgrade. With either ledger, the
read API needs `s3:GetObject` for
`<key root>/.admission-inbox/*/upload-fences.json` in `LOCKER_BUCKET`, plus
`s3:ListBucket` for that prefix so a missing record can be distinguished from
access denial. The optional Terraform read role grants broader bucket read and
list permissions, but the effective deployed policy is not verified. Review
permissions before enablement; do not change IAM as part of this chart PR.

With the default 32 MiB `READ_API_CANONICAL_SCOPE_BYTES`, the chart requires
`resources.limits.memory` of at least 1536Mi (1.5 GiB). An explicit 16 MiB
scope permits a 1Gi limit. A larger value is for ordinary reads only: Share
links are public, so the image itself must cap Share reads at 32 MiB. The chart
cannot check that. Verify it for your image, then set
`sessionShareTranscript.cappedImageDigest` to the same value as `image.digest`;
after an image change the chart refuses until you confirm the new digest. The
required memory is then 1536 MiB plus 12 MiB for each MiB above 32, for example
2688Mi at 128 MiB. That covers two Share reads and one ordinary read of full
size; several large ordinary reads at once need more. The chart's default 512Mi limit cannot serve this
route. Pipeline measured two concurrent Share reads on a laptop, not in a pod;
measure pod memory in a test environment. Set
`canonical.pinLaggingPointer=true` for reads during uploads. Leave the feature
off until the implementation, image, migration, workspace proof, fence
record permissions and memory sizing pass review.

On a gate-only install (`global.relaygate.gateOnly.enabled=true`), either
Control's `sessionShares.enabled` or the read API's
`sessionShareTranscript.enabled` requires a relaygate image containing the
exact owner-scoped Share transcript proxy (relaygate 0.1.4 or later). Set
`global.relaygate.gateOnly.relaygateImageVersion` to that image's verified
source version and pin its digest in `relaygate.image.digest`. The chart rejects
the current 0.1.3 digest even if a higher version is declared. The declared
version is an operator assertion: verify the image's provenance and behavior
before enabling Share. The read API continues to make the owner and withdrawal
decision; relaygate forwards only the caller's mapped Control read credential.
Use a relay-control version that mints its internal Share read token with
`reader_kind: "share"` on mint and refresh; an older version cannot serve Share
behind relaygate.
If every relaygate `controlPrincipals` policy rule names `readerKinds`, a rule
for that principal must list `share`. Point Control's Sessions read URL at
relaygate's root Sessions listener (`SESSIONS_PORT`), which accepts the internal
mint path; the public Sessions host does not accept that path.
Upgrade the gate image before adding `share` to a `readerKinds` policy and then
updating Control; roll back by removing `share` from the policy before
downgrading the gate image.
Both Share switches stay off by default.

On a fresh install the migration builds its two partial indexes directly on
empty tables. On a populated database, prebuild the exact indexes with
`CREATE INDEX CONCURRENTLY`, one statement at a time and outside a transaction:

```sql
CREATE INDEX CONCURRENTLY session_event_facts_coordination_writes_idx
  ON sessions.session_event_facts USING btree (org_id, workspace_id, ts, row_id)
  WHERE (cardinality(files_touched) > 0);
CREATE INDEX CONCURRENTLY session_output_facts_coordination_outcomes_idx
  ON sessions.session_output_facts USING btree (org_id, workspace_id, ts, row_id)
  WHERE (fact_kind = ANY (ARRAY['commit'::text, 'outcome'::text]));
```

Verify both indexes are valid and ready before running the migration, which
adopts the exact definitions. The blocking-index override is not a production
upgrade path.

A separate Secret supplies the optional relaycontrol introspection credential.
`sessionReadApi.search.backend` defaults to `postgres` and renders `SEARCH_INDEX_BACKEND`.
It selects the registered adapter in the compatible upstream image; it does not
implement an adapter or fall back to ClickHouse. Other backends may be configured
only when that image registers them. Hosted ClickHouse stays behind the same
upstream seam. OpenSearch work is upstream pipeline PR #315, not implemented or
proved by this chart. The kind core profile explicitly selects postgres while
leaving the component disabled.
These configuration values are passed to the existing upstream service entry;
infra implements no token verification or data-path bridge.

`SERVICE=session-read-api`, `RELAYHISTORY_SELFHOST_READ_API=true` and the HTTP
port are managed by the chart. `extraEnv` cannot duplicate managed names or
itself. It supports Secret key references, while extra read-only CA mounts and
transport/adapter settings can follow the eventual upstream assembly contract.
The services image runs Bun; compatible Node-only images can select
`sessionReadApi.probeRuntime=node`. No Kubernetes API token is mounted by default.

The configuration JSON must use the approved least-privilege read-role
connection, not the migration-owner URL. The read image must be compatible with
the deployed worker/migrator generation and published read-role/RPC contract;
a container entry alone does not establish that image pair. Database role creation/ACLs remain with
the pipeline owner. The default is now `sessionReadApi.auth.mode=relaycontrol_only`. `legacy` requires explicit
`sessionReadApi.auth.relayauth.jwksUrl` and `.issuer` values so the runtime does not fall
back to hosted defaults. Introspection requires the
matching relaycontrol implementation, exact audience and Secret. The deployment
inherits the namespace network policy; kind already denies external egress to
every pod. No new egress allow rule is introduced.

For an image containing merged pipeline
[#364](https://github.com/AgentWorkforce/relayhistory-pipeline/pull/364)
(`8a075b26ca8ff693e068bec4f1e22bcb9dbb8413`),
`sessionReadApi.auth.mode=relaycontrol_only` selects the backend's Control-only verifier.
It requires `sessionReadApi.auth.relaycontrol.enabled=true`, its URL and Secret
reference, and empty `sessionReadApi.auth.relayauth.jwksUrl` and `.issuer` settings.
The chart emits `READ_API_AUTH_MODE=relaycontrol_only` and omits both legacy
issuer variables. It rejects contradictory settings and managed-variable
extraEnv overrides. The default legacy mode emits no `READ_API_AUTH_MODE`,
preserving compatibility with earlier reader images. Neither mode is enabled
by a profile, and the earlier reader-only image predates this backend feature.

## Output and the daily digest

`output.enabled` and `digest.enabled` (strict booleans, default `false`; the
`aws-rds-native` profile sets both) serve `GET /v1/sessions/output` and
`GET /v1/digest/daily` from the Postgres output facts of migration
`20261105045040_selfhost_output_facts`, through the reader role:

| Value | Renders |
| --- | --- |
| `output.enabled: true` | `READ_API_OUTPUT_ENABLED=1`, `READ_API_OUTPUT_BACKEND=postgres` |
| `digest.enabled: true` | `READ_API_DIGEST_ENABLED=1`, `READ_API_DIGEST_BACKEND=postgres` |
| `digest.narrative.model` | `READ_API_DIGEST_NARRATIVE_MODEL`, plus `OPENAI_API_KEY` and `READ_API_DIGEST_NARRATIVE_DB_URL` from `digest.narrative.apiKey` / `writerDatabaseUrl`, and `OPENAI_BASE_URL` from `baseUrl` when set |

These names are reserved from `extraEnv`; move an existing `extraEnv` setting
of them to the values above before upgrading.

The routes need a facts writer (sessions-pipeline
`searchIndexer.outputFacts.enabled` or `nativeConsumer.outputFacts.enabled`) and
the per-workspace coverage watermark written by the output facts bootstrap Job.
Until a workspace is marked, its windows answer 501 `*_backfill_incomplete`.
The [sessions-pipeline chart README](../charts/sessions-pipeline/README.md#output-facts-output-and-the-daily-digest)
says when to run the Job.

`digest.narrative.model` is empty by default: the read API makes no model call
and sends no session content out of the cluster. The digest statistics are
served either way; without a model a narrative cache miss is a 200 with
`narrative.unavailable = provider_not_configured`. Setting a model sends the
scrubbed digest prompt to `<baseUrl>/chat/completions` (default
`https://api.openai.com/v1`) and needs both Secret references. The writer URL
must be the `bulls96_digest_narrative` login (the pipeline's
`supabase/bootstrap/digest_narrative_role.sql`); the service refuses any other
login. Selecting a model is an egress and data-handling decision for the
customer, and the namespace egress policy must allow the destination.

The narrative writer and operator session erase cannot run together. The
writer has no erase drain protocol yet, so the session-erase runtime refuses
every delete (503 `unsupported_storage`) while `bulls96_digest_narrative` can
log in, or while `sessions.daily_digest_narratives` holds a narrative for the
workspace. So the infra provisioning creates the role **NOLOGIN**, with its
password set and saved, and the agent-relay chart refuses to render the
operator erase API together with a `digest.narrative.model`:

| Path | Default | Narrative writer opt-in (fresh install) |
| --- | --- | --- |
| `rds-setup.sh pre` from this checkout, or `configure-rds.sh` with `RELEASE_VERSION=checkout` | NOLOGIN | `PROVISION_DIGEST_NARRATIVE_LOGIN=1` |
| `configure-rds.sh` with a published `RELEASE_VERSION` (the default), and the EKS recipe's vendored copy | **LOGIN**: it downloads `rds-setup.sh` pinned at `RDS_SETUP_COMMIT` (2026.11.18), which predates this change | run `ALTER ROLE bulls96_digest_narrative NOLOGIN;` as the RDS master after the install, until a release moves the pin |
| `scripts/selfhost/rds-hoopdb-activate.sql` (manual RDS setup) | NOLOGIN | `-v digest_login=1` |
| `databaseGuard.repair` (db-repair hook) | NOLOGIN | `databaseGuard.repair.digestNarrativeLogin=true`, or a `digest.narrative.model` with `sessionReadApi.enabled` |

`08-session-erase.sh --stage api` checks the role whichever path built the
install, and refuses to turn the erase API on while it can log in.

To enable the writer on an existing install, set its login and a password you
know in one statement, as the RDS master:
`ALTER ROLE bulls96_digest_narrative LOGIN PASSWORD '<password>';`, and use
that password in `writerDatabaseUrl`. Use the saved
`bulls96_digest_narrative` file under `~/.agent-relay-install/passwords` (or
`hoopdb-login-url-bulls96_digest_narrative` when db-repair built the install)
only if that install created the role: when `configure-rds.sh` or `03b` wrote
the file because it was missing, the file is a local placeholder that does not
match the database, so set a new password as above.
If you are not running the writer and the role can log in (every install
built before this change, and the published installer above), make it
NOLOGIN, as the RDS master: `ALTER ROLE bulls96_digest_narrative NOLOGIN;`

## Self-issued tokens

`auth.mode=self_issued` makes the read API issue and check its own opaque tokens
([contract](https://github.com/AgentWorkforce/relayhistory-pipeline/blob/main/docs/contracts/session-read-api-v1.openapi.yaml)).
It needs an image from pipeline `eebaced9` or later:
`ghcr.io/agentworkforce/96bulls-services@sha256:d55840ab4bf4e2fea3769db690f3c8d32979ab455ef251172f914ac011cb8c33`.
The database must also carry the token functions from pipeline migration
`20261105044000`. `relaycontrol_only` stays the default.

| Value | Renders | Notes |
| --- | --- | --- |
| `auth.mode: self_issued` | `READ_API_AUTH_MODE=self_issued` | Fails closed: anything below that is missing refuses to render |
| `auth.relaycontrol.enabled: false` | omits every `RELAYCONTROL_*` setting and `RELAYHISTORY_ACCEPT_RELAYCONTROL_TOKENS` | Required; the service refuses Control introspection in this mode. `url` and `existingSecret` must be empty |
| `auth.selfIssued.internalSecret.existingSecret` and `.key` (default `READ_API_INTERNAL_SECRET`) | `READ_API_INTERNAL_SECRET` from that Secret | Required. At least 32 characters with no surrounding whitespace; the service checks this at startup, because Helm cannot read the Secret. Control presents the same value |
| `auth.selfIssued.previousInternalSecret.existingSecret` and `.key` (default `READ_API_INTERNAL_SECRET_PREVIOUS`) | `READ_API_INTERNAL_SECRET_PREVIOUS` from that Secret | Optional, for a rotation overlap. Must hold a different value |
| `auth.selfIssued.accessTokenTtlSeconds` (default 300) | `READ_API_ACCESS_TOKEN_TTL_SECONDS` | Integer from 60 to 300 |
| `origin` | `READ_API_ORIGIN` | The token audience; Control must send this origin |
| `login.advertisesSync: false` | | Required; `POST /v1/cli/login` does not exist in this mode |
| `networkPolicy.enabled: true`, `networkPolicy.controlFrom` | a NetworkPolicy admitting those peers on the service port | Required. `controlFrom` entries need `podSelector` labels |

`/internal/*` is kept off public paths in two ways. The chart's optional Ingress
(`ingress.enabled`) routes only the `/v1` prefix; the host comes from `origin`.
The NetworkPolicy admits Control through `controlFrom`, and the carriers of public
traffic through `networkPolicy.publicFrom` (required with `ingress.enabled`).
The service serves both on one port, and a NetworkPolicy cannot tell paths apart,
so `publicFrom` peers can reach `/internal/*` at the network layer. That is why
they must be proxies that route only `/v1`: never a whole namespace of workloads,
and never a catch-all (`0.0.0.0/0`, or a peer with no selector labels, refuses
to render). `/internal/*` also still requires the internal secret. A proxy you
run yourself instead of this Ingress must route only `/v1` and must not forward
un-normalized paths such as `/v1/../internal/...`, which the service normalizes.

`events.messageIds` (default false) renders `READ_API_EVENT_MESSAGE_IDS=true` and
requires `LOCKER_BUCKET`, because the service serves message ids only from the
canonical store.

The same backend merge adds canonical detail reads from `LOCKER_*` (S3 static
keys or Pod Identity supported). When `LOCKER_BUCKET` is configured, upstream
requires `PIPELINE_ORG_FROM_PREFIX=true`. For the inline test/pilot assembly,
`PIPELINE_KEY_PREFIX` is the bare `INGEST_KEY_ROOT` (`96bulls`), never an org
suffix. These transport settings still use explicit extraEnv and CA mounts;
the chart requires nonempty literal `LOCKER_BUCKET`, literal
`PIPELINE_ORG_FROM_PREFIX=true` and `PIPELINE_KEY_PREFIX=96bulls` together when
a bucket is supplied. Missing or false flags, org-suffixed roots and valueFrom
references for these layout inputs are refused before a Deployment is rendered.
Bucket literals reject surrounding whitespace. When ingest is enabled too, the
reader bucket must equal `ingestEdge.locker.bucket`.
Credential settings require Secret key references. This auth-mode change adds
no object-store configuration or native image acceptance. See the
[native composition contract](self-hosted-native-ingest.md).

A dormant service returns HTTP 200 with `enabled:false`. The readiness exec
checks `ok:true` and `enabled:true` using plain JavaScript in the selected
runtime. Liveness checks the HTTP process only. These probes do not establish
backend data availability; the full authenticated session-read proof is still
required.

The Service is ClusterIP on port 80, targeting the configured container port
(default 8080, allowed range 1024–65535 for the non-root container). The shared
Deployment/Service name must be a letter-first DNS-1035 label. The container
port restriction does not change the public origin port contract. The native
profiles (`values-eks.yaml`, `values-gcp.yaml`) point relay-control's native
backend at this Service (`services.sessionReadApiUrl`); see
[self-hosted-no-relayauth.md](self-hosted-no-relayauth.md). Uploads go to the
ingest edge, not the read service.

Runtime blockers remain: qualified combined reader/writer image and schema,
native PostgreSQL TLS and canonical-object binding proof, and authenticated
upload-to-readback acceptance. Source support alone does not close them. See the base
[kind contract review](../ci/agent-relay/kind/read-api-contract.md). The kind core
and addon profiles leave readApi disabled; their existing running fixture is
untouched by this preparation.

The `ci/read-api-values.yaml` file uses an intentionally fake image identity for
render/schema tests. Never install it. No compatible published read API image
or runtime enablement is claimed by these checks.

Historical validation of the initial chart preparation: eleven focused render/admission/schema
and executable probe checks pass. Both kind profiles render no read API workload.
The affected chart static checks, existing profile matrix, registry/regression
checks and normalized default-render goldens also pass. This work did not run
kubectl, install the component, change a namespace policy or touch the existing
kind fixture. The fake image appears only in the explicitly render-only fixture.

After composing the reviewed PR79 base, all 60 base offline checks also pass
in this worktree, including its thirteen profile/schema/trust checks. Together
with the eleven read API checks, this is 71 offline checks; it is not runtime
acceptance of the new service.

Control [#27](https://github.com/AgentWorkforce/relay-control/pull/27), reviewed
at `f879eedc`, is stacked on #20. It uses the existing `RELAYHISTORY_URL` and
`RELAYHISTORY_PUBLIC_URL`, forwards caller tokens with RelayAuth unset, passes
unsupported reads through as 501, and refuses `mode=sync` when the reader grants
only `rth:read`. The replacement upload/auth contract must therefore be proved
separately; no successful upload can be inferred from a read-only login. Pipeline
[#316](https://github.com/AgentWorkforce/relayhistory-pipeline/pull/316) provides
a default-off signing edge but its local upstream/runtime contract still needs
owner confirmation. No URL is repointed by this PR.

`relay-control.services.relayauthEnabled` stays true by default for published
legacy control images. With a compatible #20/#27 image, false omits both the
legacy URL and API-key-file environment variables and the unused legacy key from
the API Secret projection. It does not toggle the RelayAuth component or change
any verifier. The temporary issuer may still serve other consumers. Introspection
URL/Secret/audience configuration uses the existing API extraEnv support; it must
match the read service. Both modes are render-tested, with legacy reintroduction
through extraEnv rejected when the legacy client is disabled. Neither mode is
changed in the live kind fixture.
