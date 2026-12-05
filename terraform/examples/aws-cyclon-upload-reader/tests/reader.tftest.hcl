mock_provider "aws" {}

variables {
  account_id      = "111111111111"
  region          = "us-east-1"
  broker_role_arn = "arn:aws:iam::222222222222:role/agent-cred-broker"
  bucket = {
    name     = "example.upload-metadata"
    key_root = "example"
  }
  tenant = {
    organization_id = "00000000-0000-0000-0000-000000000001"
    workspace_id    = "00000000-0000-0000-0000-000000000002"
  }
}

run "broker_only_workspace_listing" {
  command = plan

  assert {
    condition     = aws_iam_role.reader.max_session_duration == 3600
    error_message = "The broker's reader sessions must be capped at one hour."
  }

  assert {
    condition = jsondecode(aws_iam_role.reader.assume_role_policy) == {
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
            "ForAllValues:StringEquals" = { "aws:TagKeys" = ["broker-request-id", "agent-run", "agent-ns", "agent"] }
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
    error_message = "Only the exact broker may assume the role with all required request tags and SourceIdentity."
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.metadata.policy) == {
      Version = "2012-10-17"
      Statement = [
        {
          Sid      = "ListOneWorkspaceStagePrefix"
          Effect   = "Allow"
          Action   = "s3:ListBucket"
          Resource = "arn:aws:s3:::example.upload-metadata"
          Condition = {
            StringEquals = { "s3:ResourceAccount" = "111111111111" }
            StringLike   = { "s3:prefix" = "example/00000000-0000-0000-0000-000000000001/buffered-batches/v1/ws=00000000-0000-0000-0000-000000000002/*" }
          }
        },
        {
          Sid         = "DenyOtherBuckets"
          Effect      = "Deny"
          Action      = "s3:ListBucket"
          NotResource = "arn:aws:s3:::example.upload-metadata"
        },
        {
          Sid       = "DenyOtherPrefixes"
          Effect    = "Deny"
          Action    = "s3:ListBucket"
          Resource  = "arn:aws:s3:::example.upload-metadata"
          Condition = { StringNotLike = { "s3:prefix" = "example/00000000-0000-0000-0000-000000000001/buffered-batches/v1/ws=00000000-0000-0000-0000-000000000002/*" } }
        },
        {
          Sid       = "DenyDifferentBucketOwner"
          Effect    = "Deny"
          Action    = "s3:ListBucket"
          Resource  = "arn:aws:s3:::example.upload-metadata"
          Condition = { StringNotEquals = { "s3:ResourceAccount" = "111111111111" } }
        },
        {
          Sid       = "DenyNonListingActions"
          Effect    = "Deny"
          NotAction = "s3:ListBucket"
          Resource  = "*"
        },
      ]
    }
    error_message = "Allow only listing for the verified owner, bucket, organization and workspace, and explicitly deny every other read and write."
  }
}

run "reject_wildcard_tenant" {
  command = plan

  variables {
    tenant = {
      organization_id = "00000000-0000-0000-0000-000000000001"
      workspace_id    = "*"
    }
  }

  expect_failures = [var.tenant]
}

run "reject_nonbroker_principal" {
  command = plan

  variables {
    broker_role_arn = "arn:aws:iam::222222222222:root"
  }

  expect_failures = [var.broker_role_arn]
}

run "reject_noncommercial_region" {
  command = plan

  variables {
    region = "us-gov-west-1"
  }

  expect_failures = [var.region]
}

run "reject_adjacent_bucket_dots" {
  command = plan

  variables {
    bucket = {
      name     = "example..upload-metadata"
      key_root = "example"
    }
  }

  expect_failures = [var.bucket]
}
