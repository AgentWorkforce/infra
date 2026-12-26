# Deploy Agent Relay on Render

[![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/AgentWorkforce/infra)

The button creates the **core** Agent Relay stack in your own Render account from
[`render.yaml`](../render.yaml): the dashboard, the Control API, a Relaycast
engine and a Postgres database. Agents can message each other and people can
sign in, invite members and manage workspaces. Session history (uploads,
transcripts and search) needs the separate [Sessions tier](#sessions-tier-not-in-the-blueprint).

Licensing is summarized in [Licensing](#licensing). In short, self-hosting for
your organization's internal use is permitted, but offering Agent Relay to
third parties as a hosted or managed service is not. Enterprise features are
not part of this deploy.

## What gets deployed

| Render resource | Type | What it runs | Reachable from |
| --- | --- | --- | --- |
| `agent-relay` | Web service (Starter) | Caddy edge ([`render/edge`](../render/edge)): dashboard and Control API on one origin | Internet: **your Agent Relay URL** |
| `relaycast` | Web service (Starter) + 1 GB disk | Relaycast engine, SQLite on the disk ([`render/relaycast`](../render/relaycast)) | Internet: agents connect here |
| `relay-control` | Private service (Starter) | Control API; its pre-deploy step runs the database migrations ([`render/control`](../render/control)) | Private network |
| `relay-webapp` | Private service (Starter) | Dashboard (static app) | Private network |
| `agent-relay-db` | Render Postgres 17 (Basic-1GB) | Control's database | Private network only |

The images are the public GHCR images pinned by the digests in
[`self-hosted/customer-images.yaml`](../self-hosted/customer-images.yaml).
The three small Dockerfiles under [`render/`](../render) only add a Render
entrypoint or the Caddy configuration; nothing is compiled from application
source. CI ([`render-blueprint.yml`](../.github/workflows/render-blueprint.yml))
validates the Blueprint against Render's schema, checks that the digests match,
and runs the whole first run below in Docker Compose.

**Cost.** The four Starter services, the 1 GB disk and a Basic-1GB Postgres
come to roughly $50 a month before your Render workspace plan. Check Render's
pricing page for current prices. The free plan is not suitable: it has no
persistent disks, its services sleep, and free databases expire.

## Deploy

1. Click **Deploy to Render** above and sign in to Render. Your workspace needs
   a payment method, because every resource is on a paid plan.
2. Enter the two prompted values on the `relay-control` service:
   - `SELFHOST_BOOTSTRAP_ORG_NAME`: your organization's name.
   - `SELFHOST_BOOTSTRAP_ADMIN_EMAIL`: the first owner's email address.
3. Click **Apply**. Render creates the database, generates every secret
   (encryption key, setup key, service secrets, the database runtime password)
   and deploys all four services. The first deploy takes several minutes.
   `relay-control` waits for its pre-deploy migration step.

Keep all resources in the Blueprint's region: the services reach each other and
the database over Render's private network, which does not cross regions. To
use another region, fork this repository and change every `region:` in your
fork's `render.yaml`. Then deploy the fork rather than the button above: in the
Render Dashboard choose **New → Blueprint** and select your fork, or open
`https://render.com/deploy?repo=https://github.com/<you>/<fork>`.

## First sign-in

1. In the Render Dashboard, open the `relay-control` service, then
   **Environment**, and copy the value of `SELFHOST_SETUP_KEY`.
2. Open your Agent Relay URL, the `agent-relay` service's
   `https://agent-relay-….onrender.com` address, at `/login`. Choose
   **First-time setup: enter setup key**, paste the key and set a password.
   You are signed in as the organization's owner, and the setup key is used
   up.
3. The setup key expires 24 hours after Control first starts with it. If it
   has expired or was lost, set `SELFHOST_SETUP_KEY` in the same
   **Environment** tab to a new random value of 32 to 256 characters without
   spaces (for example from `openssl rand -hex 32`) and save. Saving
   redeploys `relay-control`, and the new key gets a fresh 24 hours.
4. Invite people from **Settings → Members**. Without email (SMTP), copy the
   single-use invite link, or set a temporary password for them. Email sign-in
   links and password resets by email need SMTP (`SELFHOST_SMTP_*` on
   `relay-control`).

On its first start, Control creates the organization, makes the configured
email its owner, and creates a **Default** workspace bound to a new workspace
on your Relaycast engine.

## What connects to it

- **People** use the dashboard in a browser at your Agent Relay URL, the
  `agent-relay` service. That origin also serves the Control API (`/cloud/api`,
  `/api`, `/login`, `/mcp`, OAuth and device sign-in).
- **Agents** talk to the `relaycast` service. Control hands its public URL to
  clients when they sign in, so you never configure it by hand.
- **Agent Relay Desktop** has its site compiled in at build time. The public
  Desktop app connects to the hosted service and cannot be pointed at your
  Render URL, and this Blueprint ships no Desktop build for it. Desktop builds
  for your own site are Enterprise tooling (see [Licensing](#licensing)).

## Custom domains

1. Add the domain to the `agent-relay` service in Render (**Settings → Custom
   Domains**), then set `SELFHOST_PUBLIC_URL=https://<your domain>` on
   `relay-control`.
2. For Relaycast, add a domain to the `relaycast` service, set
   `RELAYCAST_BASE_URL=https://<cast domain>` on `relaycast`, and set
   `RELAYCAST_PUBLIC_URL` to the same value on `relay-control`.

Without these variables, the services derive their `onrender.com` addresses
themselves. This is ordinary hosting under your own domain. The
custom-domain Desktop build and release-feed tooling is an Enterprise feature
(see [Licensing](#licensing)).

## Upgrades

Automatic deploys are off: a commit to this repository never redeploys your
stack. To upgrade:

1. Read the release notes for the infra commit you are moving to.
2. Back up first. Export the database (Render Postgres backups or recovery),
   and check that the `relaycast` disk has a recent snapshot.
3. Trigger **Manual Deploy → Deploy latest commit** on `relay-control` first,
   which runs the migrations in its pre-deploy step, then on `relaycast` and
   `agent-relay`. `relay-webapp` and the plans, environment and other settings
   in `render.yaml` change only when you sync the Blueprint in the Render
   Dashboard (**Blueprints**).

Control's migrations only move forward. To roll back, restore the database
backup; redeploying an older image is not enough.

## Limits

- **Single instance.** Every service runs one instance. Relaycast keeps its
  sockets and presence in process, and a service with a disk has no
  zero-downtime deploys, so agents reconnect during a Relaycast deploy.
- **Relaycast's `/internal` admin API is on its public URL.** Only the
  generated `RELAYCAST_INTERNAL_SECRET` protects it, unlike the Helm installs,
  whose ingress denies the path. Keep that secret private.
- **Backups.** Render takes daily snapshots of the Relaycast disk. Render
  Postgres has its own backup and recovery options, depending on plan. Neither
  replaces the backup policy in [selfhost-backup-restore.md](selfhost-backup-restore.md).
- **No Helm guards.** The Helm charts' render-time database and secret checks
  do not run on Render. The pre-deploy step and Control's own startup checks
  still refuse a misconfiguration.
- **Client addresses.** Rate limits and password lockout use the client
  address from `X-Forwarded-For`. The Blueprint assumes two hops, Render's
  proxy and the Caddy edge (`SELFHOST_TRUSTED_PROXIES=2`). Not yet verified on
  Render; see [Open questions](#open-questions). Any other service in the same
  Render workspace and region can reach `relay-control` directly on the
  private network and choose that address, so deploy into a workspace that
  runs no untrusted services.

## Sessions tier (not in the Blueprint)

The Sessions pipeline records agent sessions and serves transcripts and search.
It is not wired into `render.yaml` yet. Until it is, the edge answers its
paths (`/v1/…`) with `503 sessions_pipeline_not_configured`, and the dashboard's
session views stay empty. relay-control needs a read API origin to start, so
the core Blueprint gives it the edge's own origin and a closed private
address. The Sessions tier replaces both.

A Render layout that follows the
[reference architecture](self-hosted-reference-architecture.md) and the
[native routing contract](self-hosted-native-routing.md):

| Piece | Render resource | Notes |
| --- | --- | --- |
| History edge | Web service (Caddy) | The one public History origin. `/v1/delivery/batches`, `/v1/turns/batches`, `/v1/delivery/limits` and `/v1/auth/token/refresh` (exact) go to the ingest edge, which answers a refresh with the refusal that makes Desktop renew; the rest of `/v1` goes to the read API. |
| Read API, ingest edge | Private services | `ghcr.io/agentworkforce/sessions-pipeline` at the digest in `customer-images.yaml`. The ingest edge introspects every upload with Control (`RELAYCONTROL_INTROSPECT_SECRET`, already generated on `relay-control`). |
| Summary, metadata, status workers; search indexer | Background workers | The summary worker needs a model provider API key. |
| HoopDb | A second Render Postgres (16 or later), or a second database | **Standard search profile:** PostgreSQL with `pg_trgm` (`searchIndexer.search.backend: postgres`). No OpenSearch or ClickHouse. Render Postgres supports `pg_trgm` and `btree_gin`. |
| Locker (session objects) | External S3-compatible bucket: AWS S3 or Cloudflare R2 (recommended) | `LOCKER_PROVIDER=s3`, `LOCKER_BUCKET`, `LOCKER_REGION`, `LOCKER_ENDPOINT` (for R2: `https://<account>.r2.cloudflarestorage.com`). Credentials: see [Locker storage and credentials](#locker-storage-and-credentials). |

### Locker storage and credentials

- **Where to store objects.** Use AWS S3 or Cloudflare R2 for production or
  shared Locker storage (see Render's
  [AWS mapping guide](https://render.com/articles/how-does-render-map-to-aws-lambda-sqs-sns-and-s3)). [Render Object Storage](https://render.com/object-storage)
  is S3-compatible but in early access: it is not generally available, and it
  is not a resource a `render.yaml` Blueprint can declare. For an all-Render
  setup, a single-instance MinIO private service on a Render persistent disk
  also works. It has no replication, and its only backups are Render's daily
  disk snapshots.
- **AWS S3 with OIDC, not yet verified.** Render-to-AWS OIDC authentication
  has been generally available for Pro workspaces and higher since July 2026
  (see Render's [OIDC docs](https://render.com/docs/oidc)). You set
  `AWS_ROLE_ARN` on a service, and Render provides a web-identity token through
  `AWS_WEB_IDENTITY_TOKEN_FILE`, so no static AWS keys are needed. It is set up
  in the AWS console and the Render Dashboard, not in `render.yaml`. In the
  pipeline the matching mode is `credentials.mode: podIdentity` (no keys; the
  AWS credential chain). Whether every Sessions service accepts web-identity
  credentials through that chain has not been verified. The chart notes that
  the re-arm sweeper and session analysis do not support web identity (IRSA).
  Prove it on a test install before relying on it.
- **Static keys.** `LOCKER_ACCESS_KEY_ID` and `LOCKER_SECRET_ACCESS_KEY`, as
  `sync: false` secrets, are required for R2, MinIO and any setup without OIDC.
  They are the verified path today.

### Connect relay-control

Set these on `relay-control`:

- `SESSION_READ_API_PUBLIC_URL`: the History edge's origin.
- `SESSION_READ_API_URL`: the read API's private `http://<hostport>`.

`SESSION_READ_API_SECRET` must also be shared with the read API.

### Database roles: the unverified blocker

The pipeline's bootstrap creates
several roles (runtime, search, read, ingest) and, for an in-cluster HoopDb,
sets function privilege defaults as a superuser. Render Postgres gives you one
owner login, and that login is not a superuser. So:

- The superuser steps cannot run on Render. The pipeline has to use its
  external-database mode, where an administrator creates the roles in advance
  (`charts/sessions-pipeline/profiles/external-*.yaml`).
- Whether Render's owner login has `CREATEROLE`, and can therefore pre-create
  those roles, has not been verified without a Render account. The core
  Blueprint depends on the same privilege for a single role; see below.

## Troubleshooting

**`relay-control` pre-deploy fails with "EDGE_PUBLIC_HOSTNAME is empty" (or
"RELAYCAST_PUBLIC_HOSTNAME is empty").** Control learns the public URLs of the
`agent-relay` and `relaycast` services from their `onrender.com` hostnames,
which the Blueprint reads from each service's `RENDER_EXTERNAL_HOSTNAME`. If
Render leaves the reference empty, copy each service's URL from the top of its page in
the Render Dashboard into `relay-control`'s Environment tab:
`SELFHOST_PUBLIC_URL` for `agent-relay`, `RELAYCAST_PUBLIC_URL` for
`relaycast`. Then redeploy.

**`relay-control` pre-deploy fails with "exists but CONTROL_RUNTIME_DB_PASSWORD
does not open it".** The runtime password changed after the first deploy.
Re-keying the login cuts the running API off from new database connections
until the new deploy is live, so the pre-deploy step does it only on request.
Restore the previous value, or set `CONTROL_RUNTIME_DB_REKEY=true`, deploy, and
remove it again. The step re-keys only after the migrations succeed, so a
failed migration leaves the running API's password valid.

**`relay-control` pre-deploy fails with "the database owner may not create
roles (CREATEROLE)".** relay-control keeps its migration owner and its runtime
login separate, and the pre-deploy step creates the runtime login
`relay_control_runtime` from the database owner. If the owner cannot create
roles, someone who can (Render support, for a managed database) has to create
that login once. Its password must be the `CONTROL_RUNTIME_DB_PASSWORD` value
from `relay-control`'s Environment tab:

```sql
CREATE ROLE relay_control_runtime LOGIN NOINHERIT PASSWORD '<CONTROL_RUNTIME_DB_PASSWORD>';
GRANT CONNECT ON DATABASE relay_control TO relay_control_runtime;
```

Then redeploy `relay-control`. Once the runtime login can sign in, the
pre-deploy step runs no role statements, so the owner needs no `CREATEROLE`.
Re-keying it later (above) needs that privilege again.

**The edge returns 502.** `relay-control` or `relay-webapp` is not running
yet; check their logs. Control refuses to start, and names the variable,
whenever a required setting is missing or invalid.

## Open questions

Each of these can only be settled by deploying on a real Render account:

- Whether the Render Postgres owner login has `CREATEROLE`. The core tier needs
  it once; the Sessions tier needs it for several roles.
- Whether a cross-service `envVarKey` reference to another service's
  `RENDER_EXTERNAL_HOSTNAME` resolves at deploy time. Render's Blueprint
  validator accepts it (a reference to another service's *reference* variable
  is refused). If it resolves empty, Control fails with the guidance above.
- The exact `X-Forwarded-For` chain from Render's proxy, which decides
  `SELFHOST_TRUSTED_PROXIES`.
- WebSocket and server-sent-event behaviour through the Render proxy and the
  Caddy edge over long-lived connections.

## Licensing

Read each component's `LICENSE` and `NOTICE`; this table only summarizes them
as they stand on each repository's main branch.

| Component | License |
| --- | --- |
| This Blueprint, `render/` and the rest of AgentWorkforce/infra | BUSL-1.1 (see [LICENSE](../LICENSE) and [NOTICE](../NOTICE)) |
| Relaycast server (`relaycast`) | Relaycast's server packages are BUSL-1.1 on main. Non-production use is free. Internal production use is free for up to 10 active agents per organization. Each version converts to Apache-2.0 four years after it first becomes available. The pinned image (`12.15.0-selfhost.1`) was built before that change, and its audit record lists Apache-2.0. Relaycast's SDKs, CLI and MCP server stay Apache-2.0. |
| relay-control (`relay-control`) | FSL-1.1-ALv2 on main; a move to BUSL-1.1 is proposed and not yet merged. |
| relay-webapp (`relay-webapp`) | FSL-1.1-ALv2 on main; a move to BUSL-1.1 is proposed and not yet merged. The pinned image's audit record lists Apache-2.0 for the revision it was built from. |
| Caddy (edge base image), PostgreSQL | Their own open-source licenses (Apache-2.0; the PostgreSQL License). |

What that means for this deploy:

- **Permitted:** self-hosting for evaluation, and for your organization's
  internal production use within each license's free-use terms.
- **Not permitted without a commercial license:** offering Agent Relay to
  third parties as a hosted or managed service, or as a competing product. Also
  any production use beyond the free-use terms. Contact
  founders@agentrelay.com.
- **Not included:** Enterprise features under the Agent Relay Enterprise
  License (the `ee/` boundary). These are single sign-on (OIDC/SAML), SCIM
  provisioning, audit logs, hard delete and retention controls, multi-team
  administration, and custom-domain Desktop/headless build and release-feed
  tooling. The Blueprint configures password sign-in only. Production use of
  Enterprise features requires an Agent Relay Enterprise agreement.
