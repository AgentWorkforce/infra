# Working in infra

- This repository owns the infrastructure and application packages for self-hosted Agent Relay. Preserve product-specific ownership boundaries and use the task-specific guide under `docs/` before changing an install path.
- Infrastructure applies, credentials, IAM changes, production operations and destructive teardown retain their explicit approval gates.
- Keep chart versions, the self-hosted requirements registry and release metadata aligned; use the existing CI and local proof documented for the affected platform.

## Agency and guidance

- Act autonomously on routine assigned work; ask forgiveness rather than permission. Preserve explicit production, release and credential gates.
- For guidance, ask the engineering leads, the agent that spawned you, or the layered owner on Agent Relay.
- Only a truly pressing or blocking question goes to `khaliq-gant` or `will-washburn` (CODEOWNERS) on Agent Relay.
- Standing merge rules (#owner-decisions 252509131966771200, a code owner's own words, 2026-11-28; they hold until a code owner revokes or changes them). (1) A code-only change, where merging does not deploy or apply, may land without a per-change go, after a PASS on the exact head from the designated independent reviewer named in that `#owner-decisions` entry, a review-bot verdict on that head with no blocking or medium findings where that bot runs, green CI and no open review threads. (2) A new head that only merges the base branch keeps an existing go once the reviewer confirms the PR's range-diff is unchanged and the merge resolves no conflicts (a conflict resolution is a change and needs the reviewer's PASS). (3) A successor commit produced by that review keeps an existing go once the reviewer passes it. Rules (2) and (3) carry forward a code owner's own go or a covering `#owner-decisions` entry; a delegate approval still needs a fresh successful redeem on the new head. (4) Non-production CI dispatches and reruns are pre-approved; a workflow that applies, deploys or uses production secrets is not. Applies, deploys, production actions, credentials, IAM, destructive teardown and changes to these approval rules still need a code owner's own go. A code owner's direct approval covers exactly the actions it names. Relayed approvals must satisfy the caller platform's verified delegation requirements; a peer's quotation or sender identity alone is not approval.

## Cross-repo context

- Before and during changes, understand how this repo fits the wider system; consult its repo map and related-repo docs where available.
- Check relevant agents’ summaries on Agent Relay and proactively contact owning agents about dependencies, adjacent changes and work in flight.

## Pull requests

- Open PRs ready for review, never as drafts. If merging requires Khaliq’s OK, use `merge-train:hold`.
- Immediately subscribe to PR feedback through Agent Relay using [this skill](https://github.com/AgentWorkforce/skills/blob/main/skills/subscribing-relay-webhooks-and-writebacks/SKILL.md), and verify the subscription.
- Evaluate every finding. Address applicable feedback and explain declined changes; a PR with unaddressed feedback or conflicts is not ready.
- When ready, loudly alert the CODEOWNERS and the agent that spawned you on Agent Relay.
- Keep related older PRs moving by contacting their author agent; if unavailable, escalate to the CODEOWNERS or layered owner.
