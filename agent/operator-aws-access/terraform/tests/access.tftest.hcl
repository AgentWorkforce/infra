mock_provider "aws" {
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::222222222222:role/layered-infra-ops" }
  }
}

variables {
  target_account_id     = "222222222222"
  source_admin_role_arn = "arn:aws:iam::111111111111:role/layered-agent-admin-infra-ops-dev"
}

run "exact_operator_only" {
  command = plan
  assert {
    condition = (
      length(output.trust.Statement) == 1 &&
      output.trust.Statement[0].Action == "sts:AssumeRole" &&
      output.trust.Statement[0].Principal.AWS == "arn:aws:iam::111111111111:root" &&
      output.trust.Statement[0].Condition.StringEquals["aws:PrincipalArn"] == var.source_admin_role_arn
    )
    error_message = "Only the exact existing infra-ops administrator role may assume this role."
  }
  assert {
    condition     = aws_iam_role_policy_attachment.administrator.policy_arn == "arn:aws:iam::aws:policy/AdministratorAccess" && aws_iam_role.operator.max_session_duration == 3600
    error_message = "The operator role matches existing admin access with bounded sessions."
  }
}

run "source_role_not_host_or_wildcard" {
  command = plan
  variables { source_admin_role_arn = "arn:aws:iam::111111111111:role/layered-agent-infra-ops-*" }
  expect_failures = [var.source_admin_role_arn]
}

run "source_account_is_not_recreated" {
  command = plan
  variables { target_account_id = "111111111111" }
  expect_failures = [aws_iam_role.operator]
}
