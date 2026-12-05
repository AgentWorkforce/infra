locals {
  run_tag = "hosted-queue-plan-diagnostic-47559995021-1"
  bucket  = var.grant == null ? null : "arn:aws:s3:::${var.grant.bucket_name}"
  object  = var.grant == null ? null : "${local.bucket}/plans/${trimsuffix(var.grant.state_key, ".tfstate")}/47559995021-1/plan.err"
  key     = var.grant == null ? null : "arn:aws:kms:${var.region}:${var.account_id}:key/${var.grant.kms_key_id}"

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

# The deployed broker already uses this approval-tier role. The broker's
# approved session policy must also name exactly the object and KMS key.
resource "aws_iam_role_policy" "diagnostic" {
  count = var.grant == null ? 0 : 1
  name  = "read-hosted-plan-diagnostic-47559995021-1"
  role  = "agent-broker-sessions-read"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ReadOneAttemptDiagnostic"
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = local.object
        Condition = merge(local.time_conditions, {
          StringEquals = merge(local.session_conditions, { "s3:ResourceAccount" = var.account_id })
          Bool         = { "aws:SecureTransport" = "true" }
        })
      },
      {
        Sid      = "DecryptDiagnosticThroughS3"
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = local.key
        Condition = merge(local.time_conditions, {
          StringEquals = merge(local.session_conditions, {
            "kms:ViaService"                   = "s3.${var.region}.amazonaws.com"
            "kms:CallerAccount"                = var.account_id
            "kms:EncryptionContext:aws:s3:arn" = var.grant.bucket_key ? local.bucket : local.object
          })
        })
      },
    ]
  })
}
