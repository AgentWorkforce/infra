# Hosted session pipeline: the AWS wiring around the session-pipeline Lambda, moved from the
# relayhistory-pipeline Alchemy stack (stacks/aws/session-pipeline.ts) into Terraform.
#
# Resources mirror that stack attribute for attribute (names, descriptions, Sids), so an import
# plans zero changes. Phase 1 adopts the function (its code and environment stay with the pipeline
# deploy); phase 2 manages it here once the pipeline publishes a pinned artifact.

data "aws_partition" "current" {}

locals {
  partition  = data.aws_partition.current.partition
  region     = var.region
  account_id = var.account_id

  queue_name = "${var.name_prefix}-session-events"
  dlq_name   = "${var.name_prefix}-session-events-dlq"
  queue_arn  = "arn:${local.partition}:sqs:${local.region}:${local.account_id}:${local.queue_name}"
  dlq_arn    = "arn:${local.partition}:sqs:${local.region}:${local.account_id}:${local.dlq_name}"
  bucket_arn = "arn:${local.partition}:s3:::${var.bucket_name}"

  # Built from the name: no data source reads the function, so its configuration (environment values included)
  # never enters a plan or state.
  function_arn = "arn:${local.partition}:lambda:${local.region}:${local.account_id}:function:${var.function_name}"
  role_arn     = aws_iam_role.pipeline.arn
  key_prefix   = trim(var.key_prefix, "/")

  # The old stack's optional schedule groups: rule name suffix, description, rate and tick body.
  schedule_catalog = {
    analysisCache = [
      { key = "analysis_cache", name = "${var.name_prefix}-session-reconcile-analysis-cache", description = "96bulls bounded demand analysis-cache refresh", rate = "rate(1 minute)", input = jsonencode({ analysisCache = true }) },
      { key = "analysis_reconcile", name = "${var.name_prefix}-session-reconcile-analysis-backfill", description = "96bulls bounded analysis-cache source discovery", rate = "rate(30 minutes)", input = jsonencode({ analysisCacheReconcile = true }) },
    ]
    semanticCopy          = [{ key = "semantic_copy", name = "${var.name_prefix}-session-semantic-copy", description = "96bulls verified global feature copy", rate = "rate(1 minute)", input = jsonencode({ semanticCopy = true }) }]
    analysisJob           = [{ key = "analysis_job", name = "${var.name_prefix}-session-analysis-jobs", description = "96bulls session analysis jobs (relayhistory engine port)", rate = "rate(1 minute)", input = jsonencode({ sessionAnalysis = true }) }]
    bufferedSearchFeed    = [{ key = "buffered_search_feed", name = "${var.name_prefix}-session-buffered-search-feed", description = "96bulls bounded buffered-stage search feed", rate = "rate(1 minute)", input = jsonencode({ bufferedSearchFeed = true }) }]
    bufferedErasureDelete = [{ key = "buffered_erasure_delete", name = "${var.name_prefix}-session-buffered-erasure-delete", description = "96bulls bounded buffered-row later-erasure delete", rate = "rate(1 minute)", input = jsonencode({ bufferedErasureDelete = true }) }]
    overlapAlerts         = [{ key = "overlap_alerts", name = "${var.name_prefix}-session-overlap-alerts", description = "96bulls pull-request overlap alerts (GitHub poll)", rate = "rate(1 minute)", input = jsonencode({ overlapAlerts = true }) }]
  }

  # The reconcile and brief rules belong to the module; the root adds only the declared optional groups.
  schedules = merge([for group, on in var.optional_schedules : {
    for s in local.schedule_catalog[group] : s.key => merge(s, { enabled = on })
  }]...)

  # Every resource-policy grant on the function: one per schedule, plus the reconcile chain's self-invoke.
  permissions = merge(
    {
      reconcile          = { principal = "events.amazonaws.com", source_arn = module.pipeline.reconcile_rule_arn, source_account = local.account_id }
      brief              = { principal = "events.amazonaws.com", source_arn = module.pipeline.brief_rule_arn, source_account = local.account_id }
      reconcile_continue = { principal = local.role_arn, source_arn = null, source_account = null }
    },
    { for k, s in local.schedules : k => { principal = "events.amazonaws.com", source_arn = aws_cloudwatch_event_rule.schedule[k].arn, source_account = local.account_id } }
  )
}

# --- Queues, mapping, reconcile and brief schedules: the shared module, adopting the live function ---

module "pipeline" {
  source = "../../modules/aws/functions"

  name                   = var.name_prefix
  bucket_name            = var.bucket_name
  key_prefix             = local.key_prefix
  layout_version         = var.layout_version
  existing_function_name = var.function_name
  timeout_seconds        = var.function_timeout_seconds
  tags                   = var.tags
  resource_tags          = { for k, v in var.resource_tags : k => v if contains(["queue", "dlq", "event_source_mapping", "reconcile_rule", "brief_rule"], k) }
  queue_max_message_size = var.queue_max_message_size
  event_source_metrics   = var.event_source_metrics

  delivery_delay_seconds      = var.delivery_delay_seconds
  visibility_timeout_seconds  = var.visibility_timeout_seconds
  max_concurrency             = var.max_concurrency
  reconcile_minutes           = var.reconcile_minutes
  brief_schedule_enabled      = var.briefs_enabled
  schedule_description_prefix = "96bulls session pipeline"

  # Live texts and statement ids differ from the module's, so this root owns these (below).
  manage_queue_policies       = false
  manage_schedule_permissions = false
  create_alarms               = false
  manage_bucket_notification  = false
}

resource "aws_sqs_queue_policy" "dlq" {
  queue_url = module.pipeline.dlq_url
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "sqs:*"
      Resource  = local.dlq_arn
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
}

resource "aws_sqs_queue_policy" "events" {
  queue_url = module.pipeline.queue_url
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "sqs:*"
        Resource  = local.queue_arn
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "TranscriptBucketEvents"
        Effect    = "Allow"
        Principal = { Service = "s3.amazonaws.com" }
        Action    = "sqs:SendMessage"
        Resource  = local.queue_arn
        Condition = { ArnEquals = { "aws:SourceArn" = local.bucket_arn }, StringEquals = { "aws:SourceAccount" = local.account_id } }
      },
      {
        Sid       = "SessionPipelineConsumes"
        Effect    = "Allow"
        Principal = { AWS = local.role_arn }
        Action    = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes", "sqs:SendMessage"]
        Resource  = local.queue_arn
      },
    ]
  })
}

# --- Schedules and invoke permissions ---

resource "aws_cloudwatch_event_rule" "schedule" {
  for_each            = local.schedules
  name                = each.value.name
  description         = each.value.description
  schedule_expression = each.value.rate
  state               = each.value.enabled ? "ENABLED" : "DISABLED"
  tags                = merge(var.tags, lookup(var.resource_tags, "schedule_${each.key}", {}))
}

resource "aws_cloudwatch_event_target" "schedule" {
  for_each  = local.schedules
  rule      = aws_cloudwatch_event_rule.schedule[each.key].name
  target_id = "session-pipeline"
  arn       = local.function_arn
  input     = each.value.input
}

resource "aws_lambda_permission" "pipeline" {
  for_each       = local.permissions
  statement_id   = lookup(var.import_ids.permission_statement_ids, each.key, null)
  action         = "lambda:InvokeFunction"
  function_name  = var.function_name
  principal      = each.value.principal
  source_arn     = each.value.source_arn
  source_account = each.value.source_account

  lifecycle {
    precondition {
      condition     = contains(keys(var.import_ids.permission_statement_ids), each.key)
      error_message = "import_ids.permission_statement_ids needs the live statement id for every permission."
    }
    precondition {
      condition = length(distinct([
        for key in keys(local.permissions) : lookup(var.import_ids.permission_statement_ids, key, null)
      ])) == length(local.permissions)
      error_message = "Active Lambda invoke permissions must have unique live statement ids."
    }
  }
}

# --- Alarms (actions disabled, as live) ---

resource "aws_cloudwatch_metric_alarm" "dlq_not_empty" {
  #checkov:skip=CKV_AWS_319:Imported as-is: the live alarm has actions disabled and enabling them would be a non-zero diff on the import plan; wiring alarm actions is a separate reviewed change.
  alarm_name          = "${local.dlq_name}-not-empty"
  alarm_description   = "Session pipeline messages exhausted their retries (runbooks/sessions-prod-session-pipeline.md, DLQ)."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = local.dlq_name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  actions_enabled     = false
  tags                = merge(var.tags, lookup(var.resource_tags, "alarm_dlq_not_empty", {}))
}

resource "aws_cloudwatch_metric_alarm" "backlog_age" {
  #checkov:skip=CKV_AWS_319:Imported as-is: the live alarm has actions disabled and enabling them would be a non-zero diff on the import plan; wiring alarm actions is a separate reviewed change.
  alarm_name          = "${local.queue_name}-backlog-age"
  alarm_description   = "Oldest session event is older than 15 minutes: the pipeline is behind or failing."
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  dimensions          = { QueueName = local.queue_name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 900
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  actions_enabled     = false
  tags                = merge(var.tags, lookup(var.resource_tags, "alarm_backlog_age", {}))
}

resource "aws_cloudwatch_metric_alarm" "errors" {
  #checkov:skip=CKV_AWS_319:Imported as-is: the live alarm has actions disabled and enabling them would be a non-zero diff on the import plan; wiring alarm actions is a separate reviewed change.
  alarm_name          = "${var.function_name}-errors"
  alarm_description   = "Session pipeline invocations are failing (init, timeouts, crashes)."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = var.function_name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  actions_enabled     = false
  tags                = merge(var.tags, lookup(var.resource_tags, "alarm_errors", {}))
}

# --- Session read API outcome alarm (new; off unless read_api_outcome_alarm is set) ---
#
# Ported from relayhistory-pipeline stacks/aws/session-read-api.ts (518696c5). The read API writes one raw JSON line
# per request after the handler ("session read" with route = Hono's routePath, numeric status and duration_ms;
# src/session-read-api/app.ts, the "*" middleware). Handler reason lines carry no duration_ms, so `duration_ms >= 0`
# counts each request once. Only the replay route is counted: the rest of /v1 (directory, search, flag-disabled 501s)
# would dilute the share. tests/test_read_outcome_alarm.py evaluates these exact strings.

locals {
  read_outcome      = var.read_api_outcome_alarm
  read_outcome_on   = local.read_outcome != null
  read_replay_route = "/v1/sessions/:sessionId/events"
  read_metric_ns    = "${var.name_prefix}/session-read-api"
  read_request_line = "$.message = \"session read\" && $.route = \"${local.read_replay_route}\" && $.duration_ms >= 0"
  read_requests_pat = "{ ${local.read_request_line} }"
  read_unavail_pat  = "{ ${local.read_request_line} && ($.status = 501 || $.status = 503) }"
  # A failed init (secret unreadable, ...) answers 503 before the "*" middleware runs, so no "session read" line is
  # written and the ratio above cannot see it. Its own line (lambda.ts createReadApiLambdaHandler) gets its own alarm.
  read_init_pat      = "{ $.message = \"read api init failed\" }"
  read_outcome_expr  = local.read_outcome_on ? "IF(FILL(requests, 0) >= ${local.read_outcome.min_requests}, 100 * FILL(unavailable, 0) / requests, 0)" : null
  read_outcome_group = local.read_outcome_on ? "/aws/lambda/${local.read_outcome.function_name}" : null
  read_outcome_metrics = {
    requests    = { filter = "replay-requests", pattern = local.read_requests_pat, metric = "ReplayRequests" }
    unavailable = { filter = "replay-unavailable", pattern = local.read_unavail_pat, metric = "ReplayUnavailable" }
  }
}

resource "aws_cloudwatch_log_metric_filter" "read_outcome" {
  for_each       = local.read_outcome_on ? local.read_outcome_metrics : {}
  name           = "${local.read_outcome.function_name}-${each.value.filter}"
  log_group_name = local.read_outcome_group
  pattern        = each.value.pattern

  metric_transformation {
    name          = each.value.metric
    namespace     = local.read_metric_ns
    value         = "1"
    default_value = "0"
    unit          = "Count"
  }
}

resource "aws_cloudwatch_metric_alarm" "read_outcome" {
  #checkov:skip=CKV_AWS_319:No approved alarm destination exists; the alarm exposes ALARM state only, like the other hosted alarms. Wiring an action is a separate reviewed change.
  count               = local.read_outcome_on ? 1 : 0
  alarm_name          = "${local.read_outcome.function_name}-outcome"
  alarm_description   = "Session read API: more than ${local.read_outcome.threshold_percent}% of session replay requests (GET ${local.read_replay_route}) answered 501/503 over ${local.read_outcome.window_minutes} minutes (at least ${local.read_outcome.min_requests} requests); the function is not failing, but Cloud falls back to relayhistory on those reads. Check the \"session read\" log lines' reason. No alarm action: ALARM state only."
  comparison_operator = "GreaterThanThreshold"
  threshold           = local.read_outcome.threshold_percent
  evaluation_periods  = 1
  datapoints_to_alarm = 1
  treat_missing_data  = "notBreaching"
  actions_enabled     = false
  tags                = var.tags

  dynamic "metric_query" {
    for_each = local.read_outcome_metrics
    content {
      id          = metric_query.key
      return_data = false
      metric {
        namespace   = local.read_metric_ns
        metric_name = metric_query.value.metric
        period      = local.read_outcome.window_minutes * 60
        stat        = "Sum"
      }
    }
  }

  metric_query {
    id          = "unavailable_pct"
    expression  = local.read_outcome_expr
    label       = "501/503 share of session replay requests (%)"
    return_data = true
  }

  # The filters create the metrics the alarm reads.
  depends_on = [aws_cloudwatch_log_metric_filter.read_outcome]
}

resource "aws_cloudwatch_log_metric_filter" "read_init" {
  count          = local.read_outcome_on ? 1 : 0
  name           = "${local.read_outcome.function_name}-init-failed"
  log_group_name = local.read_outcome_group
  pattern        = local.read_init_pat

  metric_transformation {
    name          = "ReadInitFailed"
    namespace     = local.read_metric_ns
    value         = "1"
    default_value = "0"
    unit          = "Count"
  }
}

resource "aws_cloudwatch_metric_alarm" "read_init" {
  #checkov:skip=CKV_AWS_319:No approved alarm destination exists; the alarm exposes ALARM state only, like the other hosted alarms. Wiring an action is a separate reviewed change.
  count               = local.read_outcome_on ? 1 : 0
  alarm_name          = "${local.read_outcome.function_name}-init-failed"
  alarm_description   = "Session read API: initialization failed at least once in ${local.read_outcome.window_minutes} minutes (\"read api init failed\"); every request in that state is answered 503 backend_unavailable without a \"session read\" line, so the outcome alarm cannot see it, and Lambda Errors does not count it. No alarm action: ALARM state only."
  namespace           = local.read_metric_ns
  metric_name         = "ReadInitFailed"
  statistic           = "Sum"
  period              = local.read_outcome.window_minutes * 60
  comparison_operator = "GreaterThanOrEqualToThreshold"
  threshold           = 1
  evaluation_periods  = 1
  datapoints_to_alarm = 1
  treat_missing_data  = "notBreaching"
  actions_enabled     = false
  tags                = var.tags

  depends_on = [aws_cloudwatch_log_metric_filter.read_init]
}

# --- Secret container (value set out of band, never read here) ---

resource "aws_secretsmanager_secret" "pipeline" {
  #checkov:skip=CKV_AWS_149:Imported as-is with the live encryption (AWS managed key); a CMK is a separate reviewed change, not part of the zero-diff import.
  #checkov:skip=CKV2_AWS_57:Holds an externally issued database URL and search credentials set out of band; rotation belongs to their issuers, not a Lambda here.
  name        = var.secret_name
  description = var.secret_description
  tags        = merge(var.tags, lookup(var.resource_tags, "secret", {}))

  lifecycle {
    # Terraform-only arguments (used on delete or replica conflicts); an import leaves them unset in
    # state, so without this the first plan shows an update that makes no API call.
    ignore_changes = [recovery_window_in_days, force_overwrite_replica_secret]
  }
}

resource "aws_secretsmanager_secret_policy" "pipeline" {
  secret_arn = aws_secretsmanager_secret.pipeline.arn
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Sid = "SessionPipelineReads", Effect = "Allow", Principal = { AWS = local.role_arn }, Action = "secretsmanager:GetSecretValue", Resource = "*" }]
  })
}

# --- Execution role (imported as-is) ---

resource "aws_iam_role" "pipeline" {
  name                 = var.role.name
  path                 = var.role.path
  description          = var.role.description
  assume_role_policy   = var.role.assume_role_policy
  max_session_duration = var.role.max_session_duration
  permissions_boundary = var.role.permissions_boundary
  tags                 = var.role.tags
}

resource "aws_iam_role_policy" "pipeline" {
  for_each = var.role.inline_policies
  name     = each.key
  role     = aws_iam_role.pipeline.name
  policy   = each.value
}

resource "aws_iam_role_policy_attachment" "pipeline" {
  for_each   = var.role.managed_policy_arns
  role       = aws_iam_role.pipeline.name
  policy_arn = each.value
}

resource "aws_cloudwatch_log_group" "pipeline" {
  #checkov:skip=CKV_AWS_158:Imported as-is; the live log group has no CMK and adding one would be a non-zero diff on the import plan.
  count             = var.log_group == null ? 0 : 1
  name              = "/aws/lambda/${var.function_name}"
  retention_in_days = var.log_group.retention_in_days
  tags              = var.log_group.tags
}

# --- Transcripts bucket: notifications and policy ---

resource "aws_s3_bucket_notification" "transcripts" {
  bucket = var.bucket_name

  queue {
    id            = "96bulls-session-pipeline-manifests"
    queue_arn     = module.pipeline.queue_arn
    events        = ["s3:ObjectCreated:*", "s3:ObjectRemoved:*"]
    filter_prefix = "${local.key_prefix}/"
    filter_suffix = "/manifest.json"
  }

  eventbridge = var.other_notifications.eventbridge

  dynamic "queue" {
    for_each = var.other_notifications.queues
    content {
      id            = queue.value.id
      queue_arn     = queue.value.queue_arn
      events        = queue.value.events
      filter_prefix = queue.value.filter_prefix
      filter_suffix = queue.value.filter_suffix
    }
  }

  dynamic "lambda_function" {
    for_each = var.other_notifications.lambda_functions
    content {
      id                  = lambda_function.value.id
      lambda_function_arn = lambda_function.value.lambda_function_arn
      events              = lambda_function.value.events
      filter_prefix       = lambda_function.value.filter_prefix
      filter_suffix       = lambda_function.value.filter_suffix
    }
  }

  dynamic "topic" {
    for_each = var.other_notifications.topics
    content {
      id            = topic.value.id
      topic_arn     = topic.value.topic_arn
      events        = topic.value.events
      filter_prefix = topic.value.filter_prefix
      filter_suffix = topic.value.filter_suffix
    }
  }
}

locals {
  analysis_glob       = "${local.key_prefix}/*/${var.layout_version}/*/normalized/session-analysis-v2/*"
  overlap_alerts_glob = "overlap-alerts/v1/*"

  pipeline_bucket_statements = concat(
    # Through JSON, so both branches have one type (the statements differ in shape).
    jsondecode(var.analysis_results ? jsonencode([
      { Sid = "SessionPipelineWritesAnalysisResults", Effect = "Allow", Principal = { AWS = local.role_arn }, Action = ["s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion"], Resource = ["${local.bucket_arn}/${local.analysis_glob}"] },
      { Sid = "SessionPipelineListsAnalysisResultVersions", Effect = "Allow", Principal = { AWS = local.role_arn }, Action = ["s3:ListBucketVersions"], Resource = [local.bucket_arn], Condition = { StringLike = { "s3:prefix" = [local.analysis_glob] } } },
    ]) : "[]"),
    jsondecode(var.overlap_alerts ? jsonencode([{
      Sid       = "SessionPipelineOverlapAlertsObjects"
      Effect    = "Allow"
      Principal = { AWS = local.role_arn }
      Action    = ["s3:GetObject", "s3:PutObject"]
      Resource  = ["${local.bucket_arn}/${local.overlap_alerts_glob}"]
    }]) : "[]"),
    [
      { Sid = "SessionPipelineLists", Effect = "Allow", Principal = { AWS = local.role_arn }, Action = ["s3:ListBucket"], Resource = [local.bucket_arn] },
      { Sid = "SessionPipelineReads", Effect = "Allow", Principal = { AWS = local.role_arn }, Action = ["s3:GetObject"], Resource = ["${local.bucket_arn}/${local.key_prefix}/*/${var.layout_version}/*"] },
    ]
  )

  pipeline_key_statements = concat(
    [{
      Sid       = "SessionPipelineDecryptsViaS3"
      Effect    = "Allow"
      Principal = { AWS = local.role_arn }
      Action    = ["kms:Decrypt"]
      Resource  = "*"
      Condition = {
        StringEquals = { "kms:ViaService" = "s3.${local.region}.amazonaws.com", "kms:CallerAccount" = local.account_id }
        StringLike   = { "kms:EncryptionContext:aws:s3:arn" = "arn:${local.partition}:s3:::${var.bucket_name}/${local.key_prefix}/*" }
      }
    }],
    jsondecode(var.analysis_results ? jsonencode([{
      Sid       = "SessionPipelineEncryptsAnalysisResultsViaS3"
      Effect    = "Allow"
      Principal = { AWS = local.role_arn }
      Action    = ["kms:GenerateDataKey", "kms:Encrypt"]
      Resource  = "*"
      Condition = {
        StringEquals = { "kms:ViaService" = "s3.${local.region}.amazonaws.com", "kms:CallerAccount" = local.account_id }
        StringLike   = { "kms:EncryptionContext:aws:s3:arn" = "arn:${local.partition}:s3:::${var.bucket_name}/${local.analysis_glob}" }
      }
    }]) : "[]"),
    jsondecode(var.overlap_alerts ? jsonencode([{
      Sid       = "SessionPipelineOverlapAlertsKeysViaS3"
      Effect    = "Allow"
      Principal = { AWS = local.role_arn }
      Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
      Resource  = "*"
      Condition = {
        StringEquals = { "kms:ViaService" = "s3.${local.region}.amazonaws.com", "kms:CallerAccount" = local.account_id }
        StringLike   = { "kms:EncryptionContext:aws:s3:arn" = "${local.bucket_arn}/${local.overlap_alerts_glob}" }
      }
    }]) : "[]")
  )

  other_bucket_statements = jsondecode(var.bucket_policy_other_statements)
  other_key_statements    = jsondecode(var.kms_policy_other_statements)
  rendered_bucket_sids    = [for s in local.pipeline_bucket_statements : s.Sid]
  rendered_key_sids       = [for s in local.pipeline_key_statements : s.Sid]
}

resource "aws_s3_bucket_policy" "transcripts" {
  bucket = var.bucket_name
  policy = jsonencode(merge(var.bucket_policy_id == null ? {} : { Id = var.bucket_policy_id }, { Version = "2012-10-17", Statement = concat(local.pipeline_bucket_statements, local.other_bucket_statements) }))

  lifecycle {
    precondition {
      condition     = length([for s in local.other_bucket_statements : s if contains(local.rendered_bucket_sids, try(s.Sid, ""))]) == 0
      error_message = "bucket_policy_other_statements repeats a statement this root renders; drop it from the private list."
    }
  }
}

resource "aws_kms_key_policy" "transcripts" {
  key_id = var.kms_key_id
  policy = jsonencode(merge(var.kms_policy_id == null ? {} : { Id = var.kms_policy_id }, { Version = "2012-10-17", Statement = concat(local.pipeline_key_statements, local.other_key_statements) }))

  lifecycle {
    precondition {
      condition     = length([for s in local.other_key_statements : s if contains(local.rendered_key_sids, try(s.Sid, ""))]) == 0
      error_message = "kms_policy_other_statements repeats a statement this root renders; drop it from the private list."
    }
  }
}
