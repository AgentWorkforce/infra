# Additional resource-scoped monitoring reads. The broker writes the agent tag
# from the verified requester's identity and intersects this policy with each
# request's session policy. The existing log filter and function read remain
# in the role's base policy.
locals {
  events_queue_arn = "arn:aws:sqs:${var.region}:${var.sessions_account_id}:96bulls-aws-sessions-prod-session-events"
  latency_agent    = { StringEquals = { "aws:PrincipalTag/agent" = "sessions-latency-owner" } }
}

resource "aws_iam_role_policy" "watch_reads" {
  role = aws_iam_role.read.name
  name = "session-pipeline-watch-reads"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "ReadIndexerDeadLetterQueueDepth"
        Effect    = "Allow"
        Action    = "sqs:GetQueueAttributes"
        Resource  = "${local.events_queue_arn}-dlq"
        Condition = { StringEquals = { "aws:PrincipalTag/agent" = "pipeline-handoff-sfmini" } }
      },
      {
        Sid       = "ReadLatencyQueueAttributes"
        Effect    = "Allow"
        Action    = ["sqs:GetQueueAttributes", "sqs:GetQueueUrl"]
        Resource  = [local.events_queue_arn, "${local.events_queue_arn}-dlq"]
        Condition = local.latency_agent
      },
      {
        Sid       = "QueryIndexerLogs"
        Effect    = "Allow"
        Action    = ["logs:StartQuery", "logs:GetQueryResults"]
        Resource  = [local.log_group_arn, "${local.log_group_arn}:*"]
        Condition = local.latency_agent
      },
      {
        Sid      = "ReadIndexerMapping"
        Effect   = "Allow"
        Action   = "lambda:GetEventSourceMapping"
        Resource = "arn:aws:lambda:${var.region}:${var.sessions_account_id}:event-source-mapping:*"
        Condition = { StringEquals = {
          "aws:PrincipalTag/agent" = "sessions-latency-owner"
          "lambda:FunctionArn"     = local.function_arn
        } }
      },
      {
        Sid      = "RegionalMetricAndMappingReadout"
        Effect   = "Allow"
        Action   = ["cloudwatch:GetMetricData", "cloudwatch:ListMetrics", "lambda:ListEventSourceMappings"]
        Resource = "*"
        Condition = { StringEquals = {
          "aws:PrincipalTag/agent" = "sessions-latency-owner"
          "aws:RequestedRegion"    = var.region
        } }
      },
      {
        Sid      = "ExcludeWatcherFunctionConfiguration"
        Effect   = "Deny"
        Action   = "lambda:GetFunctionConfiguration"
        Resource = "*"
        Condition = { StringEquals = {
          "aws:PrincipalTag/agent" = ["pipeline-handoff-sfmini", "sessions-latency-owner"]
        } }
      }
    ]
  })
}
