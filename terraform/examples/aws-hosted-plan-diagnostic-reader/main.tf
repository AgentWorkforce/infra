locals {
  run_tag = "hosted-plan-diagnostics"
  attempts = var.grant == null ? [] : [
    { sid = "QueueDelay", id = "47559995021-1", store = var.grant.queue_delay },
    { sid = "IndexerCap", id = "47561588321-1", store = var.grant.indexer_cap },
  ]

  diagnostics = [
    for attempt in local.attempts : {
      sid        = attempt.sid
      bucket     = "arn:aws:s3:::${attempt.store.bucket_name}"
      object     = "arn:aws:s3:::${attempt.store.bucket_name}/plans/${trimsuffix(attempt.store.state_key, ".tfstate")}/${attempt.id}/plan.err"
      key        = "arn:aws:kms:${var.region}:${var.account_id}:key/${attempt.store.kms_key_id}"
      bucket_key = attempt.store.bucket_key
    }
  ]

  session_conditions = var.grant == null ? null : {
    "aws:PrincipalTag/broker-request-id" = var.grant.request_id
    "aws:PrincipalTag/agent-run"         = local.run_tag
    "aws:PrincipalTag/agent"             = var.grant.source_identity
    "aws:SourceIdentity"                 = var.grant.source_identity
    "aws:RequestedRegion"                = var.region
  }

  time_conditions = var.grant == null ? null : {
    DateGreaterThanEquals = { "aws:CurrentTime" = var.grant.starts_at }
    DateLessThan          = { "aws:CurrentTime" = timeadd(var.grant.starts_at, "15m") }
  }
}

# The deployed broker already uses this approval-tier role. The approved
# session policy must also name exactly the diagnostic objects and their keys.
resource "aws_iam_role_policy" "diagnostic" {
  count = var.grant == null ? 0 : 1
  name  = "read-hosted-plan-diagnostics"
  role  = "agent-broker-sessions-read"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [{
        Sid      = "ReadTwoAttemptDiagnostics"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = [for diagnostic in local.diagnostics : diagnostic.object]
        Condition = merge(local.time_conditions, {
          StringEquals = merge(local.session_conditions, { "s3:ResourceAccount" = var.account_id })
          Bool         = { "aws:SecureTransport" = "true" }
        })
      }],
      [
        for diagnostic in local.diagnostics : {
          Sid      = "Decrypt${diagnostic.sid}DiagnosticThroughS3"
          Effect   = "Allow"
          Action   = "kms:Decrypt"
          Resource = diagnostic.key
          Condition = merge(local.time_conditions, {
            StringEquals = merge(local.session_conditions, {
              "kms:ViaService"                   = "s3.${var.region}.amazonaws.com"
              "kms:CallerAccount"                = var.account_id
              "kms:EncryptionContext:aws:s3:arn" = diagnostic.bucket_key ? diagnostic.bucket : diagnostic.object
            })
          })
        }
      ]
    )
  })
}
