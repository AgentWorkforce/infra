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
      aws_iam_role_policy.diagnostic[0].name == "read-hosted-plan-diagnostics" &&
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
          Sid    = "ReadTwoAttemptDiagnostics"
          Effect = "Allow"
          Action = "s3:GetObject"
          Resource = [
            "arn:aws:s3:::example.mock-queue-plan-store/plans/hosted/queue/47559995021-1/plan.err",
            "arn:aws:s3:::example.mock-cap-plan-store/plans/hosted/cap/47561588321-1/plan.err",
          ]
          Condition = {
            DateGreaterThanEquals = { "aws:CurrentTime" = "2026-12-05T20:15:00Z" }
            DateLessThan          = { "aws:CurrentTime" = "2026-12-05T20:30:00Z" }
            Bool                  = { "aws:SecureTransport" = "true" }
            StringEquals = {
              "aws:PrincipalTag/broker-request-id" = "cb-123456789abc"
              "aws:PrincipalTag/agent-run"         = "hosted-plan-diagnostics"
              "aws:PrincipalTag/agent"             = "infra-ops-fixture"
              "aws:SourceIdentity"                 = "infra-ops-fixture"
              "aws:RequestedRegion"                = "us-east-1"
              "s3:ResourceAccount"                 = "111122223333"
            }
          }
        },
        {
          Sid      = "DecryptQueueDelayDiagnosticThroughS3"
          Effect   = "Allow"
          Action   = "kms:Decrypt"
          Resource = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000001"
          Condition = {
            DateGreaterThanEquals = { "aws:CurrentTime" = "2026-12-05T20:15:00Z" }
            DateLessThan          = { "aws:CurrentTime" = "2026-12-05T20:30:00Z" }
            StringEquals = {
              "aws:PrincipalTag/broker-request-id" = "cb-123456789abc"
              "aws:PrincipalTag/agent-run"         = "hosted-plan-diagnostics"
              "aws:PrincipalTag/agent"             = "infra-ops-fixture"
              "aws:SourceIdentity"                 = "infra-ops-fixture"
              "aws:RequestedRegion"                = "us-east-1"
              "kms:ViaService"                     = "s3.us-east-1.amazonaws.com"
              "kms:CallerAccount"                  = "111122223333"
              "kms:EncryptionContext:aws:s3:arn"   = "arn:aws:s3:::example.mock-queue-plan-store"
            }
          }
        },
        {
          Sid      = "DecryptIndexerCapDiagnosticThroughS3"
          Effect   = "Allow"
          Action   = "kms:Decrypt"
          Resource = "arn:aws:kms:us-east-1:111122223333:key/00000000-0000-0000-0000-000000000002"
          Condition = {
            DateGreaterThanEquals = { "aws:CurrentTime" = "2026-12-05T20:15:00Z" }
            DateLessThan          = { "aws:CurrentTime" = "2026-12-05T20:30:00Z" }
            StringEquals = {
              "aws:PrincipalTag/broker-request-id" = "cb-123456789abc"
              "aws:PrincipalTag/agent-run"         = "hosted-plan-diagnostics"
              "aws:PrincipalTag/agent"             = "infra-ops-fixture"
              "aws:SourceIdentity"                 = "infra-ops-fixture"
              "aws:RequestedRegion"                = "us-east-1"
              "kms:ViaService"                     = "s3.us-east-1.amazonaws.com"
              "kms:CallerAccount"                  = "111122223333"
              "kms:EncryptionContext:aws:s3:arn"   = "arn:aws:s3:::example.mock-cap-plan-store/plans/hosted/cap/47561588321-1/plan.err"
            }
          }
        },
      ]
    })
    error_message = "the policy must contain only the two exact reads and their S3-mediated decrypt permissions"
  }
}

run "selects_the_encryption_context_for_each_object" {
  command = plan

  variables {
    grant = merge(jsondecode(file("tests/fixtures/grant.json")), {
      queue_delay = merge(jsondecode(file("tests/fixtures/grant.json")).queue_delay, { bucket_key = false })
      indexer_cap = merge(jsondecode(file("tests/fixtures/grant.json")).indexer_cap, { bucket_key = true })
    })
  }

  assert {
    condition = [
      for statement in slice(jsondecode(aws_iam_role_policy.diagnostic[0].policy).Statement, 1, 3) :
      statement.Condition.StringEquals["kms:EncryptionContext:aws:s3:arn"]
      ] == [
      "arn:aws:s3:::example.mock-queue-plan-store/plans/hosted/queue/47559995021-1/plan.err",
      "arn:aws:s3:::example.mock-cap-plan-store",
    ]
    error_message = "each decrypt statement selects its own exact bucket or object context"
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
    grant = merge(jsondecode(file("tests/fixtures/grant.json")), {
      indexer_cap = merge(jsondecode(file("tests/fixtures/grant.json")).indexer_cap, { state_key = "hosted/*/cap.tfstate" })
    })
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
