## Preserve-blocked review

Run the updated preflight twice under the verified writer lock. Keep the first inventory privately with its independently recorded SHA-256. The older inventory lacks pending/claims digests and cannot establish an exact baseline. Use a fresh final inventory with writers quiesced through handoff. The check detects differences between snapshots; it cannot prevent writes after the lock is released.

Supply the legacy allowlist and proposed AWS allowlist plus the digest independently reviewed by the entitlement custodian. That review must attest each new immutable identity and its ordinary capabilities, including any standing workspace-wide grant. Historical request references confer no new authority. Mapping a retained namespace requires separate original identity evidence. Other provider policies and runtime owner-delegate grant files are outside this check.

    node preserve-check.mjs PINNED_SRC_BROKER BASELINE_JSON BASELINE_SHA256 FINAL_JSON LEGACY_POLICY PROPOSED_POLICY REVIEWED_PROPOSED_SHA256

The two source modules must come from layered-agents commit 346b1fe834210004e299782577dba7e997889e83. The checker uses their actual AWS policy validators and compares all remaining policy fields to the legacy input. It deliberately rejects capability or scope changes. Exit 1 indicates invalid or changed evidence. Exit 2 remains inventory only.

## Rollout evidence decision

The release reviewer records **PASS** when each row below has a dated receipt tied to the same wrapper, engine, policy set and final cutoff. A failed or missing row means **HOLD**, with that row's owner responsible for the next evidence. A PASS completes technical preflight; the existing pin PR, approval and deploy gates still govern activation. Neither inventory utility issues a release verdict.

| Evidence owner | PASS condition | Current gap |
| --- | --- | --- |
| Root broker custodian | Identify the installed writer, effective state directory, existing lock inode and active allowlist digest. Quiesce every writer (including sweep) before baseline; maintain quiescence through final comparison and handoff. Recheck if any input or writer changes. | Fresh signed-off cutoff and baseline/final receipts. |
| Root broker custodian | All legacy delivered claim records and namespaces remain byte-identical and unadopted. For pending records choose retention or the documented drain below. Preserve replay state and the complete prior audit chain. | The reported 08:58:41Z inventory counted 29 delivered name-only claims and 15 expired pending; it lacks the new collection digests. |
| Entitlement custodian | Verify the current and proposed policy digests, run the pinned validators, and attest the verified immutable ID, principal type, scope and entitlement for each new binding. Include standing workspace grants and any enabled provider policies or owner-delegate inputs separately. | Independent review of exact private inputs. Fresh namespaces need a current grant; historical identity proof is needed only to map a retained namespace. |
| Wrapper owner and independent reviewer | Exercise the candidate production command path in an isolated fixture using the negative cases below; retain versions, invocation class, outcomes and issuance/delivery counts. | Exact-entry test receipt and confirmation that installed wrapper/sudo configuration matches reviewed source. |
| Release reviewer (session-3 coordinating) | Match all receipts to the final candidate, establish continuity through handoff, and record PASS or name the failed row. | Final evidence decision. |

### Expired pending disposition

**Retention.** With identical state, run the inventory comparator normally. Expiry must hold under the reviewed approval window. Later legitimate refusals and archived decisions are normal lifecycle events.

**Reviewed drain.** Before the drain, hold an immutable baseline of pending and consumed entries (private per-record identifiers and hashes), replay bytes, verified audit chain and claims. Approve the exact expired set and responsible custodian. Keep ordinary writers quiesced; serialize any authorized drain under the broker lock. On completion privately reconcile every before/after entry: only approved expired pending entries moved, their full contents remain in consumed, prior consumed entries were preserved, and no unrelated entries changed. Verify claims unchanged, no credential issued or delivered, and the old audit chain is an exact prefix of the verified final chain. For replay, verify unchanged bytes or reconcile each authorized decision message and any documented broker pruning against the pre-drain inventory; retain original replay evidence, reject unexplained loss and verify previously actionable messages cannot be replayed. Retain the custody, operation and reconciliation receipts. Missing records or unaccounted deltas fail this row.

Then use the *post-drain* inventory as the new frozen baseline for the unchanged-state comparator. Keep both pre-drain and post-drain evidence. The comparator cannot certify the drain itself; its exit 2 can accompany a passing review for either disposition.

### Production-entry qualification

Infra wrapper source at 1cc78be7, agent/setup-lane.sh, sets the Relay token file and endpoint and emits a command-limited sudoers entry. Shared engine 346b1fe8, src/broker/cli.ts, rejects caller identity flags in Relay mode and requires a message ID for requests/decisions. Its relay.ts compares the message sender ID to the server's agent record and verifies the workspace and DM recipient. Missing fields decode to empty strings, so equal IDs alone do not prove a valid identity.

Use synthetic Relay replies and fake issuance/delivery counters behind the candidate wrapper in an isolated environment. For each denied case require zero issuance and delivery, and no adoption or mutation of the legacy claim:

- A missing, empty, malformed or mismatched verified sender ID must fail, including when both server records omit the ID. Exercise request and decide; a missing token must fail closed even if the caller supplies local-development settings.
- Caller-supplied identity flags, a local approval/refusal invocation and a decision lacking a verified Relay DM must fail through the operator entry.
- A valid verified principal using a retained legacy tag must be denied, including the former display name and a renamed principal. A valid separately authorized principal using a fresh tag should reach the expected synthetic outcome; an unentitled principal must fail.
- Attempts to issue from expired pending requests must yield zero credentials. Record any expected move to consumed separately and verify custody as above. Trusted direct library/development calls are outside the production entry test.

A failing case requires a production-path fix or an evidenced existing control on that exact path and a passing repeat. Document the case before claiming readiness.
