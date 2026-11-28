mock_provider "aws" {
  alias = "sso"
  mock_resource "aws_ssoadmin_permission_set" {
    defaults = { arn = "arn:aws:sso:::permissionSet/ssoins-0000000000000000/ps-0000000000000000" }
  }
}

mock_provider "aws" {
  alias = "target"
  mock_data "aws_iam_roles" {
    defaults = { arns = ["arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksReadOnly_0123456789abcdef"] }
  }
}

variables {
  sso_account_id        = "111111111111"
  sso_region            = "us-east-1"
  sso_instance_arn      = "arn:aws:sso:::instance/ssoins-0000000000000000"
  target_account_id     = "222222222222"
  region                = "us-east-1"
  cluster_name          = "test-cluster"
  principal             = { type = "GROUP", id = "00000000-0000-0000-0000-000000000000" }
  namespaces            = ["agent-relay", "sessions"]
  sso_admin_role_arn    = "arn:aws:iam::111111111111:role/sso-admin"
  target_admin_role_arn = "arn:aws:iam::222222222222:role/eks-access-admin"
}

run "aws_side_is_describe_list_only" {
  command = apply
  assert {
    condition = jsondecode(aws_ssoadmin_permission_set_inline_policy.this.inline_policy).Statement == [
      { Sid = "EksDescribeCluster", Effect = "Allow", Action = "eks:DescribeCluster", Resource = "arn:aws:eks:us-east-1:222222222222:cluster/test-cluster" },
      { Sid = "Identity", Effect = "Allow", Action = "sts:GetCallerIdentity", Resource = "*" },
    ]
    error_message = "The AWS policy is DescribeCluster on this one cluster plus sts:GetCallerIdentity, nothing else."
  }
  assert {
    condition     = aws_ssoadmin_permission_set.this.session_duration == "PT1H" && aws_ssoadmin_account_assignment.this.target_id == "222222222222" && aws_ssoadmin_account_assignment.this.principal_type == "GROUP"
    error_message = "One-hour sessions, assigned to the given principal in the target account only."
  }
}

run "kubernetes_side_is_view_only" {
  command = apply
  assert {
    condition     = aws_eks_access_policy_association.view.policy_arn == "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy" && aws_eks_access_policy_association.view.access_scope[0].type == "namespace" && toset(aws_eks_access_policy_association.view.access_scope[0].namespaces) == toset(["agent-relay", "sessions"])
    error_message = "Only AmazonEKSViewPolicy (no secrets, no exec, no writes), in the named namespaces only."
  }
  assert {
    condition     = length(aws_eks_access_entry.this.kubernetes_groups) == 0 && aws_eks_access_entry.this.type == "STANDARD"
    error_message = "The entry adds no Kubernetes groups of its own (existing RBAC can still add to effective access)."
  }
  assert {
    condition     = aws_eks_access_entry.this.principal_arn == "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksReadOnly_0123456789abcdef"
    error_message = "The access entry trusts the exact discovered SSO role ARN, path included."
  }
}

run "ambiguous_role_refused" {
  command = plan
  override_data {
    target = data.aws_iam_roles.sso
    values = { arns = [
      "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksReadOnly_0123456789abcdef",
      "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksReadOnly_fedcba9876543210",
    ] }
  }
  expect_failures = [aws_eks_access_entry.this]
}

run "bad_principal_type_refused" {
  command = plan
  variables {
    principal = { type = "ROLE", id = "x" }
  }
  expect_failures = [var.principal]
}

run "similar_role_names_are_not_matched" {
  # A name that only shares the prefix, or a different permission set whose name contains regex metacharacters, is
  # never selected: the match is a literal prefix plus exactly 16 hex characters.
  command = plan
  override_data {
    target = data.aws_iam_roles.sso
    values = { arns = [
      "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksReadOnlyAdmin_0123456789abcdef",
      "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksReadOnly_0123456789abcdef",
      "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksReadOnly_notahexsuffix123",
    ] }
  }
  assert {
    condition     = aws_eks_access_entry.this.principal_arn == "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksReadOnly_0123456789abcdef"
    error_message = "Only the exact permission set's role is selected."
  }
}

run "metacharacter_name_is_literal" {
  command = plan
  variables {
    permission_set_name = "Eks.Read+Only"
  }
  override_data {
    target = data.aws_iam_roles.sso
    values = { arns = ["arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/AWSReservedSSO_EksXReadOnly_0123456789abcdef"] }
  }
  expect_failures = [aws_eks_access_entry.this]
}

run "no_namespaces_refused" {
  command = plan
  variables {
    namespaces = []
  }
  expect_failures = [var.namespaces]
}

run "regional_identity_center_path_kept_exact" {
  # Identity Center may create the role under a regional path (/aws-reserved/sso.amazonaws.com/<region>/).
  command = plan
  override_data {
    target = data.aws_iam_roles.sso
    values = { arns = ["arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/eu-west-1/AWSReservedSSO_EksReadOnly_0123456789abcdef"] }
  }
  assert {
    condition     = aws_eks_access_entry.this.principal_arn == "arn:aws:iam::222222222222:role/aws-reserved/sso.amazonaws.com/eu-west-1/AWSReservedSSO_EksReadOnly_0123456789abcdef"
    error_message = "A regional Identity Center path is matched and passed through unchanged."
  }
}

run "session_duration_bounds" {
  command = plan
  variables {
    session_duration = "PT4H"
  }
}

run "session_duration_too_long_refused" {
  command = plan
  variables {
    session_duration = "PT12H"
  }
  expect_failures = [var.session_duration]
}

run "session_duration_mixed_and_minute_forms" {
  command = plan
  variables {
    session_duration = "PT1H30M"
  }
}

run "session_duration_minutes_at_lower_bound" {
  command = plan
  variables {
    session_duration = "PT60M"
  }
}

run "session_duration_minutes_over_upper_bound_refused" {
  command = plan
  variables {
    session_duration = "PT4H1M"
  }
  expect_failures = [var.session_duration]
}

run "session_duration_too_short_refused" {
  # Identity Center refuses account permission-set sessions under one hour.
  command = plan
  variables {
    session_duration = "PT45M"
  }
  expect_failures = [var.session_duration]
}

run "session_duration_malformed_refused" {
  command = plan
  variables {
    session_duration = "1h"
  }
  expect_failures = [var.session_duration]
}
