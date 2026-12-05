# Rendering tests with a mocked AWS provider. They prove the shape this root plans; only a CI
# plan against the live account proves zero changes.

mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111111111111:role/96bulls-test-session-pipeline" }
  }
  mock_resource "aws_sqs_queue" {
    defaults = {
      arn = "arn:aws:sqs:us-east-1:111111111111:96bulls-test-session-events"
      url = "https://sqs.us-east-1.amazonaws.com/111111111111/96bulls-test-session-events"
    }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111111111111" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-east-1" }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef" }
  }
  mock_resource "aws_lambda_event_source_mapping" {
    defaults = { function_arn = "arn:aws:lambda:us-east-1:111111111111:function:96bulls-test-session-pipeline" }
  }
  mock_resource "aws_cloudwatch_event_rule" {
    defaults = { arn = "arn:aws:events:us-east-1:111111111111:rule/96bulls-test-session-reconcile" }
  }
}

variables {
  import_existing = false
  account_id      = "111111111111"
  region          = "us-east-1"
  name_prefix     = "96bulls-test"
  function_name   = "96bulls-test-session-pipeline"
  bucket_name     = "test-transcripts"
  kms_key_id      = "00000000-0000-0000-0000-000000000000"
  secret_name     = "96bulls/test/session-pipeline"
  role = {
    name               = "96bulls-test-session-pipeline"
    assume_role_policy = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"lambda.amazonaws.com\"},\"Action\":\"sts:AssumeRole\"}]}"
    inline_policies    = { "session-pipeline" = "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"s3:ListBucket\",\"Resource\":\"*\"}]}" }
  }
  bucket_policy_other_statements = "[{\"Sid\":\"DenyInsecureTransport\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:*\",\"Resource\":\"*\",\"Condition\":{\"Bool\":{\"aws:SecureTransport\":\"false\"}}},{\"Sid\":\"IngestEdgeWrites\",\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::222222222222:role/ingest-edge\"},\"Action\":\"s3:PutObject\",\"Resource\":\"*\"}]"
  kms_policy_other_statements    = "[{\"Sid\":\"KeyAdmin\",\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::111111111111:root\"},\"Action\":\"kms:*\",\"Resource\":\"*\"}]"
  max_concurrency                = 25
  import_ids = {
    event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
    secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
    permission_statement_ids  = { reconcile = "r1", reconcile_continue = "c1", brief = "b1" }
  }
}

run "mirrors_the_old_stack" {
  command = apply

  # Queues, mapping, reconcile and brief come from modules/aws/functions in adopt mode; its own tests cover them.
  assert {
    condition     = length(aws_cloudwatch_event_rule.schedule) == 0
    error_message = "No optional schedule group is declared by default: only the module's two live rules."
  }
  assert {
    condition     = toset(keys(aws_lambda_permission.pipeline)) == toset(["reconcile", "brief", "reconcile_continue"]) && aws_lambda_permission.pipeline["reconcile_continue"].principal == "arn:aws:iam::111111111111:role/96bulls-test-session-pipeline"
    error_message = "Three grants, as live: two schedules and the role's self-invoke."
  }
  assert {
    condition     = [for s in jsondecode(aws_sqs_queue_policy.events.policy).Statement : s.Sid] == ["DenyInsecureTransport", "TranscriptBucketEvents", "SessionPipelineConsumes"]
    error_message = "The events queue policy carries the old stack's three statements."
  }
  assert {
    condition     = length(jsondecode(aws_s3_bucket_policy.transcripts.policy).Statement) == 4 && contains([for s in jsondecode(aws_s3_bucket_policy.transcripts.policy).Statement : s.Sid], "IngestEdgeWrites")
    error_message = "The bucket policy is the pipeline's statements plus every private one, ingest-edge grants included."
  }
  assert {
    condition     = length(jsondecode(aws_kms_key_policy.transcripts.policy).Statement) == 2
    error_message = "The key policy is the pipeline's decrypt grant plus the private statements."
  }
  assert {
    condition     = one(aws_s3_bucket_notification.transcripts.queue).filter_prefix == "96bulls/" && one(aws_s3_bucket_notification.transcripts.queue).filter_suffix == "/manifest.json"
    error_message = "One notification: manifest puts and deletes under 96bulls/."
  }
  assert {
    condition     = aws_cloudwatch_metric_alarm.errors.alarm_name == "96bulls-test-session-pipeline-errors" && !aws_cloudwatch_metric_alarm.errors.actions_enabled
    error_message = "Alarms keep their live names, actions disabled."
  }
  assert {
    condition     = output.event_source_mapping_max_concurrency == 25
    error_message = "The hosted concurrency reaches the module."
  }
  assert {
    condition     = length(aws_cloudwatch_log_metric_filter.read_outcome) == 0 && length(aws_cloudwatch_metric_alarm.read_outcome) == 0 && length(aws_cloudwatch_log_metric_filter.read_init) == 0 && length(aws_cloudwatch_metric_alarm.read_init) == 0
    error_message = "read_api_outcome_alarm unset plans no read outcome or init-failure filter or alarm, so the import-only adoption plan is unchanged."
  }
}

run "indexer_queue_delay_plan" {
  command = plan

  variables { delivery_delay_seconds = 10 }

  assert {
    condition     = output.event_source_mapping_max_concurrency == 25
    error_message = "The queue delay override leaves the mapping cap unchanged."
  }
}

run "optional_schedule_group" {
  command = apply
  variables {
    optional_schedules = { analysisCache = false }
    import_ids = {
      event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
      secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
      permission_statement_ids  = { reconcile = "r1", reconcile_continue = "c1", brief = "b1", analysis_cache = "a1", analysis_reconcile = "a2" }
    }
  }
  assert {
    condition     = aws_cloudwatch_event_rule.schedule["analysis_reconcile"].name == "96bulls-test-session-reconcile-analysis-backfill" && aws_cloudwatch_event_rule.schedule["analysis_cache"].state == "DISABLED"
    error_message = "A declared group adds its rules under the old names."
  }
}

run "other_notifications_kept_verbatim" {
  command = apply
  variables {
    other_notifications = {
      queues = [{ id = "96bulls-upload-inbox", queue_arn = "arn:aws:sqs:us-east-1:111111111111:upload", events = ["s3:ObjectCreated:*"], filter_prefix = "inbox/" }]
    }
  }
  assert {
    condition     = length(aws_s3_bucket_notification.transcripts.queue) == 2 && !aws_s3_bucket_notification.transcripts.eventbridge
    error_message = "Every other live notification is carried alongside the pipeline's."
  }
}

run "duplicate_rendered_sid_refused" {
  command = plan
  variables {
    bucket_policy_other_statements = "[{\"Sid\":\"SessionPipelineReads\",\"Effect\":\"Allow\",\"Principal\":\"*\",\"Action\":\"s3:GetObject\",\"Resource\":\"*\"}]"
  }
  expect_failures = [aws_s3_bucket_policy.transcripts]
}

run "missing_statement_id_refused" {
  command = plan
  variables {
    import_ids = {
      event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
      secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
      permission_statement_ids  = { reconcile = "r1", brief = "b1" }
    }
  }
  expect_failures = [aws_lambda_permission.pipeline]
}

run "function_environment_unmanaged_by_default" {
  command = plan
  assert {
    condition     = length(aws_lambda_function.pipeline) == 0 && output.function_environment_summary == null
    error_message = "By default the function (code and environment) stays with the pipeline deploy."
  }
}

run "function_is_never_created" {
  # Managing the environment only ever adopts the function by import; without the import the plan refuses.
  command = plan
  variables {
    manage_function_environment = true
    function_environment        = { SEARCH_INDEX_ENABLED = "1" }
  }
  expect_failures = [aws_lambda_function.pipeline]
}

run "skip_current_needs_search_index" {
  command = plan
  variables {
    manage_function_environment       = true
    function_environment              = { SEARCH_INDEX_ENABLED = "0" }
    search_index_skip_current_enabled = true
  }
  expect_failures = [var.search_index_skip_current_enabled]
}

run "skip_current_needs_managed_environment" {
  command = plan
  variables {
    search_index_skip_current_enabled = true
  }
  expect_failures = [var.search_index_skip_current_enabled]
}

run "skip_current_key_not_in_free_map" {
  command = plan
  variables {
    function_environment = { SEARCH_INDEX_SKIP_CURRENT_ENABLED = "true" }
  }
  expect_failures = [var.function_environment]
}

run "adoption_inputs_reach_live_resources" {
  command = plan

  variables {
    tags                   = { "96bulls:stack" = "test" }
    resource_tags          = { queue = { "old:id" = "q1" }, dlq = { "old:id" = "d1" }, event_source_mapping = { "old:id" = "m1" }, alarm_errors = { "old:id" = "a1" }, secret = { "old:id" = "s1" } }
    queue_max_message_size = 1048576
    event_source_metrics   = ["EventCount"]
  }

  assert {
    condition     = module.pipeline.queue_arn != null
    error_message = "The module is planned."
  }
  assert {
    condition     = aws_cloudwatch_metric_alarm.errors.tags == tomap({ "96bulls:stack" = "test", "old:id" = "a1" }) && aws_secretsmanager_secret.pipeline.tags["old:id"] == "s1" && aws_cloudwatch_metric_alarm.dlq_not_empty.tags == tomap({ "96bulls:stack" = "test" })
    error_message = "The root's own resources take their per-resource tags over the shared tags, and only their own."
  }
}

run "adoption_inputs_validated" {
  command = plan

  variables {
    resource_tags          = { lambda = { a = "b" } }
    queue_max_message_size = 512
  }

  expect_failures = [var.resource_tags, var.queue_max_message_size]
}

# --- Session read API outcome alarm. The exact strings below are evaluated by tests/test_read_outcome_alarm.py
# (filter semantics over the read API's real line shapes, and the metric math at low volume). ---

run "read_outcome_alarm_defaults" {
  command = apply
  variables {
    read_api_outcome_alarm = { function_name = "96bulls-test-session-read-api" }
  }
  assert {
    condition     = toset(keys(aws_cloudwatch_log_metric_filter.read_outcome)) == toset(["requests", "unavailable"])
    error_message = "Two filters: every replay request, and the ones answered 501/503."
  }
  assert {
    condition     = aws_cloudwatch_log_metric_filter.read_outcome["requests"].log_group_name == "/aws/lambda/96bulls-test-session-read-api" && aws_cloudwatch_log_metric_filter.read_outcome["unavailable"].log_group_name == "/aws/lambda/96bulls-test-session-read-api"
    error_message = "Both filters read the read API function's own log group."
  }
  assert {
    condition     = aws_cloudwatch_log_metric_filter.read_outcome["requests"].pattern == "{ $.message = \"session read\" && $.route = \"/v1/sessions/:sessionId/events\" && $.duration_ms >= 0 }"
    error_message = "The request filter counts each replay request line once (duration_ms only on the per-request line)."
  }
  assert {
    condition     = aws_cloudwatch_log_metric_filter.read_outcome["unavailable"].pattern == "{ $.message = \"session read\" && $.route = \"/v1/sessions/:sessionId/events\" && $.duration_ms >= 0 && ($.status = 501 || $.status = 503) }"
    error_message = "The unavailable filter is the request filter narrowed to 501/503."
  }
  assert {
    condition     = aws_cloudwatch_log_metric_filter.read_init[0].pattern == "{ $.message = \"read api init failed\" }"
    error_message = "The init-failure filter matches the handler's own line, which the request filters never see."
  }
  assert {
    condition = (
      aws_cloudwatch_metric_alarm.read_init[0].alarm_name == "96bulls-test-session-read-api-init-failed" &&
      aws_cloudwatch_metric_alarm.read_init[0].metric_name == "ReadInitFailed" &&
      aws_cloudwatch_metric_alarm.read_init[0].comparison_operator == "GreaterThanOrEqualToThreshold" &&
      aws_cloudwatch_metric_alarm.read_init[0].threshold == 1 &&
      aws_cloudwatch_metric_alarm.read_init[0].period == 1800 &&
      aws_cloudwatch_metric_alarm.read_init[0].actions_enabled == false &&
      aws_cloudwatch_metric_alarm.read_init[0].treat_missing_data == "notBreaching"
    )
    error_message = "One failed init in the window raises the init alarm; it has no action."
  }
  assert {
    condition = (
      one(aws_cloudwatch_log_metric_filter.read_init[0].metric_transformation).name == aws_cloudwatch_metric_alarm.read_init[0].metric_name &&
      one(aws_cloudwatch_log_metric_filter.read_init[0].metric_transformation).namespace == aws_cloudwatch_metric_alarm.read_init[0].namespace &&
      aws_cloudwatch_metric_alarm.read_init[0].namespace == "96bulls-test/session-read-api" &&
      one(aws_cloudwatch_log_metric_filter.read_init[0].metric_transformation).value == "1" &&
      aws_cloudwatch_metric_alarm.read_init[0].statistic == "Sum" &&
      aws_cloudwatch_log_metric_filter.read_init[0].log_group_name == "/aws/lambda/96bulls-test-session-read-api"
    )
    error_message = "The init alarm reads exactly the metric its filter writes (name and namespace), summed, from the read API's log group."
  }
  assert {
    condition = (
      aws_cloudwatch_log_metric_filter.read_outcome["requests"].name == "96bulls-test-session-read-api-replay-requests" &&
      aws_cloudwatch_log_metric_filter.read_outcome["unavailable"].name == "96bulls-test-session-read-api-replay-unavailable"
    )
    error_message = "Filter names follow the ported stack."
  }
  assert {
    condition = alltrue([for k, m in { requests = "ReplayRequests", unavailable = "ReplayUnavailable" } : (
      one(aws_cloudwatch_log_metric_filter.read_outcome[k].metric_transformation).name == m &&
      one(aws_cloudwatch_log_metric_filter.read_outcome[k].metric_transformation).namespace == "96bulls-test/session-read-api" &&
      one(aws_cloudwatch_log_metric_filter.read_outcome[k].metric_transformation).value == "1" &&
      one(aws_cloudwatch_log_metric_filter.read_outcome[k].metric_transformation).default_value == "0"
    )])
    error_message = "Each filter counts 1 per matching line into the stage's namespace, 0 otherwise."
  }
  assert {
    condition = (
      aws_cloudwatch_metric_alarm.read_outcome[0].alarm_name == "96bulls-test-session-read-api-outcome" &&
      aws_cloudwatch_metric_alarm.read_outcome[0].threshold == 50 &&
      aws_cloudwatch_metric_alarm.read_outcome[0].comparison_operator == "GreaterThanThreshold" &&
      aws_cloudwatch_metric_alarm.read_outcome[0].evaluation_periods == 1 &&
      aws_cloudwatch_metric_alarm.read_outcome[0].datapoints_to_alarm == 1 &&
      aws_cloudwatch_metric_alarm.read_outcome[0].treat_missing_data == "notBreaching"
    )
    error_message = "More than 50% in one window breaches; a window with no data never does."
  }
  assert {
    condition = (
      { for q in aws_cloudwatch_metric_alarm.read_outcome[0].metric_query : q.id => q.expression if q.return_data }
      == { unavailable_pct = "IF(FILL(requests, 0) >= 20, 100 * FILL(unavailable, 0) / requests, 0)" }
    )
    error_message = "Exactly one returned series: the 501/503 share, 0 below 20 replay requests."
  }
  assert {
    condition = (
      { for q in aws_cloudwatch_metric_alarm.read_outcome[0].metric_query : q.id => [one(q.metric).metric_name, one(q.metric).namespace, one(q.metric).period, one(q.metric).stat] if !q.return_data }
      == { requests = ["ReplayRequests", "96bulls-test/session-read-api", 1800, "Sum"], unavailable = ["ReplayUnavailable", "96bulls-test/session-read-api", 1800, "Sum"] }
    )
    error_message = "The two inputs are the filters' sums over one 30-minute window."
  }
  assert {
    condition = (
      !aws_cloudwatch_metric_alarm.read_outcome[0].actions_enabled &&
      length(coalesce(aws_cloudwatch_metric_alarm.read_outcome[0].alarm_actions, [])) == 0 &&
      length(coalesce(aws_cloudwatch_metric_alarm.read_outcome[0].ok_actions, [])) == 0 &&
      length(coalesce(aws_cloudwatch_metric_alarm.read_outcome[0].insufficient_data_actions, [])) == 0
    )
    error_message = "No alarm action of any kind: ALARM state only."
  }
  assert {
    condition     = strcontains(aws_cloudwatch_metric_alarm.read_outcome[0].alarm_description, "No alarm action: ALARM state only.")
    error_message = "The description says the alarm notifies nobody."
  }
  assert {
    condition     = aws_cloudwatch_metric_alarm.read_outcome[0].metric_name == null && aws_cloudwatch_metric_alarm.read_outcome[0].namespace == null && aws_cloudwatch_metric_alarm.read_outcome[0].statistic == null
    error_message = "A metric-math alarm sets no single-metric fields."
  }
}

run "read_outcome_alarm_configured" {
  command = apply
  variables {
    read_api_outcome_alarm = { function_name = "96bulls-test-session-read-api", threshold_percent = 25, window_minutes = 60, min_requests = 100 }
  }
  assert {
    condition = (
      aws_cloudwatch_metric_alarm.read_outcome[0].threshold == 25 &&
      { for q in aws_cloudwatch_metric_alarm.read_outcome[0].metric_query : q.id => q.expression if q.return_data } == { unavailable_pct = "IF(FILL(requests, 0) >= 100, 100 * FILL(unavailable, 0) / requests, 0)" } &&
      alltrue([for q in aws_cloudwatch_metric_alarm.read_outcome[0].metric_query : one(q.metric).period == 3600 if !q.return_data])
    )
    error_message = "Threshold, minimum volume and window are each configurable."
  }
  assert {
    condition     = strcontains(aws_cloudwatch_metric_alarm.read_outcome[0].alarm_description, "more than 25% of session replay requests (GET /v1/sessions/:sessionId/events) answered 501/503 over 60 minutes (at least 100 requests)")
    error_message = "The description states the configured rule."
  }
}

run "read_outcome_alarm_refuses_bad_threshold" {
  command = plan
  variables {
    read_api_outcome_alarm = { function_name = "96bulls-test-session-read-api", threshold_percent = 100 }
  }
  expect_failures = [var.read_api_outcome_alarm]
}

run "read_outcome_alarm_refuses_bad_window" {
  command = plan
  variables {
    read_api_outcome_alarm = { function_name = "96bulls-test-session-read-api", window_minutes = 30.5 }
  }
  expect_failures = [var.read_api_outcome_alarm]
}

run "read_outcome_alarm_refuses_bad_minimum" {
  command = plan
  variables {
    read_api_outcome_alarm = { function_name = "96bulls-test-session-read-api", min_requests = 0 }
  }
  expect_failures = [var.read_api_outcome_alarm]
}

run "read_outcome_alarm_refuses_bad_function_name" {
  command = plan
  variables {
    read_api_outcome_alarm = { function_name = "arn:aws:lambda:us-east-1:111111111111:function:x" }
  }
  expect_failures = [var.read_api_outcome_alarm]
}

run "briefs_off_by_default" {
  command = plan
  assert {
    condition     = length(aws_sqs_queue.briefs) == 0 && length(aws_lambda_event_source_mapping.briefs) == 0
    error_message = "Nothing push-summary is planned unless briefs_queue.create."
  }
}

run "briefs_created_disabled_same_target" {
  command = apply
  variables {
    briefs_queue = { create = true }
  }
  assert {
    condition     = !aws_lambda_event_source_mapping.briefs["briefs"].enabled && aws_sqs_queue.briefs["briefs"].delay_seconds == 0 && one(aws_lambda_event_source_mapping.briefs["briefs"].scaling_config).maximum_concurrency == 2
    error_message = "The briefs mapping is created disabled, with no queue delay."
  }
  assert {
    condition     = aws_lambda_event_source_mapping.briefs["briefs"].function_name == module.pipeline.function_arn
    error_message = "Every mapping on the pipeline function targets the same function value as session-events."
  }
  assert {
    condition     = [for s in jsondecode(aws_sqs_queue_policy.briefs["briefs"].policy).Statement : s.Sid] == ["DenyInsecureTransport", "SessionPipelineProducesAndConsumes"]
    error_message = "TLS only; the pipeline role produces and consumes through the queue policy (no IAM change)."
  }
}

run "briefs_enable_needs_create" {
  command = plan
  variables { briefs_queue = { esm_enabled = true } }
  expect_failures = [var.briefs_queue]
}

run "briefs_ingest_writer_send_only" {
  command = apply
  variables {
    briefs_queue = { create = true, producer_principal_arns = ["arn:aws:iam::111111111111:user/srv-writer"] }
  }
  assert {
    condition     = one([for st in jsondecode(aws_sqs_queue_policy.briefs["briefs"].policy).Statement : st.Action if st.Sid == "IngestWriterSendsHints"]) == "sqs:SendMessage"
    error_message = "The ingest writer may only send hints."
  }
}

run "briefs_producer_wildcard_refused" {
  command = plan
  variables {
    briefs_queue = { create = true, producer_principal_arns = ["*"] }
  }
  expect_failures = [var.briefs_queue]
}

run "briefs_producer_root_refused" {
  command = plan
  variables {
    briefs_queue = { create = true, producer_principal_arns = ["arn:aws:iam::111111111111:root"] }
  }
  expect_failures = [var.briefs_queue]
}

run "briefs_max_receive_count_refuses_1001" {
  command = plan
  variables {
    briefs_queue = { create = true, max_receive_count = 1001 }
  }
  expect_failures = [var.briefs_queue]
}

run "briefs_max_receive_count_refuses_0" {
  command = plan
  variables {
    briefs_queue = { create = true, max_receive_count = 0 }
  }
  expect_failures = [var.briefs_queue]
}

run "briefs_max_receive_count_refuses_fraction" {
  command = plan
  variables {
    briefs_queue = { create = true, max_receive_count = 1.5 }
  }
  expect_failures = [var.briefs_queue]
}

run "briefs_max_receive_count_accepts_1" {
  command = plan
  variables {
    briefs_queue = { create = true, max_receive_count = 1 }
  }
  assert {
    condition     = jsondecode(aws_sqs_queue.briefs["briefs"].redrive_policy).maxReceiveCount == 1
    error_message = "max_receive_count 1 is accepted and reaches the redrive policy."
  }
}

run "briefs_max_receive_count_accepts_1000" {
  command = plan
  variables {
    briefs_queue = { create = true, max_receive_count = 1000 }
  }
  assert {
    condition     = jsondecode(aws_sqs_queue.briefs["briefs"].redrive_policy).maxReceiveCount == 1000
    error_message = "max_receive_count 1000 is accepted and reaches the redrive policy."
  }
}

run "overlap_group_declared_disabled" {
  command = apply
  variables {
    optional_schedules = { overlapAlerts = false }
    import_ids = {
      event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
      secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
      permission_statement_ids  = { reconcile = "r1", reconcile_continue = "c1", brief = "b1", overlap_alerts = "o1" }
    }
  }
  assert {
    condition = (
      toset(keys(aws_cloudwatch_event_rule.schedule)) == toset(["overlap_alerts"]) &&
      toset(keys(aws_cloudwatch_event_target.schedule)) == toset(["overlap_alerts"]) &&
      aws_cloudwatch_event_rule.schedule["overlap_alerts"].state == "DISABLED" &&
      length(aws_lambda_permission.pipeline) == 4 &&
      length(jsondecode(aws_s3_bucket_policy.transcripts.policy).Statement) == 4 &&
      length(jsondecode(aws_kms_key_policy.transcripts.policy).Statement) == 2 &&
      !contains([for st in jsondecode(aws_s3_bucket_policy.transcripts.policy).Statement : st.Sid], "SessionPipelineOverlapAlertsObjects") &&
      !contains([for st in jsondecode(aws_kms_key_policy.transcripts.policy).Statement : st.Sid], "SessionPipelineOverlapAlertsKeysViaS3")
    )
    error_message = "A declared disabled overlap group adds only its schedule, target and invoke permission; no object grants."
  }
}

run "overlap_enabled_matches_source_contract" {
  command = apply
  variables {
    overlap_alerts     = true
    optional_schedules = { overlapAlerts = true }
    tags               = { "stack" = "test" }
    resource_tags      = { schedule_overlap_alerts = { "old:id" = "session-overlap-alerts-schedule" } }
    import_ids = {
      event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
      secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
      permission_statement_ids  = { reconcile = "r1", reconcile_continue = "c1", brief = "b1", overlap_alerts = "o1" }
    }
  }
  assert {
    condition = (
      aws_cloudwatch_event_rule.schedule["overlap_alerts"].name == "96bulls-test-session-overlap-alerts" &&
      aws_cloudwatch_event_rule.schedule["overlap_alerts"].description == "96bulls pull-request overlap alerts (GitHub poll)" &&
      aws_cloudwatch_event_rule.schedule["overlap_alerts"].schedule_expression == "rate(1 minute)" &&
      aws_cloudwatch_event_rule.schedule["overlap_alerts"].state == "ENABLED" &&
      aws_cloudwatch_event_rule.schedule["overlap_alerts"].tags == tomap({ stack = "test", "old:id" = "session-overlap-alerts-schedule" }) &&
      aws_cloudwatch_event_target.schedule["overlap_alerts"].target_id == "session-pipeline" &&
      aws_cloudwatch_event_target.schedule["overlap_alerts"].arn == "arn:aws:lambda:us-east-1:111111111111:function:96bulls-test-session-pipeline" &&
      aws_cloudwatch_event_target.schedule["overlap_alerts"].input == jsonencode({ overlapAlerts = true })
    )
    error_message = "The overlap minute rule, target, tick and resource tags must match the Alchemy source."
  }
  assert {
    condition = (
      aws_lambda_permission.pipeline["overlap_alerts"].statement_id == "o1" &&
      aws_lambda_permission.pipeline["overlap_alerts"].action == "lambda:InvokeFunction" &&
      aws_lambda_permission.pipeline["overlap_alerts"].function_name == "96bulls-test-session-pipeline" &&
      aws_lambda_permission.pipeline["overlap_alerts"].principal == "events.amazonaws.com" &&
      aws_lambda_permission.pipeline["overlap_alerts"].source_account == "111111111111" &&
      aws_lambda_permission.pipeline["overlap_alerts"].source_arn == aws_cloudwatch_event_rule.schedule["overlap_alerts"].arn
    )
    error_message = "Only the stage's rule may invoke the existing pipeline function through this permission."
  }
  assert {
    condition = one([for st in jsondecode(aws_s3_bucket_policy.transcripts.policy).Statement : st if st.Sid == "SessionPipelineOverlapAlertsObjects"]) == {
      Sid       = "SessionPipelineOverlapAlertsObjects"
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::111111111111:role/96bulls-test-session-pipeline" }
      Action    = ["s3:GetObject", "s3:PutObject"]
      Resource  = ["arn:aws:s3:::test-transcripts/overlap-alerts/v1/*"]
    }
    error_message = "Overlap object access is Get/Put only, for the pipeline role at its own non-tenant object root."
  }
  assert {
    condition = one([for st in jsondecode(aws_kms_key_policy.transcripts.policy).Statement : st if st.Sid == "SessionPipelineOverlapAlertsKeysViaS3"]) == {
      Sid       = "SessionPipelineOverlapAlertsKeysViaS3"
      Effect    = "Allow"
      Principal = { AWS = "arn:aws:iam::111111111111:role/96bulls-test-session-pipeline" }
      Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
      Resource  = "*"
      Condition = {
        StringEquals = { "kms:ViaService" = "s3.us-east-1.amazonaws.com", "kms:CallerAccount" = "111111111111" }
        StringLike   = { "kms:EncryptionContext:aws:s3:arn" = "arn:aws:s3:::test-transcripts/overlap-alerts/v1/*" }
      }
    }
    error_message = "Overlap KMS access is constrained by object-root encryption context, regional S3 and account."
  }
  assert {
    condition = (
      length(jsondecode(aws_s3_bucket_policy.transcripts.policy).Statement) == 5 &&
      length(jsondecode(aws_kms_key_policy.transcripts.policy).Statement) == 3 &&
      contains([for st in jsondecode(aws_s3_bucket_policy.transcripts.policy).Statement : st.Sid], "IngestEdgeWrites") &&
      contains([for st in jsondecode(aws_kms_key_policy.transcripts.policy).Statement : st.Sid], "KeyAdmin")
    )
    error_message = "The two optional statements supplement, and never drop, private ingest and key-admin grants."
  }
}

run "overlap_grants_need_enabled_group" {
  command = plan
  variables { overlap_alerts = true }
  expect_failures = [var.overlap_alerts]
}

run "overlap_enabled_group_needs_grants" {
  command = plan
  variables {
    optional_schedules = { overlapAlerts = true }
    import_ids = {
      event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
      secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
      permission_statement_ids  = { reconcile = "r1", reconcile_continue = "c1", brief = "b1", overlap_alerts = "o1" }
    }
  }
  expect_failures = [var.overlap_alerts]
}

run "overlap_permission_needs_live_statement_id" {
  command = plan
  variables { optional_schedules = { overlapAlerts = false } }
  expect_failures = [aws_lambda_permission.pipeline]
}

run "overlap_duplicate_private_grants_refused" {
  command = plan
  variables {
    overlap_alerts                 = true
    optional_schedules             = { overlapAlerts = true }
    bucket_policy_other_statements = "[{\"Sid\":\"SessionPipelineOverlapAlertsObjects\"}]"
    kms_policy_other_statements    = "[{\"Sid\":\"SessionPipelineOverlapAlertsKeysViaS3\"}]"
    import_ids = {
      event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
      secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
      permission_statement_ids  = { reconcile = "r1", reconcile_continue = "c1", brief = "b1", overlap_alerts = "o1" }
    }
  }
  expect_failures = [aws_s3_bucket_policy.transcripts, aws_kms_key_policy.transcripts]
}

run "overlap_duplicate_invoke_statement_id_refused" {
  command = plan
  variables {
    optional_schedules = { overlapAlerts = false }
    import_ids = {
      event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
      secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
      permission_statement_ids  = { reconcile = "r1", reconcile_continue = "c1", brief = "b1", overlap_alerts = "r1" }
    }
  }
  expect_failures = [aws_lambda_permission.pipeline]
}

run "inactive_invoke_statement_ids_do_not_collide" {
  command = plan
  variables {
    import_ids = {
      event_source_mapping_uuid = "00000000-0000-0000-0000-000000000001"
      secret_arn                = "arn:aws:secretsmanager:us-east-1:111111111111:secret:96bulls/test/session-pipeline-abcdef"
      permission_statement_ids  = { reconcile = "r1", reconcile_continue = "c1", brief = "b1", overlap_alerts = "r1" }
    }
  }
  assert {
    condition     = !contains(keys(aws_lambda_permission.pipeline), "overlap_alerts")
    error_message = "An unused overlap identifier must not affect the existing active permissions."
  }
}
