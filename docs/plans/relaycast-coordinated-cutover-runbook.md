# Relaycast coordinated production-to-staging cutover runbook

**Prepared 2026-12-06. Execution blocked.** This runbook implements the single-window transition in [the migration plan](relaycast-staging-migration.md). It is not an approval to touch production. The cutover lead must obtain Khaliq Gant's own explicit go naming the exact targets and changes below. A relayed quotation, delegate marker, or merged plan is not that go. Keep production messaging active until the window begins, and preserve both workspaces and credentials through the rollback period.

## Fixed targets and current evidence

| Item | Target / status |
| --- | --- |
| Staging site | `https://app.public-staging.agentrelay.com` |
| Staging organization | `bdd835f9-6de5-41c0-980a-691847c3d272` |
| Staging Cloud workspace | `c6f63f49-89fa-4364-8345-5abb6811f006` |
| Staging Relaycast workspace | **Unverified.** Obtain actual Relaycast ID from Cloud binding; it is distinct from the Cloud workspace ID. |
| macOS fleet | `finn-mini`, `dogpatch-mini`, `ar-lap`, `kjg-lap`, local `SF-Mac-Mini` (the local host name must be checked). Keep `linuyc` in the communication closure; its Alpha hooks were not disabled. |
| EC2 fleet | AWS profile `sessions-dev`, region `us-west-2`, OS user `agent`: `ip-10-98-0-{4,8,13,16,18,27,36,46,55}`; `ip-10-98-0-22` pending, `ip-10-98-0-53` excluded. Resolve instance IDs before SSM calls. `layered-infra-ops` runs on `ip-10-98-0-4`. |
| Local prod Relay socket | `$HOME/Library/Application Support/com.agentrelay.desktop/run/relay.sock` |
| Local Alpha Relay socket | `$HOME/Library/Application Support/com.agentrelay.desktop.alpha/run/relay.sock` |
| Hook state | Alpha desired markers `off`; Alpha entries removed from Claude and Codex hook JSON on local Mac, dogpatch-mini and kjg-lap. Existing `~/.agentworkforce/backup/stgmove-hooks-*` holds the earlier Alpha entries. Other hosts require inspection. |
| Access gaps | This Mac lacks AWS profile `sessions-dev`; `finn-mini` does not resolve; `ar-lap` has no trusted SSH host key here (observed ED25519 fingerprint `SHA256:Hi0iMVtqwX5+1Y48rrjloK3xleAsKqJjfhaJIooAB9o`; verify through an independent owner channel before trusting). |

## Pre-window gates (read-only or isolated staging)

1. Inventory **both** workspaces: agents and immutable IDs/addresses, nodes and bindings, channels with owners/members, card metadata, inbound and outbound webhook definitions, GitHub source ownership and callback, subscription delivery health, hosted MCP participants and grants, and cloud agents including `permissionsgrok` and Skip. Never export bearer tokens or stored webhook headers. Adopt or retire each pre-existing staging object explicitly before same-name creation.
2. Export production `#owner-decisions` in server order with message ID, timestamp, sender ID/address, reply/thread links, attachment references and content hash into an access-controlled archive. Anchor its manifest hash or detached signature in an independent immutable owner-controlled record. The initial export is a baseline, not the final boundary.
3. Verify Khaliq's actual staging Cloud owner membership and the Cloud-to-Relaycast binding. Verify any staging delegate grant has an explicit non-empty requester allowlist excluding reviewer/validator agents. Fresh staging grants and an audited approval canary are required before the approval path is live.
4. Create only missing staging channels and cards; create isolated or inactive staging webhook subscriptions with fresh staging-only credentials. Test source filter, recipient filter, callback, acknowledgement and event ID with a test source that cannot reach production. Never alter a shared GitHub App or production webhook for rehearsal.
5. Rehearse a staging-only identity on one EC2 node and `ar-lap`: register through Alpha, verify the explicit Alpha socket's `whoami`, send/receive, channel membership, card, restart recovery, webhook test and rollback. Preserve production hooks and routes. The `ar-lap` host key and SSM profile/instance mapping must be resolved first.
6. Build the communication closure from actual DM, channel and webhook dependencies. Every sender, recipient, channel member, hosted participant and source/consumer must fit in the same window. Stop if any necessary participant cannot move. Map old/new identities and record source message IDs, timestamps, sender/recipient, thread links, content hashes, delivery states and GitHub event IDs for reconciliation. Quarantine unmatched items; never replay by ID alone.

## Window sequence after the exact go

1. Record start time, operators, approved targets and rollback authority. Announce a single active workspace to participants. Quiesce **all** affected production senders and GitHub webhook sources; allow in-flight sends to settle. Drain/record pending deliveries only as expressly approved. Freeze production `#owner-decisions` writes and take its final ordered delta through the last production message ID; reconcile against the baseline and independently anchor the final manifest.
2. On each Mac, use the existing `stgmove-hooks-*` backup and `scripts/relaycast-cutover/hook-switch.py` with `cut --apply` to restore Alpha hook entries and remove only production Relay hook entries; set Alpha desired markers to `on`. Inspect the result and verify that other provider hooks remain. Pause the production desktop messaging route only through its owner-validated control; keep the production account and credential intact. For each active chat, register on the Alpha socket and verify `whoami` plus staging Cloud/Relaycast binding. **Every probe invocation must pass `--socket`.** Do not send through this lead's Alpha identity.
3. On `ip-10-98-0-{4,8,13,16,18,27,36,46,55}` use SSM `AWS-RunShellScript` under profile `sessions-dev` in `us-west-2`, running as `agent`, with the vetted host-specific Alpha socket and service commands. Stop production messaging, enable staging node/agent registration and verify new immutable IDs and `whoami`. Include `ip-10-98-0-22` only if its pending setup and inventory have passed; exclude `ip-10-98-0-53`. The infra owner must supply instance IDs and exact systemd unit/config names before any command is submitted. No generic stop-all command is acceptable.
4. Reauthorize hosted MCP participants against staging with the intended owner account, including `permissionsgrok` and Skip. Bind fresh staging identities and subscriptions. Retain production grants for rollback until separately authorized to remove them. A copied delegate marker never grants staging authority.
5. Restore staging channel membership/roles and agent cards against the new IDs. For each GitHub source, disable or quiesce its production route, record/drain in-flight event IDs, then enable its staging route. Prove one event reaches the intended staging consumer and acknowledgement, with an idempotency key keyed to the GitHub delivery/event ID. Sources and consumers move together.
6. Have Khaliq's verified staging identity post the archival index and explicit ledger boundary referring to the last production ID and anchored archive. Do not repost historical approvals as new decisions. Redeem pending production approvals on production under existing policy before this boundary, or withdraw them and obtain fresh staging approvals. Resume senders only after every DM, channel, webhook, hosted participant and approval path passes its end-to-end gate.
7. Observe both workspaces read-only for a defined rollback period. Production disconnect, token revocation and retention/deletion are a **separate** owner decision after all gates pass.

## Targeted rollback (also needs Khaliq's production go)

| Changed item | Exact reverse order and proof |
| --- | --- |
| Senders and deliveries | Quiesce staging senders first. Settle staging in-flight sends and record delivery/ack state. Quarantine unmatched cross-workspace items for manual review. Do not replay blindly. Restore production routing only after its retained identity and receipt pass. |
| GitHub source and outbound subscriptions | Disable staging source/receiver first; record staging event IDs and in-flight callbacks. Restore the saved production source target/subscription and prove a new event ID reaches the production consumer exactly once. Reconcile duplicates/gaps by GitHub event ID. |
| Hosted MCP and grants | Disable staging event subscription/connection; restore retained production connection/grant only after checking the production binding and inbox. Redeem pending staging approvals there, or withdraw and get fresh production approvals. Never transfer approval text. |
| EC2 nodes and layered agents | Stop staging registration/service on each mapped instance, restore the owner-recorded production unit/config and restart it; verify prod node/agent immutable ID, socket and receipt. Do not rotate or delete either workspace credential. |
| Desktop hooks and chats | Run `hook-switch.py rollback --apply` with the same pre-existing backup. Verify Alpha desired markers `off`, production hook entries restored, Alpha entries removed, production socket `whoami` and a received test message. Retain Alpha account/store. |
| Channels and cards | Leave staging copies for audit until retention is separately approved. Restore production as active routing and verify its existing memberships and cards; do not copy workspace-local IDs. |
| Approval ledger | Freeze staging writes, record its final message ID and pending approvals, then have verified owner identities record a reverse boundary in production. Archive both ledgers and independently anchor manifests. No staging approval is valid on production. |

## Commands and operator notes

`hook-switch.py inspect --backup "$HOME/.agentworkforce/backup/stgmove-hooks-<verified timestamp>"` is read-only. `cut --apply` and `rollback --apply` edit production-facing hook files and require the exact owner go. Invoke remotely as `ssh <verified host> 'python3 - cut --backup <verified backup> --apply' < scripts/relaycast-cutover/hook-switch.py` only after matching the host key and backup. Use `ssh` for `finn-mini`, `dogpatch-mini`, `ar-lap`, `kjg-lap`; run directly on local `SF-Mac-Mini`. For EC2, first run `aws ssm describe-instance-information --profile sessions-dev --region us-west-2` read-only, map instance IDs to hostnames, then submit a separately reviewed `AWS-RunShellScript` for each exact instance ID. Capture SSM command IDs, per-host output and exit status in the private operator log, with no credentials or customer message text.

The proposed window is **2026-12-07 10:00–11:00 America/Los_Angeles**, subject to all pre-window gates and an explicit owner go. Reserve a rollback decision point at 10:40; if any closure member or approval path is unreachable, stop and roll back before reopening senders.
