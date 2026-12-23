# Agent Relay 2026.12.13

Chart `agent-relay` 0.7.151 (`sessions-pipeline` 0.8.95, `relay-control` chart
0.4.38, `relay-webapp` chart 0.2.11, `relaygate` 0.1.19, `relayflows` 0.2.5).
Tag `agent-relay-2026.12.13`.

| Component | Image | Source |
| --- | --- | --- |
| relay-control | `sha256:9e641e1391e5…` (0.5.63) | relay-control `355659c6` |
| relay-webapp | `sha256:974986dfc274…` | relay-web `7491cff5` |
| sessions-pipeline | `sha256:10848c5ea79c…` (unchanged) | relayhistory-pipeline `36d1e3d4` |

The full digests are in
[`releases/agent-relay-2026.12.13/pins.json`](../../releases/agent-relay-2026.12.13/pins.json).

relay-control moves from 0.5.49 (`0de8e2c8`) to 0.5.63: 75 commits and 29
forward-only migrations (`0112` to `0146`). relay-webapp moves from relay-web
`00d5db54` to `7491cff5` (16 commits). The chart moves from 0.7.135 to
0.7.151.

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

### relay-control (0.5.49 → 0.5.63)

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
- **Sign-in page (0.5.63):** `/login` shows an agent logo row and puts SSO
  first (#560); a new password is confirmed before a temporary password or
  setup key is spent (#562).
- **ChatGPT Relay (0.5.63):** reply consent is saved per inbox and DM senders
  are verified (#561, migration `0146`).
- **Sessions pipeline (0.5.63):** an internal capture-policy lookup (#559).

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
  #236). It reads relay-control's site-downloads feed, which 0.5.63 does not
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
   `0112` to `0146` on start, forward only. A Helm rollback leaves them
   applied; running 0.5.49 again needs the backup restored.
2. Mirror the relay-control and relay-webapp digests from
   [`pins.json`](../../releases/agent-relay-2026.12.13/pins.json) into your
   registry if you pin a mirror (sessions-pipeline is unchanged).
3. Upgrade with the recipe's `update.sh 2026.12.13` (its kit is unchanged
   from 2026.12.12), or with `helm upgrade` and the release's image overlay
   after your profile:
   `-f values-<platform>.yaml -f releases/agent-relay-2026.12.13/values.yaml`
   (then your own values). The `values-gcp.yaml`, `values-eks.yaml` and
   `values-eks-rds-native.yaml` profiles still pin the 2026.12.12
   relay-control and relay-webapp images, so a profile alone keeps the old
   ones. If you mirror, point the overlay's repositories at your mirror.

Migration notes:

- All 29 add tables, columns, indexes or triggers, or widen a check
  (`0127`, adding `guest`). New constraints on existing tables (`0114`,
  `0117`, `0118`, `0121`) cover new columns that existing rows satisfy.
- `0133` makes one data change: it revokes relay-node tokens that a member
  minted for themselves and whose creator has already left the organization
  or become a guest, with an `api_token.revoke` audit row for each.

Upgrading from 2026.12.11 or earlier also needs the steps in
[2026.12.12](agent-relay-2026.12.12.md).

## Verification

- relay-control 0.5.63's CI passed on its source commit `355659c6` (typecheck and
  tests, PostgreSQL suites, the import verifier and owner-inbox parity).
- The operator enrollment flow was proven live on a customer install running
  2026.12.12: a token minted in the relay-control pod registered a
  `cloudWorker`, which is online.

## Not verified

- No replica or customer install has run relay-control 0.5.63, relay-webapp
  `974986df` or chart 0.7.151 yet; this release was not upgrade-tested on the verification
  replica.
- The 29 migrations have not been applied to a copy of a production Control
  database.
- `agent-relay-selfhost-flows` has not run against a live worker: the first
  install to take this release runs the end-to-end check.

## Known gaps

- The exact-head acceptance gate was not run: the `infra-acceptance-arlap`
  runner group is not provisioned, as for 2026.11.23 through 2026.12.12.
- The full customer-release approval evidence
  (`self-hosted/customer-release-evidence.json`) is incomplete, as for
  earlier releases.
