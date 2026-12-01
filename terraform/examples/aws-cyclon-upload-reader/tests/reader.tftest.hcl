mock_provider "aws" {}

variables {
  account_id      = "111111111111"
  region          = "us-east-1"
  broker_role_arn = "arn:aws:iam::222222222222:role/agent-cred-broker"
  bucket = {
    name     = "example-upload-metadata"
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
    condition = alltrue([
      for s in jsondecode(aws_iam_role.reader.assume_role_policy).Statement :
      s.Principal == { AWS = var.broker_role_arn }
    ]) && aws_iam_role.reader.max_session_duration == 3600
    error_message = "Only the exact broker may assume the reader, for sessions of at most one hour."
  }

  assert {
    condition = one([
      for s in jsondecode(aws_iam_role.reader.assume_role_policy).Statement : s
      if s.Action == "sts:AssumeRole"
    ]).Condition.Null["sts:SourceIdentity"] == "false"
    error_message = "AssumeRole must require the broker's SourceIdentity."
  }

  assert {
    condition = [
      for s in jsondecode(aws_iam_role_policy.metadata.policy).Statement :
      { Action = s.Action, Resource = s.Resource, Condition = s.Condition }
      if s.Effect == "Allow"
      ] == [{
        Action   = "s3:ListBucket"
        Resource = "arn:aws:s3:::example-upload-metadata"
        Condition = {
          StringEquals = { "s3:ResourceAccount" = "111111111111" }
          StringLike   = { "s3:prefix" = "example/00000000-0000-0000-0000-000000000001/buffered-batches/v1/ws=00000000-0000-0000-0000-000000000002/*" }
        }
    }]
    error_message = "The sole grant must limit listing to the verified bucket owner, organization and workspace prefix."
  }

  assert {
    condition = one([
      for s in jsondecode(aws_iam_role_policy.metadata.policy).Statement : s
      if s.Sid == "DenyNonListingActions"
    ]).NotAction == "s3:ListBucket"
    error_message = "Deny every action except prefix-constrained listing, including object-body reads."
  }

  assert {
    condition = one([
      for s in jsondecode(aws_iam_role_policy.metadata.policy).Statement : s
      if s.Sid == "DenyOtherPrefixes"
    ]).Condition.StringNotLike["s3:prefix"] == local.stage_glob
    error_message = "Explicitly deny a missing or mismatched workspace prefix."
  }

  assert {
    condition = one([
      for s in jsondecode(aws_iam_role_policy.metadata.policy).Statement : s
      if s.Sid == "DenyOtherBuckets"
      ]) == {
      Sid         = "DenyOtherBuckets"
      Effect      = "Deny"
      Action      = "s3:ListBucket"
      NotResource = "arn:aws:s3:::example-upload-metadata"
    }
    error_message = "Resource policies cannot grant this role listing on another bucket."
  }

  assert {
    condition = one([
      for s in jsondecode(aws_iam_role_policy.metadata.policy).Statement : s
      if s.Sid == "DenyDifferentBucketOwner"
    ]).Condition.StringNotEquals["s3:ResourceAccount"] == var.account_id
    error_message = "A name match cannot grant listing when the bucket owner differs."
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
