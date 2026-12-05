mock_provider "aws" {}

variables {
  account_id = "111122223333"
  region     = "us-east-1"
}

run "default_creates_nothing" {
  command = plan

  assert {
    condition     = length(aws_iam_role_policy.diagnostic) == 0
    error_message = "without the private grant no policy is planned"
  }
}

run "enables_only_the_exact_request_for_fifteen_minutes" {
  command = plan

  variables {
    grant = jsondecode(file("tests/fixtures/grant.json"))
  }

  assert {
    condition = (
      length(aws_iam_role_policy.diagnostic) == 1 &&
      aws_iam_role_policy.diagnostic[0].name == "read-hosted-plan-diagnostic-47559995021-1" &&
      aws_iam_role_policy.diagnostic[0].role == "agent-broker-sessions-read"
    )
    error_message = "only an inline policy on the existing approval-tier role is enabled"
  }

  # Matches RUN_TAG_RE in the broker's request validation.
  assert {
    condition = alltrue([
      for statement in jsondecode(aws_iam_role_policy.diagnostic[0].policy).Statement :
      length(statement.Condition.StringEquals["aws:PrincipalTag/agent-run"]) >= 3 &&
      length(statement.Condition.StringEquals["aws:PrincipalTag/agent-run"]) <= 40 &&
      can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", statement.Condition.StringEquals["aws:PrincipalTag/agent-run"]))
    ])
    error_message = "the run tag must pass the broker's 3–40 character request validation"
  }

  assert {
    condition = aws_iam_role_policy.diagnostic[0].policy == jsonencode({
      Version = "2012-10-17"
      Statement = [
        {
          Sid      = "ReadOneAttemptDiagnostic"
          Effect   = "Allow"
          Action   = "s3:GetObject"
          Resource = "arn:aws:s3:::example.mock-hosted-plan-store/plans/hosted/example/47559995021-1/plan.err"
          Condition = {
            DateGreaterThanEquals = { "aws:CurrentTime" = "2026-12-05T20:15:00Z" }
            DateLessThan          = { "aws:CurrentTime" = "2026-12-05T20:30:00Z" }
            Bool                  = { "aws:SecureTransport" = "true" }
            StringEquals = {
              "aws:PrincipalTag/broker-request-id" = "cb-123456789abc"
              "aws:PrincipalTag/agent-run"         = "queue-plan-diag-47559995021-1"
              "aws:PrincipalTag/agent"             = "infra-ops-fixture"
              "aws:SourceIdentity"                 = "infra-ops-fixture"
              "aws:RequestedRegion"                = "us-east-1"
              "s3:ResourceAccount"                 = "111122223333"
            }
          }
        },
        {
          Sid      = "DecryptDiagnosticThroughS3"
          Effect   = "Allow"
          Action   = "kms:Decrypt"
          Resource = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000001"
          Condition = {
            DateGreaterThanEquals = { "aws:CurrentTime" = "2026-12-05T20:15:00Z" }
            DateLessThan          = { "aws:CurrentTime" = "2026-12-05T20:30:00Z" }
            StringEquals = {
              "aws:PrincipalTag/broker-request-id" = "cb-123456789abc"
              "aws:PrincipalTag/agent-run"         = "queue-plan-diag-47559995021-1"
              "aws:PrincipalTag/agent"             = "infra-ops-fixture"
              "aws:SourceIdentity"                 = "infra-ops-fixture"
              "aws:RequestedRegion"                = "us-east-1"
              "kms:ViaService"                     = "s3.us-east-1.amazonaws.com"
              "kms:CallerAccount"                  = "111122223333"
              "kms:EncryptionContext:aws:s3:arn"   = "arn:aws:s3:::example.mock-hosted-plan-store"
            }
          }
        },
      ]
    })
    error_message = "the policy must contain only the full object read and S3-mediated decrypt permissions"
  }
}

run "uses_exact_object_context_without_a_bucket_key" {
  command = plan

  variables {
    grant = merge(jsondecode(file("tests/fixtures/grant.json")), { bucket_key = false })
  }

  assert {
    condition = (
      jsondecode(aws_iam_role_policy.diagnostic[0].policy).Statement[1].Condition.StringEquals["kms:EncryptionContext:aws:s3:arn"] ==
      "arn:aws:s3:::example.mock-hosted-plan-store/plans/hosted/example/47559995021-1/plan.err"
    )
    error_message = "without a bucket key the decrypt context is the exact diagnostic object"
  }
}

run "stores_the_policy_in_mock_state" {
  command = apply

  variables {
    grant = jsondecode(file("tests/fixtures/grant.json"))
  }
}

run "retires_the_inline_policy" {
  command = plan

  variables {
    grant = null
  }

  assert {
    condition     = length(aws_iam_role_policy.diagnostic) == 0
    error_message = "disabling the grant must remove the policy created in the mocked state"
  }
}

run "rejects_an_object_prefix_with_a_wildcard" {
  command = plan

  variables {
    grant = merge(jsondecode(file("tests/fixtures/grant.json")), { state_key = "hosted/*/example.tfstate" })
  }

  expect_failures = [var.grant]
}

run "rejects_the_brokers_own_relay_identity" {
  command = plan

  variables {
    grant = merge(jsondecode(file("tests/fixtures/grant.json")), { source_identity = "layered-infra-ops" })
  }

  expect_failures = [var.grant]
}

run "rejects_a_region_outside_the_sessions_broker_ceiling" {
  command = plan

  variables {
    grant  = jsondecode(file("tests/fixtures/grant.json"))
    region = "us-west-2"
  }

  expect_failures = [var.region]
}
