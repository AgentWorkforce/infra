# Agent Relay Cloud to AWS production: readiness and migration plan

Status: assessment on 2026-12-16. This document authorizes no production change or user move. It separates repository capability from observed production state. No customer content, credentials or production database was read. `aws configure list-profiles` returned no configured profile for this session, so no production account query was attempted.

## Production inventory

The intended account is `agentrelay-prod`, region `us-west-2`, EKS cluster `agent-relay-prod` (coordinator's assignment). **Not verified in the account:** cluster reachability, deployed services and versions, public hostnames, ingress/WAF policy, tenancy setting, enabled sign-in methods, backups, restore history, and whether real users are present. The coordinator reported that `https://app.agentrelay.com` did not answer from their laptop on 2026-12-16. A read-only `dig +short app.agentrelay.com` lookup from this machine on the same date returned no records. This does not identify the intended production hostname; it is **not verified**. Resolve it from the live ingress and DNS inventory with layered-infra-ops before publishing any URL. Chart defaults are not proof of deployed values.

The [AWS installation guide](../enterprise-aws-install.md) states that its complete AWS installation still lacks a release-approved Sessions Pipeline image and full application acceptance run. That statement is about the documented customer installation, not a live observation of this production account. The [application proof](../terraform-helm-application-proof.md) tracks the release evidence and gaps. An existing migration owner or plan is **not verified**; layered-infra-ops and layered-control were asked to identify one before this plan is used.

## New sign-up readiness

| Check | Repository evidence | Production result |
| --- | --- | --- |
| Many organizations and personal organization on sign-in | [Control tenancy documentation](https://github.com/AgentWorkforce/relay-control/blob/main/docs/identity.md#tenancy): `SELFHOST_TENANCY=multi` is required for Cloud import; `SELFHOST_PERSONAL_ORG_ON_SIGNIN` defaults on in multi mode. | Both live settings and first-sign-in behavior **not verified**. |
| Sign-in and email | [Control identity documentation](https://github.com/AgentWorkforce/relay-control/blob/main/docs/identity.md) describes OIDC and other providers; [AWS guide](../enterprise-aws-install.md) requires configured SSO and first-user acceptance. | Providers, email delivery and invitation flow **not verified**. |
| Abuse controls | Ingress chart paths are in [EKS values](../../charts/agent-relay/values.yaml) and [GKE template](../../charts/agent-relay/templates/gke-ingress.yaml); the GKE template optionally attaches Cloud Armor. | Live WAF, rate limits and unauthenticated route policy **not verified**. |
| History and analysis | [Chart inventory](../repository-guide.md#charts) contains summary, metadata and status workers. The [AWS guide](../enterprise-aws-install.md) still calls for an accepted Sessions Pipeline image. | Worker health, summary output and analysis coverage **not verified**. |
| Desktop | [AWS guide](../enterprise-aws-install.md) requires a signed customer profile, correct origins and update feed. | A Desktop connection to the production host **not verified**. |
| Recovery and alerts | [AWS guide](../enterprise-aws-install.md) requires an isolated restore for the exact release. | Backup schedule, alerts, restore test and response ownership **not verified**. |

**Conclusion:** do not invite strangers to sign up yet. Prove the live items above, including a synthetic account through email, Desktop, one session summary and alerting. Treat repository defaults as design evidence only.

## What a move contains

[Control's importer](https://github.com/AgentWorkforce/relay-control/blob/main/scripts/cloud-import/README.md) copies identity rows from Cloud to Control in a repeatable, organization-scoped process. It preserves source IDs and maps users, organizations, workspaces, memberships, invites, agent identities, fleet claims, supported GitHub connections and selected coding-agent metadata. Migrations 0056–0063 add metadata, Desktop/fleet fields, credential and security support and the owner-only import ledger. Its optional credential copier reads Cloud's credential store and writes Control-encrypted credentials. The [independent verifier](https://github.com/AgentWorkforce/relay-control/blob/main/scripts/cloud-import-verify/README.md) runs the importer against synthetic local PostgreSQL fixtures and checks thirteen mapped tables, ledger and credential convergence. A live production import or full application smoke is **not verified**.

The importer deliberately omits browser and bearer sessions, refresh tokens, device codes, CI tokens, OIDC subjects, MCP OAuth grants and billing. Everyone must sign in again; connectors need authorization again, and billing needs a separate product decision. Open invitation links must be reissued. The [Cloud bridge](https://github.com/AgentWorkforce/relay-control/blob/main/docs/identity.md) from migration 0083 can give an already imported user a new Control browser session from a short-lived Cloud assertion during an approved cutover window; it is default off and creates no user or organization.

The importer is an **identity** migration. Session transcripts, summaries, analysis/indexes, Relaycast message history and any other data stores need their own inventories, copy contracts, reconciliation and restore tests. Coverage for MCP connections beyond the documented credential and GitHub mapping, Desktop server/profile/update-feed changes, external integrations and billing migration is **not verified**. An organization is not ready to move until each of these has an owner and an explicit keep/copy/re-authorize decision. Do not infer that the Cloud bridge transports data.

## Product gap inventory

Relay Share and Relay Connect are being implemented separately and are not verified in the live AWS deployment. A user who shares a public session link or joins an external Relay Connect room would lose that workflow if cut over before equivalent service and edge routes pass acceptance. Cloud-specific billing and MCP OAuth grants are explicitly outside the identity import, affecting paying users and people with connected tools. The status of other Cloud-only features per user cohort is **not verified**; collect a feature-use inventory before selecting an external cohort. [Importer exclusions](https://github.com/AgentWorkforce/relay-control/blob/main/scripts/cloud-import/README.md#deliberately-not-migrated) are the minimum known gaps.

## Recommended sequence and rollback

1. Have layered-infra-ops record read-only live inventory: DNS/ingress, immutable image and chart versions, active tenancy and sign-in settings, backup/alert evidence, and aggregate user presence. Check that the current owner has no overlapping plan. No customer records need to be opened for this inventory.
2. Qualify one internal workspace first. Snapshot the source and target; use the importer plan and dry run with a read-only Cloud source and isolated target. Review count-only verifier output and every skip reason. Build separate reconciliation for sessions, summaries, Relay identities/messages, integrations and billing.
3. With Khaliq's explicit approval for the named internal workspace, perform a bounded cutover in a maintenance window. Verify sign-in, Desktop reconnect, Relay messaging, history and summary reads, connector reauthorization and a new write. Keep Cloud available and read-only for the cohort until parity is accepted. Roll back client/DNS routing to Cloud if checks fail; stop target writes, preserve both snapshots and reconcile any target-only writes before retry. The importer is one-way; do not run it again after users edit Control data ([importer re-run warning](https://github.com/AgentWorkforce/relay-control/blob/main/scripts/cloud-import/README.md#re-runs-and-reconcile-freeze-delta-flip)).
4. After the internal move and recovery exercise pass, prefer **new sign-ups first** in AWS: no historical data copy, but still require the sign-up readiness checks above and an approved production routing/enablement change. Then migrate existing users in small cohorts by organization, starting with users whose feature inventory shows no gaps. Verify count-only reconciliation and user-facing acceptance at every cohort; retain a tested return path to Cloud until each cohort is closed.

Khaliq's approval is required before any production apply, deploy, DNS/IAM/secret change, real database migration/import, public sign-up enablement, internal or external user move, or irreversible Cloud shutdown. Code review and a plan do not grant those approvals.

## Decisions for Khaliq

1. **Migration owner:** assign layered-infra-ops to own the production runbook with layered-control as data owner, unless an existing owner is identified.
2. **Pilot:** select one internal workspace only after the live inventory and backup/restore evidence are complete.
3. **Order:** qualify new sign-ups after the pilot, then migrate existing users in bounded cohorts.
4. **Feature parity:** require Relay Share/Connect and any cohort-used integrations before moving users who depend on them.
5. **Cutover gate:** approve each named production cohort and its rollback window only after a reviewed count-only plan, dry run, and acceptance checklist.
