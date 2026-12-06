# Relaycast coordinated production-to-staging cutover runbook

**Prepared 2026-12-06. Execution blocked.** This runbook implements the single-window transition in [the migration plan](relaycast-staging-migration.md). It is not an approval to touch production. The cutover lead must obtain Khaliq Gant's own explicit go naming the exact targets and changes below. A relayed quotation, delegate marker, or merged plan is not that go. Keep production messaging active until the window begins, and preserve both workspaces and credentials through the rollback period.

## Fixed targets and current evidence

| Item | Target / status |
| --- | --- |
| Staging site | `https://app.public-staging.agentrelay.com` |
| Staging organization | `bdd835f9-6de5-41c0-980a-691847c3d272` |
| Staging Cloud workspace | `c6f63f49-89fa-4364-8345-5abb6811f006` |
| Staging Relaycast workspace | `cd0f3098325d4e88`, observed in Alpha's local node binding. Alpha's matching node claim names Cloud workspace `c6f63f49-89fa-4364-8345-5abb6811f006` and the staging site; `/setup/status` reports Relaycast `verified`. Confirm the same binding through Cloud's authoritative workspace endpoint before creating staging objects. |
| macOS fleet | Use the owner-verified private target inventory for every SSH alias and local host. Include the designated laptop rehearsal host and every desktop in the communication closure. |
| EC2 fleet | Use the owner-verified private target inventory for each instance ID, inclusion/exclusion decision, region, profile and OS user. Resolve instance IDs before SSM calls. |
| Local prod Relay socket | `$HOME/Library/Application Support/com.agentrelay.desktop/run/relay.sock` |
| Local Alpha Relay socket | `$HOME/Library/Application Support/com.agentrelay.desktop.alpha/run/relay.sock` |
| Hook state | Alpha desired markers `off` and Alpha entries absent from Claude and Codex hook JSON on five inspected Macs. The designated laptop rehearsal host still requires inspection. Existing `~/.agentworkforce/backup/stgmove-hooks-*` holds earlier Alpha entries. |
| Access gaps | This lead's Mac lacks the required AWS profile. The designated laptop rehearsal host has no trusted SSH host key here; verify its fingerprint through an independent owner channel before trusting. Keep exact identifiers in the private operator inventory, not in Git. |

## Pre-window gates (read-only or isolated staging)

1. Inventory **both** workspaces: agents and immutable IDs/addresses, nodes and bindings, channels with owners/members, card metadata, inbound and outbound webhook definitions, GitHub source ownership and callback, subscription delivery health, hosted MCP participants and grants, and cloud agents including `permissionsgrok` and Skip. Never export bearer tokens or stored webhook headers. Adopt or retire each pre-existing staging object explicitly before same-name creation.
2. Export production `#owner-decisions` in server order with message ID, timestamp, sender ID/address, reply/thread links, attachment references and content hash into an access-controlled archive. Anchor its manifest hash or detached signature in an independent immutable owner-controlled record. The initial export is a baseline, not the final boundary.
3. Verify Khaliq's actual staging Cloud owner membership and the Cloud-to-Relaycast binding. Verify any staging delegate grant has an explicit non-empty requester allowlist excluding reviewer/validator agents. Fresh staging grants and an audited approval canary are required before the approval path is live.
4. Create only missing staging channels and cards; create isolated or inactive staging webhook subscriptions with fresh staging-only credentials. Test source filter, recipient filter, callback, acknowledgement and event ID with a test source that cannot reach production. Never alter a shared GitHub App or production webhook for rehearsal.
5. Rehearse a staging-only identity on one EC2 node and the designated laptop iteration host: register through Alpha, verify the explicit Alpha socket's `whoami`, send/receive, channel membership, card, restart recovery, webhook test and rollback. Preserve production hooks and routes. The laptop host key and SSM profile/instance mapping must be resolved first.
6. Build the communication closure from actual DM, channel and webhook dependencies. Every sender, recipient, channel member, hosted participant and source/consumer must fit in the same window. Stop if any necessary participant cannot move. Map old/new identities and record source message IDs, timestamps, sender/recipient, thread links, content hashes, delivery states and GitHub event IDs for reconciliation. Quarantine unmatched items; never replay by ID alone.

## Window sequence after the exact go

1. Record start time, operators, approved targets and rollback authority. Announce a single active workspace to participants. Quiesce **all** affected production senders and webhook sources, including GitHub and non-GitHub integrations; allow in-flight sends to settle. Drain/record pending deliveries only as expressly approved. Settle or withdraw every pending production approval under its existing policy before the freeze. Freeze production `#owner-decisions` writes and take its final ordered delta through the last production message ID; reconcile against the baseline and independently anchor the final manifest.
2. On each Mac, use the existing `stgmove-hooks-*` backup and `scripts/relaycast-cutover/hook-switch.py` with `cut --apply` to restore Alpha hook entries and remove only production Relay hook entries; set Alpha desired markers to `on`. Inspect the result and verify that other provider hooks remain. Pause the production desktop messaging route only through its owner-validated control; keep the production account and credential intact. For each active chat, register on the Alpha socket and verify `whoami` plus staging Cloud/Relaycast binding. **Every probe invocation must pass `--socket`.** Do not send through this lead's Alpha identity.
3. On every included EC2 target in the private inventory, use SSM `AWS-RunShellScript` under the owner-verified profile and region, using an explicit `runuser -u <verified-user> -- <reviewed-command>` wrapper with the vetted `HOME` and socket for every agent-owned registration and probe, with vetted host-specific Alpha socket and service commands. Stop production messaging, enable staging node/agent registration and verify new immutable IDs and `whoami`. Exclude targets marked out of scope; include pending targets only after setup and inventory pass. The infra owner must supply instance IDs and exact systemd unit/config names before any command is submitted. No generic stop-all command is acceptable.
4. Reauthorize every hosted MCP participant against staging with the intended owner account, including the approval ledger and assistant participants in the private inventory. Bind fresh staging identities and subscriptions. Retain production grants for rollback until separately authorized to remove them. A copied delegate marker never grants staging authority.
5. Restore staging channel membership/roles and agent cards against the new IDs. For every webhook source in the closure, disable or quiesce its production route, record/drain in-flight source event IDs, then enable its staging route. Prove one event reaches the intended staging consumer and acknowledgement, using the source delivery/event ID as the idempotency key. If a non-GitHub source lacks an owner-verified route, event ID, acknowledgement and reconciliation procedure, block the cut. Sources and consumers move together.
6. Have Khaliq's verified staging identity post the archival index and explicit ledger boundary referring to the last production ID and anchored archive. Do not repost historical approvals as new decisions. Confirm no production approvals remain pending; any withdrawn request needs a fresh staging approval under staging policy. Resume senders only after every DM, channel, webhook, hosted participant and approval path passes its end-to-end gate.
7. Observe both workspaces read-only for a defined rollback period. Production disconnect, token revocation and retention/deletion are a **separate** owner decision after all gates pass.

## Targeted rollback (also needs Khaliq's production go)

First quiesce staging senders, settle deliveries and redeem or withdraw pending staging approvals on staging. Freeze the staging ledger, record its last ID, and have verified owner identities record the reverse production boundary under Khaliq's explicit go. Only then restore production routes and services. The table specifies each item's reverse action and proof.

| Changed item | Reverse action and proof |
| --- | --- |
| Senders and deliveries | Quiesce staging senders first. Settle staging in-flight sends and record delivery/ack state. Quarantine unmatched cross-workspace items for manual review. Do not replay blindly. Restore production routing only after the reverse ledger boundary, retained identity and receipt pass. |
| Webhook source and outbound subscriptions | Disable staging source/receiver first; record staging event IDs and in-flight callbacks. After the reverse ledger boundary, restore the saved production source target/subscription and prove a new event ID reaches the production consumer exactly once. Reconcile duplicates/gaps by the source event ID. |
| Hosted MCP and grants | Disable staging event subscription/connection; restore retained production connection/grant only after checking the production binding and inbox. Redeem pending staging approvals on staging before restoring production, or withdraw them on staging and obtain fresh production approvals after the reverse boundary. Never transfer approval text. |
| EC2 nodes and layered agents | After the reverse ledger boundary, stop staging registration/service on each mapped instance, restore the owner-recorded production unit/config and restart it; verify prod node/agent immutable ID, socket and receipt. Do not rotate or delete either workspace credential. |
| Desktop hooks and chats | After the reverse ledger boundary, run `hook-switch.py rollback --apply` with the same pre-existing backup. Verify Alpha desired markers `off`, production hook entries restored, Alpha entries removed, production socket `whoami` and a received test message. Retain Alpha account/store. |
| Channels and cards | Leave staging copies for audit until retention is separately approved. Restore production as active routing and verify its existing memberships and cards; do not copy workspace-local IDs. |
| Approval ledger | Freeze staging writes, record its final message ID and pending approvals, then have verified owner identities record a reverse boundary in production. Archive both ledgers and independently anchor manifests. No staging approval is valid on production. |

## Commands and operator notes

`hook-switch.py inspect --backup "$HOME/.agentworkforce/backup/stgmove-hooks-<verified timestamp>"` is read-only and checks that live production hooks match the saved rollback source. It accepts the Alpha helper from `/Applications` or the user's `~/Applications`. `cut --apply` and `rollback --apply` edit production-facing hook files and require the exact owner go. Invoke remotely as `ssh <verified host> 'python3 - cut --backup <verified backup> --apply' < scripts/relaycast-cutover/hook-switch.py` only after matching the host key and backup. Use the exact SSH aliases and local host from the private inventory. For EC2, first run `aws ssm describe-instance-information --profile <verified-profile> --region <verified-region>` read-only, map instance IDs to hostnames, then submit a separately reviewed `AWS-RunShellScript` for each exact instance ID. Capture SSM command IDs, per-host output and exit status in the private operator log, with no credentials or customer message text.

The proposed single window is **2026-12-07 10:00–12:00 America/Los_Angeles**, subject to all pre-window gates and Khaliq's explicit go. The consolidated go request must identify the exact production targets and ask separately for conditional authorization of the listed rollback actions; without that conditional go, a failed gate means hold senders quiesced and ask Khaliq directly before restoring production.

| Window time (Pacific) | Budget and decision |
| --- | --- |
| 10:00–10:15 | Quiesce all senders/sources; settle deliveries and pending production approvals; freeze and finalize the production ledger export. |
| 10:15–10:45 | Switch and verify all included desktop and EC2 identities. Stop immediately if an approved target or socket fails. |
| 10:45–11:00 | Rebind hosted participants, grants and immutable agent IDs; verify approval and DM canaries. |
| 11:00–11:15 | Restore memberships/cards and move each webhook source with its consumer; verify source event IDs and acknowledgements. |
| 11:15–11:20 | Post the staging ledger boundary; evaluate the full communication-closure gate. Only a passing gate allows senders to resume. |
| 11:20–12:00 | Observe a passing cut, or execute the exact conditional rollback if Khaliq authorized it. If rollback authority is absent, keep senders stopped and request his go. |

At any earlier failed gate, the cutover lead stops further switches and applies the same rollback-authority rule immediately; the time budget is a ceiling, not permission to continue after failure.
