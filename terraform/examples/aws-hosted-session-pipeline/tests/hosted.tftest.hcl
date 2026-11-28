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
