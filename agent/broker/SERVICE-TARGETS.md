# Main read-only service targets

Khaliq requested the main Neon and Supabase projects identified from session
history (2026-11-29). These are reviewed configuration candidates, not evidence
that an OAuth grant or live gateway has been activated.

| Service | Project | Identifier | Evidence |
|---|---|---|---|
| Neon | Agent Relay Cloud | `divine-snow-84812652` | Nov 28 Cloud and Infra inventories; Cloud production references continued that day |
| Neon | Company Brain | `noisy-bonus-74952523` | Same inventories and dedicated Company Brain design |
| Neon | Skip | `late-frog-95274253` | Same inventories; present, but current runtime ownership needs verification |
| Supabase | sessions | `pyamkrhoyszgzirqqffq` | Nov 26 active inventory and Nov 27 production ingest-GC binding |
| Supabase | agentrelay-control | `dxlocfiqgejgsobkckun` | Nov 26 active inventory and production Cloud/Control identity mappings |

Neon `metadata-read` covers Cloud and Company Brain. Skip has its own explicit
profile because its current runtime relevance is less certain. Each profile
still returns only the gateway's curated metadata and permits no mutation.

Neon evidence: [Cloud inventory](https://agentrelay.com/cloud/dashboard/sessions/49d92eb8-43dc-4d15-a2f9-230f382e42d5?source=claude),
[independent Infra inventory](https://agentrelay.com/cloud/dashboard/sessions/3a587f3a-eb5c-44f9-b4cd-1ba3e9c5f363?source=claude),
[Company Brain design](https://agentrelay.com/cloud/dashboard/sessions/ae7ab59b-bb72-4343-8e19-a03febdd246c?source=claude).
Bounded indexed excerpts were available; context retrieval for three sessions
returned session-not-found, so full transcripts were not independently read.

Supabase evidence: [Nov 26 inventory and runtime metadata](https://agentrelay.com/cloud/dashboard/sessions/01a2164f-3801-78c3-a2fb-91652b700846?source=codex),
[Cloud migration runtime mapping](https://agentrelay.com/cloud/dashboard/sessions/980df63d-8e2c-4e41-a078-fce4fc7c3962?source=claude),
[production GC owner decision](https://agentrelay.com/cloud/dashboard/sessions/grok-bot-d23974eea4803263-2026-11-28?source=grok-bot).

Excluded by default: unrelated Neon app projects (SportsPerformanceLive,
Notes Number, Scout, HoopSheet); Supabase `sessions-dev`, identity dry-run,
`relayhistory-legacy`, and the older benchmark target named `Agent Relay`.
Exclusion is not a claim that these projects were deleted or retired.

No parent service credential belongs in these files. The local Supabase
credential-presence checks were negative; no dedicated read-only OAuth grant
was established. An existing desktop Neon OAuth credential could not prove
live access to these projects, so it was not copied to the broker.
