# slack-relay

Source of the `ghcr.io/agentworkforce/slack-relay` image used by
[`charts/slack-relay`](../../charts/slack-relay). Install and Slack app setup:
[docs/self-hosted-slack-relay.md](../../docs/self-hosted-slack-relay.md).

One image, two roles:

| `ROLE` | Module | |
| --- | --- | --- |
| `router` | `src/router.ts`, `src/ledger.ts`, `src/orchestrator.ts`, `src/slack.ts` | Slack app (Socket Mode or HTTP Events), the routing ledger, and the orchestrator for unowned threads. |
| `host` | `src/host.ts` | Runs per-thread agents as headless Claude Code on the relay. |

With `MIRROR_ENABLED=true` the router also runs the channel mirror
(`src/mirror.ts`, `src/mirror-store.ts`, `src/mirror-text.ts`, `src/mirror-home.ts`):
relay channels shown in Slack channels, Slack people replying as their own
`human` relay participants, set up from the app's Home tab.
`src/mirror-avatar.ts` gives each agent its harness's logo as the avatar
(`assets/harness/`: Agent Relay Desktop's agent marks on brand-colour tiles, one per harness; see `assets/harness/NOTICE.md`) and, when its owner is known,
the owner's name and a badge of their Slack photo.

`src/protocol.ts` is the contract between them: the `data` carried on relay
messages in the Slack relay channel. `src/relay.ts` handles relay identity.
An agent registers once with a recovery-proof verifier and recovers the same
identity on every restart.

The router is deliberately flow-shaped: fixed steps (record, route, decide
once, deliver, return), with the model asked only to make the one decision
the ledger can't. When Relayflows gains cross-run state and resumable named
agents, the same steps can move into a `.flow.ts`.

## Develop

```sh
npm ci
npm run typecheck
npm test                       # unit tests; the e2e test is skipped
# e2e against a real Relaycast engine (Slack and Claude are faked):
npx @relaycast/engine@12.8.0 & # http://localhost:8787
KEY=$(curl -s -XPOST localhost:8787/v1/workspaces -H 'content-type: application/json' -d '{"name":"dev"}' | jq -r .data.api_key)
RELAYCAST_E2E_URL=http://localhost:8787 RELAYCAST_E2E_KEY=$KEY npm test
```

`manifest/` holds the Slack app manifest the customer creates the app from,
and `render-manifest.py` to name it and pick socket or http mode.
It also holds the read-only GitHub App manifest for `repos.app` and
`register-github-app.mts`, which registers the app from it, stores the app ID,
private key and installation ID (Kubernetes Secret, Secret Manager or files)
and verifies them (docs/self-hosted-slack-relay.md, "GitHub repos").

## Publish

A merge to main publishes `:sha-<short>` and `:main` through
`.github/workflows/slack-relay.yml` on GitHub-hosted runners. Use the infra
fast path to test and build a specific commit on demand. It shares the
GitHub-hosted runner queue and requires Khaliq's approval through the
`fast-path` environment:

```sh
gh workflow run fast-path.yml -R AgentWorkforce/infra \
  -f stage=slack-relay-image -f ref=main -f reason="<why>"
```

`ref` may be any branch or commit. It pushes `:fast-<sha>` and
`:sha-<short sha>` with the same provenance and SBOM, never `:main`, and prints
the digest to pin (`image.digest`) in the run summary.

## Durable message intake for a single Socket Mode router

This is opt-in. Approved deployments can set `SLACK_DURABLE_INBOX=true`
with mirrors off, a persistent local `LEDGER_PATH`, and an independently
provisioned `SLACK_INBOX_KEY_FILE` containing 32 random bytes encoded as
64 hex digits. Keep the same secret across restores, separate from the
ledger. Key and bot identity changes fail closed. Only start a router
after fencing the previous instance. Queued work can send messages once
the health server binds and Slack confirms the connection. Never point a standby at the active ledger.

Message and mention callbacks are committed by event ID before the Socket
Mode ACK. Eligible message fields are encrypted in the queue, including
while awaiting channel access checks. Slack tokens and attachments are
excluded. The normal ledger, identifiers, WAL and snapshots still need
private access and encryption at rest. Previously ignored messages stay
ignored. Interactions and HTTP callbacks are outside this mode.

* `queued` events resume in order per thread, up to four threads at once.
  Durable mode bounds each Slack or brain HTTP request to 20 seconds. A committed `started` record precedes
  any effect. A restart or handler error puts uncertain work in `held`.
  Redelivery cannot restart it. Later replies wait behind held routing
  events. An ingest-only message does not block its mention.
  Other threads continue. A successful handler clears the encrypted
  body and keeps a `handled` tombstone. That records router completion
  or policy filtering, without promising a downstream agent answered.
* Monitor disk growth, connection status and `/readyz`. A held event, a
  storage fault or work older than three minutes fails readiness. This
  is a signal to investigate. It does not disconnect the consumer.
* Before handoff, fence intake, drain and take a consistent SQLite backup
  including WAL. Inspect `SELECT event_id,channel,slack_ts,state FROM
  slack_inbox WHERE state != 'handled'` privately. Match held records to
  Slack, the routing ledger, Relaycast message receipts and brain write
  request IDs. Durable ingest requires a receipt-capable brain that
  reports committed writes with the matching request ID. A final gate denial skips the write, while
  missing or failed receipts require investigation. Preserve unknown
  outcomes and never reset them to queued.
* A committed first Relaycast send may lack its local parent link. Keep
  the router stopped. Verify the parent from the original idempotency
  key, team, channel, thread timestamp and assigned agent. Under a single
  SQLite write transaction, check that no other thread owns that parent
  and restore a missing `threads.relay_parent_id` for that exact thread.
  Check that the reverse lookup returns only that thread. Stop on any
  conflict or missing proof. Reconcile replies already received against
  Slack post receipts before releasing queued work. Do not send a new root.
  With explicit operational approval and verified final receipts only,
  record the evidence privately and mark the corresponding held row
  handled, clearing its body. Keep the event ID for duplicate suppression.
  Restart the fenced single router after reconciliation to drain queued replies.
* Roll back to the same inbox-aware build and key after fencing the
  replacement, reconciling effects and restoring the latest state. A
  legacy build ignores these tables and must stay stopped. A suspended
  or disconnected router cannot receive new Slack events. Continuous
  intake still requires an always-on receiver.
