# Agent Relay 2026.12.13

Chart `agent-relay` 0.7.163 (`sessions-pipeline` 0.8.102, `relay-control` chart
0.4.43, `relay-webapp` chart 0.2.12, `relaygate` 0.1.23, `relayflows` 0.2.5).
Tag `agent-relay-2026.12.13`.

| Component | Image | Source |
| --- | --- | --- |
| relay-control | `sha256:24b17517d3cb…` (0.5.79) | relay-control `8aa5019b` |
| relay-webapp | `sha256:de2bab119476…` | relay-web `ddf0c2b2` |
| sessions-pipeline | `sha256:de41e3197abb…` | relayhistory-pipeline `ccb0f38f` (main) |

The full digests are in
[`releases/agent-relay-2026.12.13/pins.json`](../../releases/agent-relay-2026.12.13/pins.json).

relay-control moves from 0.5.49 (`0de8e2c8`) to 0.5.79 (`8aa5019b`), with
forward-only migrations `0112` to `0167`. relay-webapp moves from relay-web
`00d5db54` to `ddf0c2b2` (23 commits). The chart moves from 0.7.135 to
0.7.163. The sections below itemize relay-control to 0.5.62, relay-web to
`7491cff5` and the chart to 0.7.151; the later changes are listed under Known
gaps. sessions-pipeline moves from `36d1e3d4` (the cut-1 release branch) to
relayhistory-pipeline main `ccb0f38f`, which carries cut-1 as merged into main
and five new forward-only migrations; agent-relay 0.7.163 pins it in the
customer profiles and qualifies it for the fence-aware workers.

## What changed since 2026.12.12

### Relayflows

- relay-control serves the Relayflows worker protocol; `cloudWorker` mode
  works against the suite's own control plane (#806,
  [guide](../self-hosted-relayflows.md)).
- Operator commands in the relay-control image, with no workspace user's
  session (relay-control #548, #556):
  - `agent-relay-selfhost-worker-enrollment create|list|revoke|workspaces`
    mints a worker enrollment token and pipes it straight into a Secret.
  - `agent-relay-selfhost-flows run|runs|status|cancel|workers|flows` starts
    and inspects runs, for a first end-to-end check.
- The `values-gcp.yaml` relayflows comment no longer says the worker
  endpoints are missing or suggests a plain-HTTP in-cluster `cloudUrl`, and
  the guide's enrollment command creates the Secret only after minting
  succeeds (#807, #812).

### relay-control (0.5.49 → 0.5.62)

- **Owner inbox:** human-only confirmations, approval alerts at every
  severity, iOS sign-in, workspace agent identities can ask their owner
  questions, and the task ledger, lineage, events, auto-resolve and
  escalations.
- **Relay Tasks** and task-bound agent launches for Desktop and MCP.
- **Sessions:** members delete their own sessions through the pipeline's
  owner-only erase; share a session with one directory group; team-scoped
  session audiences from synced directory groups; Relay Share links with a
  short preview for people without an account; dashboard date and project
  filters fixed against the session reader; a default audience at session
  creation, behind flags that are off by default (#557).
- **Organizations:** a limited `guest` role; received shares move once when
  someone becomes a guest.
- **Relay Connect** host and browser-hosted rooms, limited to one guest with
  bounded saved history.
- **Agents and MCP:** agent wake webhooks for agents on suspended hosts;
  Desktop device proof and browser host consent; scoped Codex and Claude
  Desktop workers; token-scoped inbox SSE through MCP discovery; signed MCP
  callback challenges; scoped assistant requests for Dot and Grok Bot.
- **Delegation:** on by default for new workspaces; the push delegation
  class; environment-scoped self-redeem.
- **Identity:** AWS login aligned; Microsoft scoped to the app host.

### Sessions pipeline (`36d1e3d4` → `ccb0f38f`)

The services image moves from the cut-1 release branch
(`release/schema-cut1-36d1e3d4`) to a main build: `ccb0f38f`, publish run
`51182286600`, with a Sigstore release receipt. It is the image staging runs.
Main carries cut-1 through `ea866c35`, so everything 2026.12.12 shipped for
session delete is still there. Everything new below is off by default.

- **Operator erase on installs that have already erased** (migration
  `20261222010000`). On an install with summary or status worker history
  (bob-costas or referee ran), the worker transition can now be selected
  while erase receipts exist. In the same transaction it reclassifies every
  `zero_worker` receipt that is in progress or failed as `legacy_unverified`.
  Those receipts end at most `erased_unverified`, never `completed`. Before
  this, an install that had ever erased could not select the transition, so
  it could not erase again. A `zero_worker` receipt now completes only when
  the install still has no worker history at completion.
- **Member own-session delete** (migration `20261211001000`): the ingest
  side of the owner-only erase. It is behind
  `sessions-pipeline.operatorSessionErase.api.ownerEnabled`, which needs
  `api.enabled`. With it on, Control reports `session_delete_own` and the
  dashboard's Delete action appears. 2026.12.12's image did not have it.
- **Share check** (migration `20261216060000`): the read API can answer
  whether the caller may share a session by link. It adds one read-only
  function. Its routes are off, and the chart does not set them.
- **Direct-to-S3 erase:** scoped S3 erase stages and the S3 erase fence
  (`SESSION_ERASE_STAGES=scoped`, `INGEST_S3_ERASE_FENCE=on`). An install on
  the S3 upload ledger can then erase while keeping async admission and
  Control's upload grants. The chart exposes them as
  `sessions-pipeline.operatorSessionErase.stages: scoped` and
  `sessions-pipeline.ingestEdge.s3EraseFence: true` (#840).
- **Self-host indexer:** search lanes by session size
  (`CONSUMER_SEARCH_LANES`), lag-safe certification
  (`SEARCH_INDEX_LAG_CERTIFY`), lagging sessions served as complete
  (`READ_API_LAGGING_AS_COMPLETE`) and a configurable index-backed read
  deadline (`READ_API_SEARCH_TIMEOUT_MS`). The chart renders none of them;
  set them only through `extraEnv`, on support's advice.
- **Live session stream:** `GET /v1/sessions/:id/live`, a server-sent event
  stream, is on for the workspaces in `READ_API_DIRECTORY_WORKSPACES`.
  Ingest sends the indexer a Postgres `NOTIFY` hint as each upload is stored.
- **"New sessions only" capture policy, under `enforce`:** each session is
  judged on its own. A session that started before the policy is
  acknowledged and not stored, where the batch used to be refused with 422.
  A session whose start is not known yet is held for up to
  `RELAYHISTORY_SELFHOST_CAPTURE_POLICY_HOLD_HOURS` (default 72). For direct
  uploads, the consumer asks relay-control for the policy; this release's
  relay-control (`8aa5019b`) has that route. `report`, the default, is unchanged.
- Migrations `20261208011000` and `20261208012000` add the hosted work-group
  evidence catch-up functions. Their producer stays off.

### Dashboard (relay-web `00d5db54` → `7491cff5`)

- **Sign-in:** signed-out visitors go to relay-control's `/login`, which
  offers every configured method, invite redemption and the forced password
  change. `#/sign-in` links hand over to it; the in-app sign-in card is
  removed. The chart already routes `/login` to relay-control (#235).
- **Sharing:** share one session by link and read sessions shared with you;
  choose whether a link shows a short preview before sign-in; share with a
  directory group by its display name (#220, #230, #213).
- **Relay Connect:** pages to create, read along and end Connect chats, one
  agent code at a time, and the host can remove the guest (#228, #231, #232).
- **Settings:** the `guest` organization role (#225).
- **Sessions:** retry an empty event history when recorded turns are missing,
  and clearer empty results and labels (#215, #226). Delete own session
  (#206) shows only when Control reports `session_delete_own`, which it does
  when the sessions pipeline advertises owner-only erase.
- **Public `/downloads`:** a signed-out page listing Desktop builds (#235,
  #236). It reads relay-control's site-downloads feed, which 0.5.62 does not
  have yet, so it shows "Desktop downloads aren't available yet."; signed-in
  users still get the workspace downloads card.

### Chart (0.7.135 → 0.7.151)

- Public session share links route to Control (#788). The Share transcript
  reader is staged default-off (#789), with a read-scope cap (#800).
- Relaygate 0.1.19: optional session access writer secrets for the
  recovery and defaults writers, unset by default (#811); Share transcript
  routes (#797), opt-in ingress isolation
  for private adoption on direct reads (#804), first-claim reader
  credentials (#803), and gated History work-group reads through relaygate
  (#793). Relaygate stays opt-in.
- `relay-webapp.runtime.approvalsViewEnabled` (default `false`) exposes the
  dashboard approvals inbox (#808).
- Optional extra-edge `dashboardAliases` with `additionalCertificateArns`
  on the same Ingress and ALB (#809).
- The Skip chat provider key and the optional delegation signing key reach
  only the Control API (#790, #782).
- Dashboard mounts survive under public routes (#794); re-key lock
  transitions are serialized (#792).
- The Access probe accepts Cloudflare Access's 403 block page (#773).
- First-party install tooling moves to BUSL-1.1 (#781).

## Upgrade

1. **Back up the Control database first.** relay-control applies migrations
   `0112` to `0167` on start, forward only. A Helm rollback leaves them
   applied; running 0.5.49 again needs the backup restored.
2. Mirror the relay-control, relay-webapp and sessions-pipeline digests from
   [`pins.json`](../../releases/agent-relay-2026.12.13/pins.json) into your
   registry if you pin a mirror. **Back up the Sessions (HoopDb) database too**:
   the migrate Job applies five new Sessions migrations, forward only (see
   below).
3. Upgrade with the recipe's `update.sh 2026.12.13` (its kit is unchanged
   from 2026.12.12), or with `helm upgrade` and the release's image overlay
   after your profile:
   `-f values-<platform>.yaml -f releases/agent-relay-2026.12.13/values.yaml`
   (then your own values). The `values-gcp.yaml`, `values-eks.yaml` and
   `values-eks-rds-native.yaml` profiles still pin the 2026.12.12
   relay-control and relay-webapp images, so a profile alone keeps the old
   ones. If you mirror, point the overlay's repositories at your mirror.

Migration notes:

- Migrations `0112` to `0145`: all 28 add tables, columns, indexes or triggers, or widen a check
  (`0127`, adding `guest`). New constraints on existing tables (`0114`,
  `0117`, `0118`, `0121`) cover new columns that existing rows satisfy.
- `0133` makes one data change: it revokes relay-node tokens that a member
  minted for themselves and whose creator has already left the organization
  or become a guest, with an `api_token.revoke` audit row for each.

### Sessions pipeline

The chart's migrate Job (`worker.migrations.enabled`, the default) applies
these during the upgrade. The flags that use them can stay off. The Job is
not a Helm hook, and the chart does not hold the runtime Deployments until
it finishes: the ingest edge's `Recreate` strategy does not order schema
changes either. Treat it as an operator barrier. Watch the migrate Job
complete, and confirm the ingest edge and read API come up Ready on the new
image, before you turn on any feature that needs these migrations. Installs
with operator erase enabled follow step 5 of
[operator-session-erase-upgrade.md](../operator-session-erase-upgrade.md):
finish the migrations before rolling the runtime replicas.

| Migration | What it does |
| --- | --- |
| `20261208011000` | Hosted work-group evidence catch-up: one bounded function and a new single-row cursor table. Changes no existing row. |
| `20261208012000` | Runtime wrapper and an owner-only heartbeat row for that catch-up. Adds a function and a table. |
| `20261211001000` | Owner-only session erase: the ownership proof, the owner binding table and the owner entry into the unchanged operator erase. Adds functions and one table; replaces nothing. |
| `20261216060000` | Share check: one read-only function. No table, and no change to an existing object. |
| `20261222010000` | Operator erase worker transition for an install with receipts, as described above. Replaces the transition and completion functions and adds two nullable count columns to `sessions.operator_erase_install_mode`. Applying it changes no rows; receipts are reclassified only when the worker transition is selected. |

Installs that turn the migrate Job off, such as native-consumer installs
that run migrations with their own driver, must apply all five with that
driver before rolling the new image. The image's role bootstraps
(`/app/supabase/bootstrap/*_roles.sql`) are unchanged since `36d1e3d4`, so no
bootstrap re-run is needed. A database that last ran an image older than
`efdd4bb2` still needs the steps in the profile comments (the
`bulls96_legacy_export_privacy` role and the migration `058000` indexes).

Capacity and proxies:

- The search indexer (pipeline consumer) now opens up to 12 pooled Postgres
  connections, up from 4, plus one held for `LISTEN`. Budget 13 connections
  per indexer replica. `LISTEN` needs a direct or session-mode connection.
  Behind a transaction-mode pooler the hints are lost, and new sessions
  show up at the next scan instead.
- Do not buffer `GET /v1/sessions/:id/live` in a proxy you run in front of
  the read API. It is a server-sent event stream.
- Ingest creates `<keyRoot>/.live/v1/hint-key.json` in the Locker bucket,
  and the indexer reads it. Ingest needs read and create on that object, and
  the indexer needs read. Without access, the hints stop with a warning and
  the scan still indexes everything.

**Values edits.** None for an install on the chart defaults or the shipped
profiles from 2026.12.10 or 2026.12.12. Check these:

- **Fence-aware workers** (`global.operatorSessionErase.fenceEnforced` with
  `worker.components.<name>.eraseFence.enforced`): the ingest edge and every
  fenced worker must run the new image, and
  `global.operatorSessionErase.fenceCapableWorkerDigests` must list it. The
  chart default (agent-relay 0.7.163) lists
  `ghcr.io/agentworkforce/sessions-pipeline@sha256:de41e3197abbdd86122349ca650ccfe7a9afa16077371505effcf403ed1a9b78`.
  If your values override the list, or you mirror the image, replace the
  `10848c5e` entry with your rendered reference for this digest. Otherwise
  the render fails.
- **Pinned services image:** if your values pin `10848c5e` for the worker,
  alleyoop, ingest edge, read API, search indexer, native consumer or the
  SQL Jobs, apply the release overlay after them or update those pins.
  `update.sh` moves pins it recognizes but never edits
  `fenceCapableWorkerDigests`.
- **Native session briefs** (`sessions-pipeline.worker.nativeBrief.enabled`):
  the site values carry their own `worker.nativeBrief.image`, and the
  release overlay does not set it. The chart refuses a brief image that
  differs from the migrate Job's image or from any active sibling worker's
  image. So set `worker.nativeBrief.image.repository` and `.digest` to the
  same services image (`de41e319`, or your mirror of it) in the same
  upgrade, after the overlay.
- **Install with erase receipts and worker history:** if erase admission
  refuses with RH013 ("select the worker transition first"), select the
  transition with `supabase/operations/operator_erase_select_worker_transition.sql`
  from the image, after `20261222010000` is applied. It is one-way and
  needs the install owner's approval. See
  relayhistory-pipeline `docs/operator-session-erase-selfhost-eraser.md`.

**Operator session erase settings.** All default off; a default render is
unchanged. The full procedure, with bucket preparation, IAM and rollback, is
[operator-session-erase-upgrade.md](../operator-session-erase-upgrade.md):

- the fence: `global.operatorSessionErase.fenceEnforced`, plus
  `workerTransition.enabled`, `unverifiedOutcome.enabled`,
  `compatibleReceiptReaders` and each worker's `eraseFence.enforced` when
  the fence-aware workers keep running;
- byte deletion: `sessions-pipeline.operatorSessionErase.bytes.enabled`, with
  the eraser identity as a dedicated S3 Secret or the EKS Pod Identity role
  (`bytes.s3Credentials.mode: role`, `bytes.aws.roleArn`), and the
  PostgreSQL search or OpenSearch eraser credentials;
- the API: `sessions-pipeline.operatorSessionErase.api.enabled` with
  `relay-control.sessionErasureApi.enabled`, the same Secret on both sides,
  and `api.ownerEnabled` for member own-session delete;
- the direct-to-S3 path: `operatorSessionErase.stages: scoped` with
  `ingestEdge.s3EraseFence: true`, all enabled in one upgrade;
- the Locker bucket: versioning on, MFA delete off, no expiring lifecycle
  rule under the key root (apart from the inbox rule on the direct-to-S3
  path), and SSE-S3 rather than `aws:kms` with the fence-aware workers.
  Helm cannot see these; the operator preflight checks them.

Upgrading from 2026.12.11 or earlier also needs the steps in
[2026.12.12](agent-relay-2026.12.12.md).

## Verification

- relay-control 0.5.62's CI passed on its source commit `bb40dd23` (typecheck and
  tests, PostgreSQL suites, the import verifier and owner-inbox parity). CI for
  the pinned 0.5.79 (`8aa5019b`) is not recorded here.
- The operator enrollment flow was proven live on a customer install running
  2026.12.12: a token minted in the relay-control pod registered a
  `cloudWorker`, which is online.

## Not verified

- No replica or customer install has run relay-control 0.5.79, relay-webapp
  `de2bab11` or chart 0.7.163 yet; this release was not upgrade-tested on the verification
  replica.
- The Control migrations (`0112` to `0167`) have not been applied to a copy of a production Control
  database.
- `agent-relay-selfhost-flows` has not run against a live worker: the first
  install to take this release runs the end-to-end check.
- sessions-pipeline `de41e319` runs on staging's read API. No self-hosted
  replica or customer install has run it yet. Its five migrations have not
  been applied to a copy of a self-hosted Sessions database, and the
  reclassification in `20261222010000` has not been run on an install that
  has erase receipts.

## Known gaps

- Not itemized yet: relay-control 0.5.62 → 0.5.79 (`bb40dd23` → `8aa5019b`,
  including migrations `0146` to `0167`), relay-web `7491cff5` → `ddf0c2b2`,
  and chart 0.7.152 to 0.7.162. The migration notes above cover `0112` to
  `0145` only.

- The exact-head acceptance gate was not run: the `infra-acceptance-arlap`
  runner group is not provisioned, as for 2026.11.23 through 2026.12.12.
- The full customer-release approval evidence
  (`self-hosted/customer-release-evidence.json`) is incomplete, as for
  earlier releases.
