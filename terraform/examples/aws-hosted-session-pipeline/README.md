# examples/aws-hosted-session-pipeline

The hosted session pipeline's AWS wiring, moved from the relayhistory-pipeline Alchemy stack
(`stacks/aws/session-pipeline.ts`) into Terraform. Terraform/OpenTofu is the single reconciler. The code is
public; **every hosted value comes from private tfvars** (an SSM SecureString read by CI) and is never
committed. Self-hosted installs do not use this root. They run the sessions pipeline on the `agent-relay`
Helm chart, or optionally on `modules/aws/functions` or `modules/gcp/functions`.

## What it manages

| Piece | Notes |
|---|---|
| SQS `session-events` and its DLQ (module), with both queue policies (here) | Old stack values: delay 30 s, visibility 1800 s (an input), wait 20 s, 4 days, 8 receives, DLQ 14 days, SSE |
| Event source mapping (module) | batch 10, window 20 s, partial batch failures; `max_concurrency` from tfvars |
| EventBridge rules and targets | reconcile and brief in the module; the optional groups here (`optional_schedules`) only where declared |
| Lambda invoke permissions | one per rule plus the role's self-invoke; statement ids from tfvars (Alchemy generated them) |
| Three alarms | live names and descriptions, actions disabled |
| Pipeline secret container and its policy | the value is set out of band and never read here |
| Execution role, inline policies and attachments | imported as-is; every field comes from tfvars |
| Session read API outcome alarm (new, **off by default**) | `read_api_outcome_alarm`: three log metric filters on the read API's log group, one actionless metric-math alarm and one actionless init-failure alarm; see below |
| Transcripts bucket notification, bucket policy and KMS key policy | the pipeline's own statements are rendered here; every other statement (other stacks, TLS and encryption denies, the **ingest-edge cross-account grants**) comes verbatim from tfvars |

**One module.** The queues, the event source mapping and the reconcile and brief rules come from
`modules/aws/functions` in adopt mode (`existing_function_name`), the same module self-host uses. Its
`schedule_description_prefix` keeps the live rule descriptions. The pieces whose live texts or statement ids
differ from the module's (queue policies, invoke permissions, alarms), the secret, the role and the bucket and key
policies are declared here, with the module's own copies switched off. When the function moves here in phase 2,
these converge into the module one reviewed knob at a time.

`aws_s3_bucket_notification` owns the bucket's whole notification configuration. `other_notifications` carries
every other live target verbatim (queues, functions, topics, EventBridge). Anything missing there would be removed,
and the gate refuses that plan.

Not yet: the function itself (phase 2, once the pipeline publishes a pinned artifact for Terraform to deploy),
the upload-inbox stack, the Cloudflare ingest Worker and the rest of `stacks/aws`.

## Overlap alerts (off by default)

Mirrors `stacks/aws/session-pipeline.ts` at relayhistory-pipeline `00bef884960f5b9f792c75202be3f22ea30ca594`.
Omitting `optional_schedules.overlapAlerts` adds no rule, target or invoke permission. Setting it to `false`
declares a disabled minute schedule and its invoke permission, without adding object grants. The rule uses
`<name_prefix>-session-overlap-alerts`, target `session-pipeline` and input `{"overlapAlerts":true}`. Its private
live permission statement id uses the `overlap_alerts` key in `import_ids.permission_statement_ids`; active invoke
statement ids must be unique for this function. Its
per-resource tags use `schedule_overlap_alerts`.

Set both `overlap_alerts = true` and `optional_schedules.overlapAlerts = true` to mirror the enabled source
setting. This adds the pipeline role's S3 GetObject/PutObject grant only on `overlap-alerts/v1/*`, and its
KMS GenerateDataKey/Decrypt grant restricted to the same object encryption context, regional S3 ViaService
and caller account. The existing unconditional bucket ListBucket grant remains unchanged. No delete or
tenant-session object grant is added. The function's `OVERLAP_ALERTS_*` settings remain in the existing
private environment map or its current writer; this switch does not populate them.

This is composition support, not activation. Inputs must match live for an import-only adoption. If these
resources do not exist yet, their import blocks fail during planning before the gate receives a saved plan.
The adoption gate also refuses any plan proposing resource creation. Only include groups that already exist
for import; creating missing resources requires a separate approved workflow.
Enabling the lane or adding its policy statements needs a separate reviewed plan and owner approval;
the CI workflow, IAM executor permissions and gate allowances are unchanged.

## Session read API outcome alarm (off by default)

Ported from relayhistory-pipeline `stacks/aws/session-read-api.ts` (518696c5), where it never landed. The read API
answered almost every replay request 501 `session_partial` for weeks with zero Lambda errors, so nothing alarmed.
This counts the outcome instead:

- `<function>-replay-requests` counts the read API's per-request "session read" line on GET
  `/v1/sessions/:sessionId/events` (`duration_ms >= 0` skips the handlers' reason lines, so each request counts once);
  `<function>-replay-unavailable` is the same line with status 501 or 503. Namespace `<name_prefix>/session-read-api`.
- `<function>-outcome` fires when `IF(FILL(requests, 0) >= min, 100 * FILL(unavailable, 0) / requests, 0)` is
  greater than the threshold over one window (defaults 50%, 30 minutes, at least 20 requests). Missing data is not
  breaching. It has **no action**: there is no approved destination, so it exposes ALARM state only.
- `<function>-init-failed` (filter on the handler's own `read api init failed` line) fires at one or more in the same
  window. A failed init answers 503 before the request middleware, so no `session read` line exists and the outcome
  ratio cannot see it; Lambda `Errors` does not count it either. No action, like the outcome alarm.
- Only the Lambda's replay traffic: dashboard and MCP reads served by the session read Worker need their own signal.

`read_api_outcome_alarm = null` (the default) plans nothing, so the import-only adoption plan is unchanged. Setting it
plans five creates (three filters, two alarms), which the zero-diff gate refuses in both modes today: enabling it needs its own reviewed gate
change and plan after adoption, and is never part of an import. `tests/hosted.tftest.hcl` pins the rendered strings;
`tests/test_read_outcome_alarm.py` evaluates those exact strings locally (a filter subset and a metric-math subset,
not CloudWatch).

## First run: import, then apply only an approved plan

The import blocks (`imports.tf`) bring every live resource into state. The rule (Khaliq, #owner-decisions
252475473259192320 and 252484218791096320): import and apply only through infra CI, and the adoption plan is
**import-only**. Every resource is imported unchanged, with no attribute change at all: the ESM cap stays 20 and the
events queue visibility timeout stays 1800 s, both equal to live in the private tfvars. `gate/zero_diff_gate.py`
enforces it on `terraform show -json` with `--import-only`. That mode refuses every `--allow`, every
create, update, replace or delete, and a plan with no import:

```sh
python3 gate/zero_diff_gate.py plan.json --import-only \
  --expect module.pipeline.aws_sqs_queue.events:visibility_timeout_seconds=1800 \
  --expect module.pipeline.aws_lambda_event_source_mapping.events:scaling_config.0.maximum_concurrency=20
```

In import-only mode every managed resource change must be an import with no change (nothing already in state), and
each `--expect` resource must be among those imports with exactly that value before and after. The workflow pins
`IMPORT_ONLY=true` and these two expectations in its own text; they are not environment variables, and the runner
refuses to start without `IMPORT_ONLY`. `GATE_ALLOW` must be empty. Any difference means the private tfvars do
not equal live; the fix is in the tfvars, never in the live resource.

Alchemy ownership handoff (relayhistory-pipeline): the sessions-prod `bin/96bulls up` freeze starts before the plan
dispatch and holds through the apply. After a verified successful apply, the adopted resources are removed from Alchemy
state (no destroy) and the deploy guard is verified; only then is the freeze lifted.

## Protected indexer queue delay

On reviewed main, dispatch `hosted-session-pipeline` with
`mode=plan-indexer-queue-delay`. The plan job uses the existing protected
plan environment. It sets the target to 10 seconds after loading private
tfvars. The gate accepts only
`module.pipeline.aws_sqs_queue.events:delay_seconds=30->10` in place.
Pending imports, unrelated changes and drift are refused. The mapping cap
operation is separate.

The queue must be in Terraform state under the existing writer handoff.
Return the main revision, plan run ID, SHA-256 and sanitized one-field diff
for owner review. Keep the saved plan in the private plan store. Infra Ops
uses `mode=apply-indexer-queue-delay` with that run ID and approved digest.
The protected apply role needs existing `sqs:SetQueueAttributes` permission
on the exact queue. Apply checks the environment approval and operation
binding before it consumes the saved plan.

Record indexing latency and DLQ depth before the change. If either rises,
Infra Ops uses `mode=plan-indexer-queue-delay-rollback` to plan the exact
10-to-30 update. Use `mode=apply-indexer-queue-delay-rollback` with that
reviewed reverse plan and read back 30. Each direction rejects a saved plan
from the other direction.

Before a later operation on a different field, check that its private
input for `delivery_delay_seconds` agrees with the live queue. The
unrelated-diff gate refuses a plan that would also change the delay.

## Protected indexer mapping cap

Dispatch `operation=raise-indexer-cap` with `mode=plan` on reviewed main.
The workflow pins one in-place update to the event source mapping's
maximum concurrency from 20 to 25. It supplies the target after the
private tfvars. The gate refuses pending imports, unrelated changes and
drift. Use the queue-delay modes with the default `adopt` operation.

Confirm zero-diff adoption and the writer handoff, a live cap of 20,
`DelaySeconds=30`, and function and account concurrency headroom before
planning. Include current DB lock waits, available connections, and CPU
headroom in the pre-plan evidence. Production apply stays on hold until
Infra Ops and the owner review that evidence. Return the run ID, main SHA,
digest and exact one-field diff to Infra Ops. A protected apply uses
`mode=apply` with `operation=raise-indexer-cap`, the exact saved plan and the
protected apply role provisioned in the `indexer-mapping` scope from
[#663](https://github.com/AgentWorkforce/infra/pull/663). Attach the approved
bootstrap run and a receipt showing the protected environment's apply role
has the exact mapping grant. Both directions use that scope. The broader
`full` role is outside the approved cap scope.

Infra Ops reads back the mapping as `Enabled` at 25, confirms the queue
delay, and compares backlog, indexing latency, throttles, downstream lock
waits and DLQ depth with the pre-change baseline. Before the first raise,
record the rollback operator's assignment.
When the watcher calls rollback after any 55P03 or 57014 error or two
consecutive pointer-publish p95 samples above five seconds, dispatch
`operation=rollback-indexer-cap` with `mode=plan` on reviewed main.
It requires an in-place 25-to-20 update to the same mapping. Infra Ops
reviews the run and digest and uses the same operation with `mode=apply`
after owner approval, then reads back 20. Forward, rollback and queue-delay
plans are bound to their own operation and can't be interchanged.

After the verified change, use a reviewed follow-up to align the private
`max_concurrency` input and the workflow's pinned adoption expectation
with the confirmed live baseline of 25 after the raise or 20 after
rollback. Subsequent adopt plans require that alignment.

## Function environment (off by default)

`function_environment.tf` lets this root own the session-pipeline function's **environment variables** and nothing
else (#owner-decisions 252490231752855552), so a flag such as `SEARCH_INDEX_SKIP_CURRENT_ENABLED` ships through CI.

- **Off by default.** `manage_function_environment = false` leaves the function exactly as the pipeline deploy owns
  it.
- **Adoption is an import with no change**, into an already-adopted root. The workflow runs it as an incremental
  adoption: a reviewed edit swaps the pinned `GATE_EXPECT` for
  `GATE_INCREMENTAL=aws_lambda_function.pipeline[0]`. The gate then requires that one resource to be a no-op import,
  and every other resource to be an unchanged no-op already in state.
- **The private map.** `function_environment` must equal the live variables. It is `sensitive`, so it is redacted
  in plan output and CI logs. Each tfvars line is masked separately, so a multi-line value never reaches the log raw.
  The values **are** stored in the saved plan and in state, both SSE-KMS in the private state bucket, readable only
  by the CI roles and account administrators.
- **The push-summary queue URL.** Creating `briefs_queue` does not add `SESSION_BRIEF_QUEUE_URL` to the
  function's environment. With `manage_function_environment = true`, include it explicitly in the private
  `function_environment` map, using the resolved `briefs_queue_url` output from the applied Terraform state,
  read by an operator with approved access after the queue's separately approved creation. Plan artifacts can
  contain an unknown output and are not proof of that resolved URL. Preserve every other live variable except
  `SEARCH_INDEX_SKIP_CURRENT_ENABLED`, whose live value is represented by `search_index_skip_current_enabled`
  instead of a map entry. That input renders the literal `"true"` when enabled and omits the variable when false.
  If the live environment explicitly stores `"false"` or another value for that flag, keep environment management
  off: the current input cannot preserve that value unchanged. Resolve that representation in a separately reviewed
  compatibility change before adoption. Queue creation and environment adoption remain separate plans: adopt the
  live environment unchanged first, then propose the URL change with its own reviewed gate allow and approval.
  Keep the briefs event source mapping disabled until consumption is separately approved. When environment
  management is off, the pipeline's existing environment writer owns this variable until the code-only handoff.
- **Everything else is ignored.** Every other function attribute is in `ignore_changes`: code, runtime, handler,
  memory, timeout, role, layers, VPC, logging and tags.
- **Never created or destroyed.** `prevent_destroy` blocks destruction. The `import_existing` precondition only
  checks the switch. A real create is refused by the import itself (the plan adopts the existing function), the gate
  (any create refuses), and IAM (the apply role is denied `lambda:CreateFunction`).
- **skipCurrent** is its own input, `search_index_skip_current_enabled`, default false. It needs
  `SEARCH_INDEX_ENABLED = "1"` and may not be set inside the map. Turning it on is a separate, separately approved
  plan: the workflow's pinned `IMPORT_ONLY` and `GATE_ALLOW` change in a reviewed PR for it.
- **Dual ownership.** Before enabling, the pipeline deploy must become code-only: `update-function-code` of a
  pinned artifact, as the 2026-11-28 12:10 PM PT deploy did. It must no longer apply the function through Alchemy,
  which re-renders the environment. Until then, keep it off.
- **Drift and the writer handoff.** The gate refuses any `resource_drift`: an environment changed outside Terraform
  refuses the plan, even if the configuration matches. A recheck of the saved plan cannot see a write that lands
  after planning, so every other environment writer stays frozen from the plan dispatch through the apply. That
  means no `bin/96bulls up` and no console, CLI or Alchemy configuration writes. The relayhistory-pipeline freeze
  operator confirms the freeze before the plan and releases it after the verified apply, as for the queue adoption.
- **CI permissions.** The plan role reads the function's configuration. The apply role's `full` scope gets
  `lambda:UpdateFunctionConfiguration` on this function and an explicit deny on `UpdateFunctionCode`,
  `PublishVersion` and `CreateFunction`. IAM cannot restrict which configuration field changes; the gate's exact
  allow does. Moving the apply role to `full`, or adding that statement through the bootstrap CI path, is an IAM
  change with its own approval.

## CI

`.github/workflows/hosted-session-pipeline.yml` runs `scripts/hosted/session-pipeline-ci.sh`. A **plan** dispatch reads
the tfvars from SSM (by version), plans, runs the gate, and writes the saved plan, its text, the gate report and a
manifest to the state bucket once. An **apply** dispatch (protected environment) takes the plan run id and SHA-256,
refuses unless that plan passed the gate, re-reads the tfvars at the planned version, re-runs the gate and applies
exactly that plan, once. The repository is public, so the log shows addresses, actions, digests and the verdict only.
If Terraform exits before producing a saved plan, the job summary shows
the error category and static resource address or block when available.
Full diagnostics go to the private plan store. Failed plans have no digest
for review or apply.
`IMPORT_ONLY=true` and `GATE_EXPECT` are pinned for adoption. Both queue delay directions
use `IMPORT_ONLY=false`, empty adoption expectations, and the exact `GATE_ALLOW` derived from the pinned queue target.
Adoption apply refuses queue plans. An apply also requires the plan's manifest to name
this plan run, match this commit, workflow, `IMPORT_ONLY` and `GATE_EXPECT`, and the selected attempt of that run to be
a successful `workflow_dispatch` of this workflow on `main` at this commit. Before any AWS credentials are assumed, each job
checks its GitHub environment (see the bootstrap README).

## Tests

`terraform test` (mocked provider, `import_existing = false`) checks rendering. `python3 -m unittest discover
-s gate` checks the gate, and `scripts/hosted/tests/smoke.sh` checks the CI script with stub binaries. Only a CI plan against the live account proves zero changes.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.11 |
| aws | >= 6.0, < 7.0 |

### Providers

| Name | Version |
| ---- | ------- |
| aws | >= 6.0, < 7.0 |

### Modules

| Name | Source | Version |
| ---- | ------ | ------- |
| function\_environment | ./function_environment | n/a |
| pipeline | ../../modules/aws/functions | n/a |

### Resources

| Name | Type |
| ---- | ---- |
| [aws_cloudwatch_event_rule.schedule](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_event_rule) | resource |
| [aws_cloudwatch_event_target.schedule](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_event_target) | resource |
| [aws_cloudwatch_log_group.pipeline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_metric_filter.read_init](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_metric_filter) | resource |
| [aws_cloudwatch_log_metric_filter.read_outcome](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_metric_filter) | resource |
| [aws_cloudwatch_metric_alarm.backlog_age](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.briefs_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.dlq_not_empty](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.errors](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.read_init](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_cloudwatch_metric_alarm.read_outcome](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_metric_alarm) | resource |
| [aws_iam_role.pipeline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.pipeline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy_attachment.pipeline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy_attachment) | resource |
| [aws_kms_key_policy.transcripts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_key_policy) | resource |
| [aws_lambda_event_source_mapping.briefs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_event_source_mapping) | resource |
| [aws_lambda_function.pipeline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_function) | resource |
| [aws_lambda_permission.pipeline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/lambda_permission) | resource |
| [aws_s3_bucket_notification.transcripts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_notification) | resource |
| [aws_s3_bucket_policy.transcripts](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_policy) | resource |
| [aws_secretsmanager_secret.pipeline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/secretsmanager_secret) | resource |
| [aws_secretsmanager_secret_policy.pipeline](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/secretsmanager_secret_policy) | resource |
| [aws_sqs_queue.briefs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue.briefs_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue) | resource |
| [aws_sqs_queue_policy.briefs](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.briefs_dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.dlq](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_sqs_queue_policy.events](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/sqs_queue_policy) | resource |
| [aws_partition.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/partition) | data source |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| account\_id | The hosted sessions account. The provider refuses any other. | `string` | n/a | yes |
| bucket\_name | The transcripts bucket. | `string` | n/a | yes |
| bucket\_policy\_other\_statements | JSON array of every transcripts-bucket policy statement this root does not render (other stacks' grants, TLS and encryption denies, the ingest-edge cross-account grants), exactly as live. Private: never committed. | `string` | n/a | yes |
| function\_name | The existing session-pipeline Lambda. Its code and environment stay with the pipeline's deploy until it publishes a pinned artifact (phase 2); this root wires everything around it. | `string` | n/a | yes |
| import\_ids | Live identifiers for the first plan's imports. Once in state, the import blocks are no-ops. | ```object({ event_source_mapping_uuid = string secret_arn = string # permission key (reconcile, reconcile_continue, brief, or an optional schedule's) = > live statement id permission_statement_ids = map(string) })``` | n/a | yes |
| kms\_key\_id | The transcripts KMS key (id or ARN). | `string` | n/a | yes |
| kms\_policy\_other\_statements | JSON array of every transcripts-key policy statement this root does not render (key administration, other stacks, the ingest-edge cross-account grants), exactly as live. Private: never committed. | `string` | n/a | yes |
| name\_prefix | Prefix every pipeline resource name carries (the old stack's 96bulls-<stage>). | `string` | n/a | yes |
| region | The hosted sessions region. | `string` | n/a | yes |
| role | The function's execution role, imported into state as-is (Khaliq, 2026-11-27). Every field must equal live, or the plan shows a diff and nothing is applied. | ```object({ name = string path = optional(string, "/") description = optional(string, "") assume_role_policy = string # JSON, as live max_session_duration = optional(number, 3600) permissions_boundary = optional(string) inline_policies = optional(map(string), {}) # name = > JSON policy document, as live managed_policy_arns = optional(set(string), []) tags = optional(map(string), {}) })``` | n/a | yes |
| secret\_name | The pipeline secret container's name. Its value is set out of band and never managed here. | `string` | n/a | yes |
| analysis\_results | Analysis jobs (lane F1): the role may write, version-list and erase analysis results, and get data keys for them. | `bool` | `false` | no |
| briefs\_enabled | The brief schedule's state. Enabling briefs in production needs its own go from Khaliq. | `bool` | `false` | no |
| briefs\_queue | Push-summary queue. create plans the queue, DLQ, policy, alarm and a DISABLED mapping; esm\_enabled turns consumption on (production enablement, held). | ```object({ create = optional(bool, false) esm_enabled = optional(bool, false) max_concurrency = optional(number, 2) batch_size = optional(number, 10) max_receive_count = optional(number, 8) # The contract's producer is the ingest writer: it sends the hint right after the authoritative manifest CAS. # Its sending identities (for example the srv-writer IAM principal) come from the private tfvars. Empty: only the # pipeline role (recovery sweep) can send. Send-only, TLS-only. producer_principal_arns = optional(list(string), []) })``` | `{}` | no |
| bucket\_policy\_id | The bucket policy's Id field, if live has one. | `string` | `null` | no |
| delivery\_delay\_seconds | Session-events queue delivery delay. The adoption baseline is 30 seconds and the protected queue workflow pins each reviewed change. | `number` | `30` | no |
| event\_source\_metrics | Event source mapping metrics\_config, as live (for example ["EventCount"]). | `list(string)` | `[]` | no |
| function\_environment | The function's environment variables exactly as live (private tfvars), excluding SEARCH\_INDEX\_SKIP\_CURRENT\_ENABLED. Redacted in plan output and CI logs; stored in the saved plan and state (SSE-KMS, private state bucket). | `map(string)` | `{}` | no |
| function\_timeout\_seconds | The function's live timeout. The queue's visibility timeout must be at least this. | `number` | `300` | no |
| import\_existing | Plan the first-run imports. true for every real plan; false only for offline rendering tests (mock providers cannot import). | `bool` | `true` | no |
| key\_prefix | Tenant key base under which manifests are written (TENANT\_KEY\_BASE). | `string` | `"96bulls"` | no |
| kms\_policy\_id | The key policy's Id field, if live has one. | `string` | `null` | no |
| layout\_version | Object layout version the pipeline reads (LAYOUT\_VERSION). | `string` | `"v1"` | no |
| log\_group | The function's log group, if it exists and should be managed. null leaves it alone. | ```object({ retention_in_days = number tags = optional(map(string), {}) })``` | `null` | no |
| manage\_function\_environment | Own the session-pipeline function's environment variables here (import as-is first). Requires the pipeline deploy to be code-only; see function\_environment.tf. | `bool` | `false` | no |
| max\_concurrency | Event source mapping MaximumConcurrency. Self-host's module default is 4; the hosted value is set in the private tfvars, equal to live. | `number` | `4` | no |
| optional\_schedules | Optional schedule groups the old stack declared per stage (analysisCache, semanticCopy, analysisJob, bufferedSearchFeed, bufferedErasureDelete, overlapAlerts): key => enabled. Absent keys plan nothing. | `map(bool)` | `{}` | no |
| other\_notifications | Every other live notification on the transcripts bucket, verbatim (for example the upload-inbox queue). aws\_s3\_bucket\_notification owns the bucket's WHOLE notification configuration, so anything live that is missing here would be removed (the gate refuses that plan). | ```object({ queues = optional(list(object({ id = string queue_arn = string events = list(string) filter_prefix = optional(string) filter_suffix = optional(string) })), []) lambda_functions = optional(list(object({ id = string lambda_function_arn = string events = list(string) filter_prefix = optional(string) filter_suffix = optional(string) })), []) topics = optional(list(object({ id = string topic_arn = string events = list(string) filter_prefix = optional(string) filter_suffix = optional(string) })), []) eventbridge = optional(bool, false) })``` | `{}` | no |
| overlap\_alerts | Mirror the old stack's overlapAlerts settings: add its object-root S3/KMS grants. Must equal the overlapAlerts schedule's enabled state. Default off; private environment settings and production activation have separate gates. | `bool` | `false` | no |
| queue\_max\_message\_size | MaximumMessageSize (bytes) of the events queue and DLQ, as live. | `number` | `null` | no |
| read\_api\_outcome\_alarm | The session read API's replay outcome alarm (ported from relayhistory-pipeline stacks/aws/session-read-api.ts at 518696c5): three log metric filters on the read API function's log group, one metric-math alarm on the share of replay requests (GET /v1/sessions/:sessionId/events) answered 501 or 503, and one alarm on handled init failures ("read api init failed", which the share cannot see). null (the default) plans nothing, so the import-only adoption plan is unchanged; setting it is its own reviewed create plan, never part of an import. Neither alarm has an action (no approved destination): they expose ALARM state only. function\_name is the live read API function (private tfvars); the log group must exist. Defaults: more than 50% over one 30-minute window, with at least 20 replay requests in it. | ```object({ function_name = string threshold_percent = optional(number, 50) window_minutes = optional(number, 30) min_requests = optional(number, 20) })``` | `null` | no |
| reconcile\_minutes | Reconcile schedule period. | `number` | `30` | no |
| resource\_tags | Extra tags per resource, merged over tags, exactly as live (for example the old stack's per-resource id tags). Keys: queue, dlq, event\_source\_mapping, reconcile\_rule, brief\_rule, alarm\_dlq\_not\_empty, alarm\_backlog\_age, alarm\_errors, secret, schedule\_<key>. Private: lives in the tfvars. | `map(map(string))` | `{}` | no |
| search\_index\_skip\_current\_enabled | Render SEARCH\_INDEX\_SKIP\_CURRENT\_ENABLED = "true" (absent when false). Off until separately approved; needs SEARCH\_INDEX\_ENABLED = "1" and manage\_function\_environment. | `bool` | `false` | no |
| secret\_description | The secret's description, as live. | `string` | `"96bulls session pipeline: Supabase HoopDb URL and ClickHouse ingest credentials (JSON)"` | no |
| tags | Tags on the pipeline resources, exactly as live (the old stack's stack/component/repo tags). | `map(string)` | `{}` | no |
| visibility\_timeout\_seconds | session-events visibility timeout (old stack: 6 x 300 = 1800). | `number` | `1800` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| briefs\_queue\_url | Push-summary queue URL (SESSION\_BRIEF\_QUEUE\_URL), or null. |
| event\_source\_mapping\_max\_concurrency | The mapping's MaximumConcurrency as planned. |
| function\_environment\_summary | Non-identifying summary of the managed function environment (null when not managed): variable count and whether skipCurrent is on. |
| optional\_schedules | Optional schedule rule names and states (reconcile and brief live in the module). |
| queue\_url | session-events queue URL. |
<!-- END_TF_DOCS -->
