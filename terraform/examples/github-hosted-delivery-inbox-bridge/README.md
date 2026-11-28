# Hosted: relayhistory-cloud `DELIVERY_INBOX_BRIDGE` (GitHub environment variable)

The old-desktop inbox bridge's org list (relayhistory-cloud `docs/delivery-inbox-bridge.md`) is a GitHub
Actions variable in the `production` environment of `AgentWorkforce/relayhistory-cloud`. The production
deploy workflow passes it to the Worker. This root makes that variable a Terraform-owned value, so the list
changes only by a reviewed tfvars change and a plan, never by `gh variable set` or the GitHub UI.

**Scope:** this variable only. It does not own the `INBOX_BRIDGE_S3_*` variables, the bridge secrets, the
bridge IAM principal, the bucket wall or ingest-edge's `HISTORY_UPLOAD_DIRECT_ALLOWLIST`. Each of those keeps
its own owner and approval.

**Applying deploys nothing.** The Worker reads the new list only at the next production deploy of
relayhistory-cloud, a separate step with its own approval.

## Values stay private

Org ids are never committed. `mode`, `orgs` and `witness_ttl_seconds` come only from private tfvars (CI
configuration). `mode` has no default, so a missing private input fails the plan instead of turning the
bridge off. The resource value is marked sensitive, so plans and CI logs never print org ids. Review a plan
with the `summary` output: mode, org counts by basis, and the value's sha256.

## Adopting the live list (first apply)

1. Write the private tfvars from the live value, **unchanged and in the same order**, every org with
   `basis = "baseline"`. Copy the live witness lifetime, if one is set.
2. Plan. With `import_existing = true` (the default) the only planned action is the import, with no
   update. The value is rendered compact, in the live key order (`version`, `mode`, `orgs`,
   `witnessTtlSeconds`), so a faithful tfvars renders the same bytes. Confirm `summary.value_sha256` equals
   the sha256 of the live value. Any update in the plan means the tfvars do not match: fix the tfvars, never
   the live value.

## Membership is checked against the live list

The authoritative baseline is `live_baseline_value`, the live variable's value. It is a sensitive, required input
with no default, and only the protected CI plan job sets it (see "CI contract"). The root never trusts the private
tfvars' own labels. The baseline must be a supported bridge document, or the plan is refused:

- `{"version":1,"mode":"off"}` with exactly those two keys; or
- `{"version":1,"mode":"on","orgs":[...]}`, where `orgs` is a JSON array (an object is refused, since its values would otherwise iterate like a list), non-empty, and every entry is a segment string,
  with an optional `witnessTtlSeconds` that is a whole number from 14 to 30 days.

A missing or empty baseline, an unknown mode, `on` without orgs, another version, an unknown key, or valid JSON that
is not such an object are all refused (tested).

Against that list:

- **Addition:** any proposed org not in the live list, whatever it is labeled. It must be `basis = "wave"` with
  evidence. A new org labeled `baseline` refuses the plan.
- **Baseline:** an org labeled `baseline` must actually be in the live list.
- **Removal:** any live org missing from `orgs`. It must be listed in `approved_removals` with evidence. A
  partial list without that refuses the plan. An approved removal must name an org that is really being removed.

The `summary` output adds `addition_count` and `removal_count`. Messages never name an org.

## CI contract (the baseline input)

- **Plan job:** runs in this root's protected environment. It fetches exactly one variable through GitHub's
  single-variable REST endpoint,
  `GET /repos/AgentWorkforce/relayhistory-cloud/environments/production/variables/DELIVERY_INBOX_BRIDGE`. It does not
  use the list endpoint, and the provider's `github_actions_environment_variables` data source, which reads every
  environment variable into state, is not used. The job passes the exact bytes as the last `-var-file`, masked,
  and writes their sha256 into the write-once plan manifest. Private tfvars may not set `live_baseline_value`.
- **Apply job:** re-fetches the variable the same way and refuses unless its sha256 equals the manifest's. The
  live list cannot change between the reviewed plan and the apply.
- **Who can set the input:** nobody else. There is no default and no test or override input, and the root is
  applied only through this workflow.
- **Tests:** pass the input directly.

## Adding an org (a wave)## Adding an org (a wave)

Append the org (never reorder or drop baseline entries in the same change) with `basis = "wave"` and
`evidence`, a private receipt reference with no customer name. The validation refuses a wave entry without
evidence. The receipt must show every prerequisite in relayhistory-cloud's runbook, section 5:

- sessions-pipeline decision 0005: turns path `neon`, Worker HTTP admission stopped, admission queue
  drained, fence, revision (4096 layout, `--verify` passed) and ownership backfills complete;
- the org's fence-authority marker written;
- `UPLOAD_CONSENT_REQUIRES_INGEST` off, and the org's upload consent confirmed;
- ingest-edge `HISTORY_UPLOAD_DIRECT` at `allowlist` or `on`, with the org (or its workspaces) admitted.

If any item is unknown, the org is not added. Removing an org (listed in `approved_removals` with evidence), or
setting `mode = "off"` (every live org then needs an approved removal), is the rollback path. It takes effect at
the next deploy.

## Validation (mirrors the runtime parser and the deploy check)

- `mode` is `on` or `off`. `on` needs at least one org; `off` takes no orgs and no TTL (the parser accepts
  exactly two keys).
- Each org id is one key segment, `^(?!\.)[A-Za-z0-9._-]{1,128}$`, with no duplicates.
- `witness_ttl_seconds` is a whole number from 14 to 30 days, or null for the Worker's 14-day default.
- The value is at most 4096 bytes. The environment must be `production`, the only stage the deploy allows.

## Running it

Through CI only: `.github/workflows/hosted-delivery-inbox-bridge.yml` runs `scripts/hosted/delivery-inbox-bridge-ci.sh`,
which implements the CI contract above. It is the same plan, write-once plan store, and apply-the-exact-plan flow as
the hosted roots:

- **Environment check:** a step before any token or AWS credential. Both environments must have a custom branch
  policy with `main` as the only branch. The apply environment's only required reviewer must be `khaliqgant`.
- **Plan** (`hosted-bridge-plan`, App `bridge-plan` with Environments read):
  - fetches only `DELIVERY_INBOX_BRIDGE`, and masks it and every org id;
  - passes the exact fetched bytes as the **last** `-var-file` (`{"live_baseline_value": ...}`, built with
    `jq --rawfile`), so nothing can override them and trailing newlines survive. Private tfvars that set
    `live_baseline_value` are refused;
  - plans against state key `hosted/delivery-inbox-bridge.tfstate`, with the private tfvars from an SSM
    SecureString;
  - runs `gate/bridge_gate.py`;
  - writes the plan, its text and a manifest once. The manifest holds the plan sha256, the baseline sha256, the
    commit, the workflow and the tfvars version.
- **Gate:** the only change allowed is `github_actions_environment_variable.delivery_inbox_bridge`. Its adoption
  must be a pure no-op import; once it is in state, an in-place update of `value` is also allowed. Anything else
  refuses the plan, including an import of any other resource, even a no-op one, and an import combined with an
  update.
- **Apply** (`hosted-bridge`, App `bridge-apply` with Environments write). It verifies, in order:
  - the manifest;
  - that the selected run attempt is a successful dispatch of this workflow on main at this commit;
  - the plan digest;
  - the re-fetched baseline digest, refusing on a mismatch.

  It then re-runs the gate, claims a one-attempt marker, and applies exactly the saved plan.
- **Tests:** `scripts/hosted/tests/bridge-smoke.sh` (offline stubs) and `gate/test_bridge_gate.py`.

**Not provisioned (code only; needs Khaliq's credential go):**

- the GitHub Apps `bridge-plan` and `bridge-apply` and their secrets;
- the two environments and their protections;
- the SSM tfvars parameter;
- the OIDC roles `BRIDGE_PLAN_ROLE_ARN` and `BRIDGE_APPLY_ROLE_ARN`. They are a TODO for the bootstrap root
  (`aws-hosted-session-pipeline-ci`), which this change does not edit.

Until then, nothing is imported or applied.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.7 |
| github | >= 6.2, < 7.0 |

### Providers

| Name | Version |
| ---- | ------- |
| github | >= 6.2, < 7.0 |

### Resources

| Name | Type |
| ---- | ---- |
| [github_actions_environment_variable.delivery_inbox_bridge](https://registry.terraform.io/providers/integrations/github/latest/docs/resources/actions_environment_variable) | resource |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| live\_baseline\_value | The live DELIVERY\_INBOX\_BRIDGE value: the authoritative baseline that membership changes are checked against. Set only by this root's protected CI plan job, which fetches exactly this one variable through GitHub's single-variable REST endpoint and records its sha256 in the write-once plan manifest; the apply re-fetches it and refuses on a digest mismatch (README, "CI contract"). No default: a missing baseline fails the plan. | `string` | n/a | yes |
| mode | "on" bridges the listed orgs; "off" keeps the bridge deployed and bridges none. No default: the value comes from private tfvars only, so a missing input fails instead of turning the bridge off. | `string` | n/a | yes |
| approved\_removals | Orgs to drop from the live list (private tfvars only). Each needs evidence: a private receipt reference for the approved removal. Any live org missing from orgs and not listed here refuses the plan. | ```list(object({ id = string evidence = string }))``` | `[]` | no |
| environment | GitHub Actions environment that holds the variable. Only production may carry a bridge list (the deploy refuses other stages). | `string` | `"production"` | no |
| import\_existing | Adopt the existing variable into state on the first apply instead of creating it. | `bool` | `true` | no |
| orgs | The bridged orgs, in list order (private tfvars only; org ids never go in this repo). basis records why each org is listed: "baseline" for an org already in the live list when this root adopted it, or "wave" for an org added later. A wave entry needs evidence: a private receipt reference (no customer names) for that org's sessions-pipeline decision 0005 checklist and its consent check. | ```list(object({ id = string basis = string evidence = optional(string) }))``` | `[]` | no |
| owner | GitHub organization that owns the repository. | `string` | `"AgentWorkforce"` | no |
| repository | Repository whose deploy workflow reads the variable. | `string` | `"relayhistory-cloud"` | no |
| witness\_ttl\_seconds | Optional witnessTtlSeconds, 14 to 30 days. Null omits the key and the Worker uses its 14-day default. | `number` | `null` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| summary | Non-identifying summary for plan review: mode, org counts by basis, additions and removals against the live list, and the value's sha256 (compare with the live value's digest). Org ids are never output. |
<!-- END_TF_DOCS -->
