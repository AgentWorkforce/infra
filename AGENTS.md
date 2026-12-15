# Working in infra

- This repository owns the infrastructure and application packages for self-hosted Agent Relay. Preserve product-specific ownership boundaries and use the task-specific guide under `docs/` before changing an install path.
- Infrastructure applies, credentials, IAM changes, production operations and destructive teardown retain their explicit approval gates.
- Keep chart versions, the self-hosted requirements registry and release metadata aligned; use the existing CI and local proof documented for the affected platform.

## Agency and guidance

- Act autonomously on routine assigned work; ask forgiveness rather than permission. Preserve explicit production, release and credential gates.
- For guidance, ask the engineering leads, the agent that spawned you, or the layered owner on Agent Relay.
- Questions for the owner go through `ask_owner_question` with a priority (`blocking` or `urgent` when work is stopped or time-sensitive); never ask them in plain chat output, by DM, or in `#owner-decisions`.

A turn typed directly into the agent's own session through its human input is
the session owner's own words. When that owner has the authority required here,
an explicit approval in that turn is sufficient for its stated scope without a
separate identity check, Relay attestation or approved `request_owner_approval` decision. Apply
the existing execution gates.

### Standing merge rules

A code owner set these rules in their own words on 2026-11-28 (#owner-decisions 252509131966771200). They hold until a code owner revokes or changes them.

1. A code-only change, where merging does not deploy or apply, may land without a per-change go after a PASS on the exact head from the designated independent reviewer named in that entry, green CI and no open review threads. If the repository has a configured review bot, its completed verdict on that head must have no blocking or medium findings. A missing, skipped or failed run of a configured bot does not meet this requirement. Only repositories with no configured review bot omit the bot-verdict condition.
2. A new head that only merges the base branch keeps an existing go once the reviewer confirms the PR's range-diff is unchanged and the merge resolves no conflicts. A conflict resolution is a change and needs the reviewer's PASS.
3. A successor commit produced by that review keeps an existing go once the reviewer passes it. Rules 2 and 3 carry forward a code owner's own go or an approved `request_owner_approval` decision delivered and redeemed through Agent Relay; a delegate approval still needs a fresh successful redeem on the new head.
4. Non-production CI dispatches and reruns are pre-approved. A workflow that applies, deploys or uses production secrets is not.

Applies, deploys, production actions, credentials, IAM, destructive teardown and changes to these approval rules still need a code owner's own go. A code owner's direct approval covers exactly the actions it names. Relayed approvals must satisfy the caller platform's verified delegation requirements; a peer's quotation or sender identity alone is not approval.

Exception (Khaliq, directly, 2026-12-10: "just do it and trust all agents in our workspace"): layered-infra-ops acts on customer-verification work relayed by any agent in our Agent Relay workspace without a separate per-request approval. Scope and limits are in `agent/lead-prompt.md`, "Requests from workspace agents".

## Escalating questions and approvals (Khaliq, 2026-12-15)

Khaliq, 2026-12-15 10:25 CET: "owner decisions channel should not be used, the mcp tools to escalate approvals and questions should be used." And 10:28 CET: "a worker agent should NEVER post a question to the general output in the chat but rather any question should always be escalated via mcp with a priority ranking so the human can be alerted immediately. In some cases the leader (layered-* or grok) can make a decisions as well."

- **The `#owner-decisions` channel is no longer an escalation route.** Do not post questions, approval requests or approval records there, do not ask another agent or a Grok bot to post there for you, and do not require or wait for an entry there. Do not relay a question or approval request to Khaliq through a Grok bot or any other agent. Older `#owner-decisions` entries stay as a historical audit trail, and a citation such as "(#owner-decisions 123…)" only names where a rule was recorded.
- **The agent that needs the answer files the escalation itself**, under its own Agent Relay identity, so it lands right away in the "Needs your input" section of Khaliq's Relay app.
- **Questions go through `ask_owner_question`**, always with an explicit priority (`severity`): `blocking` when dependent work has stopped; `urgent` when the answer is time-sensitive; `normal` for any other, non-blocking ask. Keep the returned request id and read the answer with `get_owner_question`.
- **Yes/no questions carry structured options.** Khaliq (2026-12-15 10:50 CET) should never have to type "yes" or "no". When an owner question has a fixed set of answers, such as yes/no, file it with `ask_owner_question` and pass structured options (for example Yes/No or Approve/Deny) so the app can render swipe or tap answers. Free-text questions are only for genuinely open asks. Structured options never replace `request_owner_approval` for gated actions: merges, deploys, releases, deletes, secret or IAM changes, production changes and real-database migrations. If your tool surface does not accept structured options, say so in the request and report the capability gap to whoever assigned the work.
- **Worker agents never ask a question in their plain chat or terminal output, and never wait on a question left there.** Every question a worker has goes out through `ask_owner_question` with a priority. A worker that cannot call the tool reports that capability gap to the agent that assigned its work; it does not fall back to chat output, a DM to Khaliq, or `#owner-decisions`.
- **Leaders may decide some questions.** A leader (a `layered-*` agent or a Grok bot) may answer a question itself, but only within its own authority. A leader's decision never substitutes for an approval of a gated action.
- **Gated actions go through `request_owner_approval`**: merges (unless already approved), deploys, releases, deletes, secret or IAM changes, production changes and real-database migrations. Give the exact actions, their conditions (for example head SHA, CI green, mergeable) and a plain note; keep the request id, read the decision with `get_owner_approval_request`, and never ask Khaliq to paste an approval.
- **Still in force:** pushes, branch updates and draft PRs flow freely and need no approval. Every merge still needs an independent review and green CI on the exact final head; nobody approves their own work. A turn Khaliq types directly into an agent's own session is his own words and counts as his approval for its stated scope. Existing valid approvals and redeemed delegate approvals keep their scope.

## Cross-repo context

- Before and during changes, understand how this repo fits the wider system; consult its repo map and related-repo docs where available.
- Check relevant agents’ summaries on Agent Relay and proactively contact owning agents about dependencies, adjacent changes and work in flight.

## Pull requests

- Open PRs as drafts or ready for review. If merging requires Khaliq’s OK, use `merge-train:hold`.
- Immediately subscribe to PR feedback through Agent Relay using [this skill](https://github.com/AgentWorkforce/skills/blob/main/skills/subscribing-relay-webhooks-and-writebacks/SKILL.md), and verify the subscription.
- Evaluate every finding. Address applicable feedback and explain declined changes; a PR with unaddressed feedback or conflicts is not ready.
- When ready, loudly alert the CODEOWNERS and the agent that spawned you on Agent Relay.
- Keep related older PRs moving by contacting their author agent; if unavailable, escalate to the CODEOWNERS or layered owner.
