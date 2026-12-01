locals {
  bucket_arn = "arn:aws:s3:::${var.bucket.name}"
  # UUIDs pass through the pipeline's layoutComponent unchanged.
  stage_prefix = "${var.bucket.key_root}/${var.tenant.organization_id}/buffered-batches/v1/ws=${var.tenant.workspace_id}/"
  stage_glob   = "${local.stage_prefix}*"
  tag_keys     = ["broker-request-id", "agent-run", "agent-ns", "agent"]

  trust = {
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "BrokerAssumeWithRequestContext"
        Effect    = "Allow"
        Principal = { AWS = var.broker_role_arn }
        Action    = "sts:AssumeRole"
        Condition = {
          StringLike = { "aws:RequestTag/broker-request-id" = "cb-*" }
          Null = {
            "aws:RequestTag/agent-run" = "false"
            "aws:RequestTag/agent-ns"  = "false"
            "aws:RequestTag/agent"     = "false"
            "sts:SourceIdentity"       = "false"
          }
        }
      },
      {
        Sid       = "BrokerSessionTags"
        Effect    = "Allow"
        Principal = { AWS = var.broker_role_arn }
        Action    = "sts:TagSession"
        Condition = {
          "ForAllValues:StringEquals" = { "aws:TagKeys" = local.tag_keys }
          StringLike                  = { "aws:RequestTag/broker-request-id" = "cb-*" }
        }
      },
      {
        Sid       = "BrokerSourceIdentity"
        Effect    = "Allow"
        Principal = { AWS = var.broker_role_arn }
        Action    = "sts:SetSourceIdentity"
        Condition = { StringLike = { "sts:SourceIdentity" = "?*" } }
      },
    ]
  }

  # S3 authorizes HeadObject as GetObject, which also permits download.
  # Listing supplies existence, modification time, size, and ETag without
  # either object contents or custom object metadata.
  metadata_permissions = {
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ListOneWorkspaceStagePrefix"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
        Resource = local.bucket_arn
        Condition = {
          StringEquals = { "s3:ResourceAccount" = var.account_id }
          StringLike   = { "s3:prefix" = local.stage_glob }
        }
      },
      {
        Sid         = "DenyOtherBuckets"
        Effect      = "Deny"
        Action      = "s3:ListBucket"
        NotResource = local.bucket_arn
      },
      {
        Sid       = "DenyOtherPrefixes"
        Effect    = "Deny"
        Action    = "s3:ListBucket"
        Resource  = local.bucket_arn
        Condition = { StringNotLike = { "s3:prefix" = local.stage_glob } }
      },
      {
        Sid       = "DenyDifferentBucketOwner"
        Effect    = "Deny"
        Action    = "s3:ListBucket"
        Resource  = local.bucket_arn
        Condition = { StringNotEquals = { "s3:ResourceAccount" = var.account_id } }
      },
      {
        Sid       = "DenyNonListingActions"
        Effect    = "Deny"
        NotAction = "s3:ListBucket"
        Resource  = "*"
      },
    ]
  }
}

resource "aws_iam_role" "reader" {
  name                 = "agent-broker-cyclon-upload-reader"
  description          = "Broker-only Cyclon legacy buffered upload metadata reader"
  assume_role_policy   = jsonencode(local.trust)
  max_session_duration = 3600
  tags                 = { "managed-by" = "aws-cred-broker" }
}

resource "aws_iam_role_policy" "metadata" {
  name   = "list-cyclon-buffered-upload-metadata"
  role   = aws_iam_role.reader.id
  policy = jsonencode(local.metadata_permissions)
}
