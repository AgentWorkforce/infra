# relay-control

Supply both `image.repository` and `image.digest` explicitly for the same
verified publication; a chart rename does not republish an old digest.

Public chart names and existing-release compatibility: [Control/Webapp rename](https://github.com/AgentWorkforce/infra/blob/main/docs/control-webapp-chart-rename.md).

Optional native session reads and scoped DNS mapping:
[single-origin native History routing](https://github.com/AgentWorkforce/infra/blob/main/docs/self-hosted-native-routing.md).

Runs the separately built self-host Control image. Select the verified image's
matching server and migration entrypoints; the chart does not package the full
Cloud/Next application.

`image.digest` and `existingSecret` are mandatory. The Secret keys are listed
in `values.yaml`; all values are mounted as files. The migration Job projects
only `database-migrations-url`; the API pod cannot read that key. The chart
never creates a Secret or renders credentials. Set `database.runtimeRole` to
the non-secret PostgreSQL role used by `database-url`; after migrations, the
owner grants that role runtime access only to the Control application tables.

The image must contain the compiled `relay-control` package. The server runs
`node node_modules/relay-control/dist/server.js`; migrations run
`node node_modules/relay-control/dist/migrate-cli.js`. To pin an older image
built before the rename, set `server.args` and `migrations.args` to its
`node_modules/@cloud/selfhost-api/dist/` paths.

The default image is `ghcr.io/agentworkforce/relay-control` 0.5.49-include-stale (source 0de8e2c, migrations through 0113; not the plain 0.5.49 tag). It sends `include_stale=1` on agent roster reads, which relaycast otherwise refuses with 400 "Invalid agent list query", breaking agent-to-agent messaging. Upgrading to it applies forward-only migrations, so back up the Control database first. On a gate-only relaygate, any upgrade to it from a release before 0.5.36 needs a hosted rule first: see [Hosted MCP participants](https://github.com/AgentWorkforce/infra/blob/main/docs/self-hosted-relaygate.md#hosted-mcp-participants). The session
read handoff and MCP reads (`services.sessionReadApi*`,
`secretKeys.sessionReadApiSecret`) need 0.5.1 or later, which this pin
satisfies; they still stay off by default. `secretKeys.introspectSecret` and
`introspection.audiences` wire token introspection.
`services.relayhistoryBackend=native` (default `legacy`) is the install without
RelayAuth and standalone RelayHistory: uploads go to the pipeline ingest edge and
reads through the read API, both at `services.sessionReadApiPublicUrl`. It requires
`services.relayauthEnabled=false`, the session read handoff and
`secretKeys.introspectSecret`, and an image with the Control native backend. See
[docs/self-hosted-no-relayauth.md](https://github.com/AgentWorkforce/infra/blob/main/docs/self-hosted-no-relayauth.md).
`services.relaycastUrl` and `services.relayhistoryUrl` are internal origins;
their `*PublicUrl` counterparts must be public HTTPS origins and are returned
to clients or used as the externally stable RelayHistory assertion audience.

Requires Helm 3.10 or newer (templates use `{{ continue }}`).

## relaycontrol runtime settings

The authoritative contract is the requirements registry
(`self-hosted/requirements.yaml`, rendered to
[docs/self-hosted-requirements.md](https://github.com/AgentWorkforce/infra/blob/main/docs/self-hosted-requirements.md));
this table summarizes it. The chart renders the relaycontrol env contract and refuses at render time
whatever the API would refuse at startup:

| Value | Env | Notes |
| --- | --- | --- |
| `encryption.keyId` (required) | `SELFHOST_ENCRYPTION_KEY_ID` | Non-secret id of `secretKeys.encryptionKey`, 1-64 URL-safe characters. |
| `encryption.previousKeyId` + `secretKeys.previousEncryptionKey` | `SELFHOST_ENCRYPTION_PREVIOUS_KEY_ID`, `SELFHOST_ENCRYPTION_PREVIOUS_KEY_FILE` | Key rotation; both or neither, and the id must differ from `keyId`. |
| `secretKeys.internalToken` | `SELFHOST_INTERNAL_TOKEN_FILE` | Optional service bearer for `/internal/v1` (flows env delivery, telemetry issue reports). Never expose `/internal` publicly: when this or `secretKeys.introspectSecret` is set and `ingress.enabled=true`, this chart routes `/internal` to a selector-less deny Service; the agent-relay GKE ingress denies it at the edge. |
| `global.singleHost.host` | `SELFHOST_PUBLIC_URL` | Single-host mode (normally set on the agent-relay umbrella): `publicUrl` is derived as `https://<host>` and must be empty or equal it, and `ingress.enabled` must be `false` because the dashboard host routes `/cloud/api`, `/login` and `/api` here. |
| `dashboardUrl` | `SELFHOST_DASHBOARD_URL` | Where OAuth callback pages and flow `runUrl`s point. Defaults to `publicUrl` + `/` in the API. |
| `bootstrap.orgName`, `bootstrap.adminEmail` (+ optional `adminName`, `workspaceName`) | `SELFHOST_BOOTSTRAP_ORG_NAME`, `SELFHOST_BOOTSTRAP_ADMIN_EMAIL`, `SELFHOST_BOOTSTRAP_ADMIN_NAME`, `SELFHOST_BOOTSTRAP_WORKSPACE_NAME` | First-boot bootstrap (see "Sign-in, bootstrap and invites" below). `orgName` and `adminEmail` are set together; `adminName` and `workspaceName` are optional overrides. Requires `secretKeys.relaycastInternalSecret` and `dashboardUrl` (outside single-host mode). |
| `secretKeys.relaycastInternalSecret` | `RELAYCAST_INTERNAL_SECRET_FILE` | Relaycast's internal admin secret, which is the same Secret key that `relaycast.secretKeys.internalSecret` names. The bootstrap creates the default workspace's Relaycast workspace with it. |
| `auth.oidc.issuer`, `auth.oidc.clientId`, `secretKeys.oidcClientSecret` (+ `allowedDomains`, `displayName`, `scopes`, `redirectUrl`) | `SELFHOST_OIDC_ISSUER`, `SELFHOST_OIDC_CLIENT_ID`, `SELFHOST_OIDC_CLIENT_SECRET_FILE`, `SELFHOST_OIDC_ALLOWED_DOMAINS`, `SELFHOST_OIDC_DISPLAY_NAME`, `SELFHOST_OIDC_SCOPES`, `SELFHOST_OIDC_REDIRECT_URL` | OpenID Connect sign-in (authorization code with PKCE). The issuer must be https. `auth.oidc.allowHttpIssuer=true` (`SELFHOST_OIDC_ALLOW_HTTP_ISSUER`) also accepts http, and is for tests only. Register `<dashboard origin>/login/oidc/callback` with the IdP. |
| `auth.microsoft.clientId`, `secretKeys.microsoftClientSecret` (+ `tenant`, `redirectUrl`) | `SELFHOST_MICROSOFT_CLIENT_ID`, `SELFHOST_MICROSOFT_CLIENT_SECRET_FILE`, `SELFHOST_MICROSOFT_TENANT`, `SELFHOST_MICROSOFT_REDIRECT_URL` | "Continue with Microsoft" for Outlook.com, Hotmail, Live and Entra ID accounts, beside `auth.oidc`. `tenant` is `common` (default), `consumers`, `organizations` or a tenant id. Register `<dashboard origin>/login/microsoft/callback` on the app registration. Tenant accounts need the `xms_edov` optional claim on the app registration. |
| `login.logoUrl`, `global.branding.logo` | `SELFHOST_LOGIN_LOGO_URL` | Customer logo beside the Agent Relay lockup on the sign-in pages (absolute https URL). Empty with `global.branding.logo` set (the logo relay-webapp hosts): `<dashboard origin>/brand/<file>`, where the origin is `https://<global.singleHost.host>` or `dashboardUrl`'s, which must then be https. `login.logoUrl` overrides it. Needs a relay-control image from relaycontrol `7b57625` or later. |
| `login.orgName` | `SELFHOST_LOGIN_ORG_NAME` | Name shown beside that logo. Empty: Control uses `bootstrap.orgName`. `GET /api/v1/auth/login-config` publishes it only while a logo is set, so `org_name` is null without a logo. |
| `auth.emailLink.enabled` | `SELFHOST_EMAIL_LOGIN` | Email sign-in links. Requires `smtp.host`. |
| `auth.autoJoinDomains` | `SELFHOST_AUTO_JOIN_DOMAINS` | Verified emails in these domains join as `member` without an invite. |
| `auth.inviteTtlHours` | `SELFHOST_INVITE_TTL_HOURS` | Invite link lifetime, 1-720 hours. The default is 168. |
| `smtp.host`, `smtp.port`, `smtp.security`, `smtp.username`, `smtp.from`, `secretKeys.smtpPassword` | `SELFHOST_SMTP_HOST`, `SELFHOST_SMTP_PORT`, `SELFHOST_SMTP_SECURITY`, `SELFHOST_SMTP_USERNAME`, `SELFHOST_EMAIL_FROM`, `SELFHOST_SMTP_PASSWORD_FILE` | SMTP for invite emails and sign-in links. `from` (and `dashboardUrl` outside single-host mode) is required with `host`. `username` and `secretKeys.smtpPassword` must be set together. |
| `secretKeys.passwordPepper` | `SELFHOST_PASSWORD_PEPPER_FILE` | Optional password pepper file, one `v<version>:<secret>` line per pepper. An init container copies it into a memory-backed `emptyDir` at mode 0600, because the API refuses a file it does not own or that other users can read. Keep the value safe: peppered passwords stop verifying without it. |
| `integrations.<provider>.existingSecret` (+ `clientIdKey`, `clientSecretKey`, `scopes`) | `SELFHOST_OAUTH_<PROVIDER>_CLIENT_ID`, `SELFHOST_OAUTH_<PROVIDER>_CLIENT_SECRET_FILE`, `SELFHOST_OAUTH_<PROVIDER>_SCOPES` | The customer's own OAuth app per integration (operator configuration; users connect just in time from the CLI, flow onboarding and flow creation, with no settings page). `<PROVIDER>` is the provider id upper-cased with `-` mapped to `_` (`google-mail` → `GOOGLE_MAIL`). Client ID and secret come from the named Secret (keys default to `client-id` and `client-secret`, and must differ); the secret is mounted as a file. Inline `clientId`/`clientSecret` fields are refused. Render-time rules: provider ids are 1-40 lowercase letters, digits and inner `-` (alphanumeric at both ends); Secret keys use `A-Z a-z 0-9 . _ -`; an integration reading the main `existingSecret` cannot reuse any `secretKeys.*` key (so the migration credential `database-migrations-url` never reaches it). **Register `<publicUrl>/api/v1/integrations/oauth/callback` as the callback URL in each provider app.** A provider without an entry shows users "Your administrator needs to configure the <Provider> app". |
| `flows.storage`, `flows.gcsBucket`, `flows.gcsPrefix` | `SELFHOST_FLOWS_STORAGE`, `SELFHOST_FLOWS_GCS_BUCKET`, `SELFHOST_FLOWS_GCS_PREFIX` | `postgres` (default) or `gcs` (Workload Identity; bucket required). |
| `flows.workerRelaycastUrl` | `SELFHOST_FLOWS_WORKER_RELAYCAST_URL` | Optional Relaycast origin handed to workers. |
| `flows.queuePingMs` | `SELFHOST_FLOWS_QUEUE_PING_MS` | SSE keepalive, 1000-120000 ms; keep it below proxy timeouts. |
| `telemetry.level` | `SELFHOST_TELEMETRY_LEVEL` | `errors` (chart default: scrubbed error metadata and health only, never content), `full` (adds usage counts) or `off` (disabled). The level takes effect once the install is registered; until `telemetry.installId`, `secretKeys.telemetryInstallKey` and (transport `https`) `telemetry.endpoint` are set, the chart renders `off`, so a default install renders and sends nothing. Setting only some of them fails the render. |
| `telemetry.transport` | `SELFHOST_TELEMETRY_TRANSPORT` | Optional; `https` (default) or `file` (reports stay in the outbox for a signed export). |
| `telemetry.installId`, `secretKeys.telemetryInstallKey` | `SELFHOST_TELEMETRY_INSTALL_ID`, `SELFHOST_TELEMETRY_INSTALL_KEY_FILE` | Issued by Agent Relay when the install is registered. Setting either (or the endpoint) registers the install, and then both are required unless the level is `off`. |
| `telemetry.endpoint` | `SELFHOST_TELEMETRY_ENDPOINT` | Required for a registered install when the level is not `off` and the transport is `https`; optional with `file`. Must be an https URL. No default: the hosted ingest URL comes with the registration. |
| `telemetry.egressTo` | (NetworkPolicy) | Destinations of the telemetry egress rule; empty by default. It must not be empty when the level is not `off`, the transport is `https`, `networkPolicy.enabled=true` and `networkPolicy.allowAllEgress=false`, and is unused otherwise. |
| `telemetry.probes` | `SELFHOST_TELEMETRY_PROBES` | Up to 20 extra health probes; `name` is a string of lowercase letters, digits and dashes (quote numeric names). |
| `telemetry.deployment` | `SELFHOST_TELEMETRY_DEPLOYMENT` | Extra flat deployment-shape keys (at most 32): string, number or boolean values only, version-like strings without `//`; the chart-rendered keys (`chart`, `chartVersion`, `appVersion`, `replicas`, `flowsStorage`, `networkPolicy`, `ingress`) cannot be overridden. |
| `extraEnv` | caller-chosen | Non-secret string values or one supported Kubernetes `valueFrom` source appended to API and migration containers. Default `[]`. Chart-managed names, raw FILE aliases and unset OAuth provider names (including consecutive underscores) are reserved. `valueFrom` requires exactly one of `secretKeyRef`, `configMapKeyRef`, `fieldRef`, or `resourceFieldRef`, with its required fields. Literal values are rejected for names ending at an underscore boundary in `SECRET`, `TOKEN`, `PASSWORD`, `CREDENTIAL`, `DSN`, `API_KEY`, `PRIVATE_KEY`, access-key or database-URL names, or `PGPASSWORD`; this heuristic is not a complete credential classifier. Matching credential names require `secretKeyRef` for every source. `resourceFieldRef.containerName` is refused because the API and migration containers share this list. Operators must use Secret references for credentials, never literals or ConfigMaps. References to the main migration credential are refused. |
| `extraEnv` with `SELFHOST_FEATURES` | `SELFHOST_FEATURES` | Comma list of optional components Control serves: `flows`, `relayfile`, `chief`, `usage`, `launch`, `usage_people`, `events_shim` (prefer the managed `selectedFeatures` value). Unset selects `usage` and `usage_people` on relay-control 0.5.17 and later; an explicit list is exact. Unselected component routes answer 403 `feature_not_enabled`, except `events_shim`, whose paths answer 404. |
| `capturePolicyUploads` | `SELFHOST_CAPTURE_POLICY_UPLOADS` | Capture policy revision check on the direct-upload credentials ask. `null` (default) renders nothing and Control uses `report`: an ask naming no or an older policy revision is logged and answered. `enforce` refuses it 409 `capture_policy_stale`. Any other value fails the render; the name is reserved from `extraEnv`. Applies only when the organization's policy sets a key. Batch uploads are checked by sessions-pipeline `ingestEdge.capturePolicyUploads`; set both together. Its 422 `capture_policy_session_predates_policy` check needs an organization owner to have SAVED `sharing_mode: new` on the Policies page (a `sharing.defaultMode` has no `sharing_mode_since`). An image without the check ignores the variable. |
| `mcpEvents.enabled`, `mcpEvents.pump.enabled`, `secretKeys.mcpProviderEventsToken` | `SELFHOST_MCP_EVENTS`, `SELFHOST_MCP_EVENTS_PUMP`, `SELFHOST_MCP_PROVIDER_EVENTS_TOKEN_FILE` | Hosted MCP Relay message wake-ups for ChatGPT. `false` (default) renders nothing and Control keeps both off. `mcpEvents.enabled=true` renders `SELFHOST_MCP_EVENTS=on`, which exposes the OAuth resource `/cloud/api/v1/mcp/relay-events`; `mcpEvents.pump.enabled=true` adds `SELFHOST_MCP_EVENTS_PUMP=on` (inbox polling and signed webhook delivery) and requires `mcpEvents.enabled`. `secretKeys.mcpProviderEventsToken` names a dedicated key of at least 32 bytes in `existingSecret` for the GitHub/Slack provider publisher (`POST /internal/v1/mcp/events/provider`); it is mounted only into the API pod, only with `mcpEvents.enabled`, and is not needed for the relay-events resource. Non-boolean values, the pump or the key without `mcpEvents.enabled` fail the render; all three names are reserved from `extraEnv`. Needs hosted MCP OAuth (on by default) and an HTTPS `publicUrl`. With the provider key and `ingress.enabled=true`, the chart Ingress denies `/internal`; with your own ingress, deny `/internal` there. Either way the publisher must call the in-cluster Service. Needs a relay-control image built from source `35bb2bf` (relay-control #420) or later, which mounts the relay-events resource and carries migration `0108_chatgpt_events`; the chart default (0.5.49-include-stale) is such a build, and the render refuses the flag on the earlier default 0.5.35. Grok Bot routines do not need these settings: they connect to `/cloud/api/v1/mcp/shared-sessions`. |

Every non-empty `secretKeys.*` value must name a distinct Secret key; the
chart refuses collisions, so the migration credential
(`secretKeys.databaseMigrationsUrl`) is never mounted into the API pod.

The chart adds a TCP 443 egress rule to `telemetry.egressTo` only when all of
these hold: `networkPolicy.enabled=true`, `networkPolicy.allowAllEgress=false`,
the effective level is not `off` (a registered install), and the transport is `https`. With NetworkPolicy
disabled, or with `allowAllEgress=true`, egress is not restricted and no rule
is rendered. The migration Job's NetworkPolicy never gets this rule.

## Repository shepherds and GitHub read access

The default `shepherds: {}` projects nothing. For the umbrella chart, place
these settings under `relay-control`. Use a signed image with repository
shepherd support and its required migrations. The current chart default
predates these capabilities and is refused when bindings are configured.
Verify any other override against the release before deployment. Enable
hosted MCP OAuth and `mcpEvents.enabled` with a public HTTPS URL. Set
`mcpEvents.pump.enabled` for automatic reconciliation and webhook delivery.

```yaml
mcpEvents:
  enabled: true
  pump:
    enabled: true
shepherds:
  bindings: { name: repo-shepherds-v1, key: bindings.json }
  githubApp:
    id: "<decimal app id>"
    installationId: "<decimal installation id>"
    privateKeySecret: { name: shepherd-github-v1, key: private-key.pem }
    allowlist: { name: repo-shepherds-v1, key: allowlist.json }
    optionalReads: []
```

For optional History capture add `shepherds.history.gateSecret` and
`shepherds.history.ingestSecret` together, each with a Secret `name` and
`key`. These two distinct operator-managed Secrets reach only the API.
Do not supply them through `extraEnv` or the migration Secret. See the
[rollout and rollback steps](https://github.com/AgentWorkforce/infra/blob/main/docs/self-hosted-relaygate.md#optional-shepherd-history-delivery).

Provision these versioned objects through your approved operator process in
the release namespace. Keep the actual data out of Helm values, CI, logs and
Git. Restrict access to ConfigMaps, Secrets and pod creation. ConfigMaps are
readable by namespace readers. Use an environment with suitable access
controls for this metadata. See [Secret access](https://github.com/AgentWorkforce/infra/blob/main/docs/selfhost-secret-access.md).

- The bindings ConfigMap key supplies `SELFHOST_REPO_SHEPHERDS`. Validate the
  JSON array with the pinned Control release. Begin with verified primary chat
  and automation identities in observation mode, empty execution targets and
  no Slack subscriptions. Do not infer approval or authority from enrollment.
- Omit the entire `githubApp` block for bindings alone. To isolate GitHub
  reads, supply the App ID, installation ID and a dedicated, separate Secret
  containing the RSA private key (PEM, at least 2048 bits). Only the API
  container gets the selected file, mounted read-only at
  `/var/run/agent-relay/shepherd-github/private-key.pem`. The environment
  contains its path. Only allow read permissions for contents, issues,
  pull requests, checks and commit statuses on the intended repositories.
  Add `actions` or `deployments` to `optionalReads` only when the corresponding
  read permission is needed. Allow outbound HTTPS to GitHub and the approved
  callback destination under your network policy. The chart opens no egress.
- The separate allowlist ConfigMap key supplies a nonempty JSON array of
  unique objects with exactly `workspaceId`, `repoId` and `repo`. Use strings
  for all three, including the numeric repository ID. Every tuple must match
  an approved binding exactly. Validate object contents before rollout.
  Helm checks references and setting types offline. Control validates the
  files, JSON and authorization when running.

The chart projects the structured references into the API only. The migration
Job's template stays unchanged when only these settings change. Replace
versioned references through a reviewed rollout, then confirm API readiness,
one allowed read and one refused read outside the allowlist. A reference to
a missing object blocks startup. Rotate references through the same process.
For rollback, restore the prior verified references and check the old objects
are still available before applying.

The legacy `extraEnv` entry for `SELFHOST_REPO_SHEPHERDS` still works without
structured bindings. It also reaches the migration Job. Remove that entry
when switching to `shepherds.bindings`. Do not alias these references through
`extraEnv`. The chart reserves the GitHub App environment prefix throughout.

## Sign-in, bootstrap and invites

This needs a selfhost-api image built from relaycontrol #13 or later. With
these values set, an install needs no manual steps after `helm install`:

1. **First boot.** Set `bootstrap.orgName`, `bootstrap.adminEmail`,
   `secretKeys.relaycastInternalSecret` and `dashboardUrl`. On start, the API:
   - creates the organization and makes the admin email its owner;
   - creates a `Default` workspace bound to a new Relaycast workspace (an
     `ar_ws_` key on durable actors), retrying until Relaycast answers.

   The bootstrap is idempotent. An existing organization and workspace are
   kept. A newly configured admin email is made an owner once, and is not
   re-promoted after another owner changes it.
2. **Sign-in.** Configure `auth.oidc` with Google Workspace, Okta, Microsoft
   Entra ID, Keycloak or any OIDC provider. Register
   `<dashboard origin>/login/oidc/callback` as the redirect URI, and store the
   client secret under `secretKeys.oidcClientSecret`. `auth.microsoft` adds a
   "Continue with Microsoft" button beside it for Outlook.com, Hotmail, Live
   and Entra ID accounts: register `<dashboard origin>/login/microsoft/callback`
   on the app registration and store its client secret under
   `secretKeys.microsoftClientSecret`. The fallback is
   `auth.emailLink.enabled` with `smtp`, which sends single-use sign-in links.
   `auth.password.enabled` adds email and password sign-in, which works
   without SMTP (only self-service registration and emailed resets need it).
   The admin signs in at `<dashboard>/login`.
3. **Invites.** Owners and admins invite people by email from Settings →
   Members. Invite links are single use and expire after
   `auth.inviteTtlHours`. They are emailed when `smtp` is set, and can always
   be copied. The invitee signs in with the invited email and joins with the
   invited role. Use `auth.autoJoinDomains` to let a whole domain join as
   members without invites.

Roles: `owner` (everything, including managing owners), `admin` (invites
admins and members, and manages them) and `member`.

### First admin without SMTP or SSO: the setup key

With `auth.password.enabled`, the bootstrap admin (`bootstrap.adminEmail`) can
get in with a one-time setup key instead of an email link or SSO. It needs a
relay-control image from source `bd1c9a03` (#96) or later.

1. Generate a key per install and add it to the `existingSecret`. The chart
   has no default and never generates one:

   ```sh
   kubectl -n "$NAMESPACE" create secret generic <existingSecret> ... \
     --from-literal=selfhost-setup-key="$(openssl rand -hex 32)"
   ```

   Set `secretKeys.setupKey: selfhost-setup-key`. The chart mounts it as
   `SELFHOST_SETUP_KEY_FILE` into the API pod only; the migration Job never
   receives it.
2. Read it back once, out of band, and hand it to the admin:

   ```sh
   kubectl -n "$NAMESPACE" get secret <existingSecret> \
     -o jsonpath='{.data.selfhost-setup-key}' | base64 -d
   ```

3. The admin opens `<dashboard>/login`, chooses **First-time setup: enter
   setup key**, sets a password (12-128 characters) and is signed in. The key
   is then spent.

The key works only while the admin has never signed in. It expires 24 hours
after the API first records it, used or not, and a restart does not renew
it. If it is lost or expired, mint a fresh one (returned once; it revokes the
earlier ones) with the bootstrap bearer:

```sh
curl -fsS -X POST -H "Authorization: Bearer $BOOTSTRAP_TOKEN" \
  https://<api origin>/api/v1/installation/setup-key
```

That answers 409 `admin_already_signed_in` once the admin has signed in.
Owners and admins then give members and invitees **temporary passwords**
from the dashboard (single use, forced change at first sign-in), so invites
work without SMTP too.

**Trusted proxies.** Password sign-in locks out per account and per client
address, so the API must know how many proxies append to `X-Forwarded-For`.
`auth.trustedProxies` renders `SELFHOST_TRUSTED_PROXIES`; left `null`, it is
`1` with password sign-in, which is right only when this chart's ingress (or
the single load balancer in front of it) is the one proxy and direct access to
the pod and Service is restricted, for example with `networkPolicy`. Set the
real hop count for any other chain, or `0` when clients connect directly.
Count the `X-Forwarded-For` entries the chain appends, not the proxies: a
Google Cloud external Application Load Balancer (GKE Ingress) appends two (the
client's address, then its own), so the value there is `2`; with `1` every
user shares the load balancer's address, and with it one rate limit and
lockout. The
API refuses to start with password sign-in and no value. `SELFHOST_SIGNIN_METHODS`,
`SELFHOST_TRUSTED_PROXIES` and `SELFHOST_SETUP_KEY_FILE` are managed values:
move any `extraEnv` entries for them to `auth.password`, `auth.trustedProxies`
and `secretKeys.setupKey`.

The bootstrap token (`secretKeys.bootstrapToken`) remains the operator
break-glass. It approves the **Operator sign-in** code on `/login` for a
member, and can create invites through the API.

With `networkPolicy.allowAllEgress=false`, add `networkPolicy.additionalEgress`
rules for the identity provider (HTTPS) and the SMTP server.

The current runtime is deliberately one replica with `Recreate`: login/device
rate limiting remains process-local. This is a GCP proof shape, not HA.

`networkPolicy.enabled` defaults to true with `allowAllEgress: false`, which
allows egress only to same-namespace pods and DNS. The external PostgreSQL
database (and any service URL outside the namespace) is then unreachable, so
the chart refuses to render until you either list it in
`networkPolicy.additionalEgress` (each rule with a non-empty `to`) or set
`allowAllEgress: true`, as the umbrella GCP profiles do.

The migration is a normal deterministic Job because this repository installs
with `helm template --no-hooks`. An operator or reconciler must wait for it to
complete before considering a rollout successful; the API stays unready while
its database schema is unavailable.

```sh
helm lint --strict charts/relay-control \
  -f charts/relay-control/ci/default-values.yaml
```

### Compatible caller-token images

`services.relayauthEnabled` defaults to true for the published legacy images.
With an owner-approved no-RelayAuth/caller-token image (#20/#27), false omits
`RELAYAUTH_URL`, `RELAYAUTH_API_KEY_FILE` and the legacy key from the API Secret
projection. `secretKeys.relayauthApiKey` may then be empty. This selects existing
application behavior; it implements no verification or introspection logic.
Introspection configuration uses `extraEnv` with Secret refs. The switch does
not disable the RelayAuth component or reroute History automatically, and old
images that require RelayAuth must retain the default. Render-only no-RelayAuth
fixtures are not compatible image releases or runtime acceptance evidence.

## New-organization fence authority

`historyUpload.orgFenceAuthority.mode: "on"` renders
`SELFHOST_HISTORY_UPLOAD_ORG_FENCE_AUTHORITY` and its `SELFHOST_HISTORY_UPLOAD_REARM_*`
receipt expectations on the API only. Direct uploads must be enabled. Under
`orgFenceAuthority.rearm`, set the serving sweeper's `namespace`, `cronJob`,
`imageDigests` and/or `gitShas`, optional separate `ledgerBucket`, and
`maxAgeSeconds` (60..1800). If both revision lists are populated, both must match
the receipt. These are trusted deployment facts, never values inferred from a
receipt. Control only reads receipts; it never writes them.

Enablement requires a separately qualified Control image containing
[relay-control #651](https://github.com/AgentWorkforce/relay-control/pull/651),
create-only marker and read/list/KMS permissions for the actual upload bucket,
and pipeline owner attestations that every serving Worker mirrors fences and
legacy HTTP admission stops at a marker. Prove a new org's first upload end to
end before rollout. An app-only bucket with deployment-wide authority may
already admit new orgs; confirm that deployment's authority model first.
The default is off and emits no authority or receipt env vars. Old reused values
that omit the new block also keep it off. Rollback sets
mode to off; existing markers remain. This chart change grants no IAM or
rollout approval.
