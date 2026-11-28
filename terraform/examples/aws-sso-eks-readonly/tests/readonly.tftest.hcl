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
  sso_account_id    = "111111111111"
  sso_region        = "us-east-1"
  sso_instance_arn  = "arn:aws:sso:::instance/ssoins-0000000000000000"
  target_account_id = "222222222222"
  region            = "us-east-1"
  cluster_name      = "test-cluster"
  principal         = { type = "GROUP", id = "00000000-0000-0000-0000-000000000000" }
}

run "aws_side_is_describe_list_only" {
  command = apply
  assert {
    condition = alltrue([for s in jsondecode(aws_ssoadmin_permission_set_inline_policy.this.inline_policy).Statement :
    s.Effect == "Allow" && alltrue([for a in flatten([s.Action]) : can(regex("^(eks:(Describe|List)\\*|sts:GetCallerIdentity)$", a))])])
    error_message = "The AWS policy allows only eks:Describe*, eks:List* and sts:GetCallerIdentity."
  }
  assert {
    condition     = aws_ssoadmin_permission_set.this.session_duration == "PT1H" && aws_ssoadmin_account_assignment.this.target_id == "222222222222" && aws_ssoadmin_account_assignment.this.principal_type == "GROUP"
    error_message = "One-hour sessions, assigned to the given principal in the target account only."
  }
}

run "kubernetes_side_is_view_only" {
  command = apply
  assert {
    condition     = aws_eks_access_policy_association.view.policy_arn == "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy" && aws_eks_access_policy_association.view.access_scope[0].type == "cluster"
    error_message = "Only AmazonEKSViewPolicy (Kubernetes view: no secrets, no exec, no writes)."
  }
  assert {
    condition     = length(aws_eks_access_entry.this.kubernetes_groups) == 0 && aws_eks_access_entry.this.type == "STANDARD"
    error_message = "No Kubernetes groups, so no other RBAC binding can widen access."
  }
  assert {
    condition     = aws_eks_access_entry.this.principal_arn == "arn:aws:iam::222222222222:role/AWSReservedSSO_EksReadOnly_0123456789abcdef"
    error_message = "The access entry trusts the SSO role ARN with its path removed."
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
