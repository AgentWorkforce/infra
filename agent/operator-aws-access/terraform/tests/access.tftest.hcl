mock_provider "aws" {
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::941433935742:role/layered-infra-ops" }
  }
}

variables {
  target_account_id     = "941433935742"
  source_admin_role_arn = "arn:aws:iam::500268966557:role/layered-agent-admin-infra-ops-dev"
  access_level          = "administrator"
}

run "exact_operator_only" {
  command = plan
  assert {
    condition = (
      length(output.trust.Statement) == 1 &&
      aws_iam_role.operator.assume_role_policy == jsonencode(output.trust) &&
      output.trust.Statement[0].Effect == "Allow" &&
      output.trust.Statement[0].Action == "sts:AssumeRole" &&
      output.trust.Statement[0].Principal.AWS == "arn:aws:iam::500268966557:root" &&
      output.trust.Statement[0].Condition.StringEquals["aws:PrincipalArn"] == var.source_admin_role_arn
    )
    error_message = "Only the exact existing infra-ops administrator role may assume this role."
  }
  assert {
    condition     = aws_iam_role_policy_attachment.operator.policy_arn == "arn:aws:iam::aws:policy/AdministratorAccess" && aws_iam_role.operator.max_session_duration == 3600
    error_message = "The operator role matches existing admin access with bounded sessions."
  }
}

run "management_access_is_read_only" {
  command = plan
  variables {
    access_level      = "read_only"
    target_account_id = "904260146565"
  }
  assert {
    condition     = aws_iam_role_policy_attachment.operator.policy_arn == "arn:aws:iam::aws:policy/ReadOnlyAccess"
    error_message = "Organization management access does not grant administrator capabilities."
  }
}

run "wildcard_source_is_refused" {
  command = plan
  variables { source_admin_role_arn = "arn:aws:iam::500268966557:role/layered-agent-admin-infra-ops-dev*" }
  expect_failures = [var.source_admin_role_arn]
}

run "source_account_is_not_recreated" {
  command = plan
  variables { target_account_id = "500268966557" }
  expect_failures = [aws_iam_role.operator]
}

run "other_matching_source_is_refused" {
  command = plan
  variables { source_admin_role_arn = "arn:aws:iam::500268966557:role/layered-agent-admin-infra-ops-other" }
  expect_failures = [aws_iam_role.operator]
}
run "unreviewed_account_is_refused" {
  command = plan
  variables { target_account_id = "222222222222" }
  expect_failures = [aws_iam_role.operator]
}
run "management_admin_is_refused" {
  command = plan
  variables { target_account_id = "904260146565" }
  expect_failures = [aws_iam_role.operator]
}

run "sandbox_role_carries_the_sandbox_boundary" {
  command = plan
  variables { target_account_id = "380254366376" }
  assert {
    condition     = aws_iam_role.operator.permissions_boundary == "arn:aws:iam::380254366376:policy/pippen-agent-session-boundary"
    error_message = "Sandbox-OU roles must carry the account's pippen-agent-session-boundary, which the sandbox SCP requires."
  }
}

run "non_sandbox_role_has_no_boundary" {
  command = plan
  assert {
    condition     = output.permissions_boundary == null
    error_message = "Only inventory accounts that name a boundary get one."
  }
}
