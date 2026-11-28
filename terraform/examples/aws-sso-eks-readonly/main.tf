# A read-only SSO permission set for the prod EKS cluster (#owner-decisions 252485639653715968 follow-up: log and pod
# reads should not need AdministratorAccess).
#
# AWS side: eks:Describe*/List* and sts:GetCallerIdentity, nothing else (enough for `aws eks update-kubeconfig`).
# Kubernetes side: an EKS access entry for the permission set's role with AmazonEKSViewPolicy at cluster scope, i.e.
# the Kubernetes "view" role: get/list/watch on workloads, pods/log and events; no Secrets, no exec, attach or
# port-forward, no writes. No Kubernetes groups, so no other RBAC binding can widen it.

locals {
  aws_policy = {
    Version = "2012-10-17"
    Statement = [
      { Sid = "EksRead", Effect = "Allow", Action = ["eks:Describe*", "eks:List*"], Resource = "*" },
      { Sid = "Identity", Effect = "Allow", Action = "sts:GetCallerIdentity", Resource = "*" },
    ]
  }
  view_policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
  role_regex      = "^AWSReservedSSO_${var.permission_set_name}_[0-9a-f]{16}$"
}

resource "aws_ssoadmin_permission_set" "this" {
  provider         = aws.sso
  name             = var.permission_set_name
  description      = "Read-only: EKS describe/list and Kubernetes view (no secrets, no exec) on ${var.cluster_name}"
  instance_arn     = var.sso_instance_arn
  session_duration = var.session_duration
  tags             = var.tags
}

resource "aws_ssoadmin_permission_set_inline_policy" "this" {
  provider           = aws.sso
  instance_arn       = var.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.this.arn
  inline_policy      = jsonencode(local.aws_policy)
}

resource "aws_ssoadmin_account_assignment" "this" {
  provider           = aws.sso
  instance_arn       = var.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.this.arn
  principal_type     = var.principal.type
  principal_id       = var.principal.id
  target_type        = "AWS_ACCOUNT"
  target_id          = var.target_account_id
  depends_on         = [aws_ssoadmin_permission_set_inline_policy.this]
}

# Identity Center creates the role in the target account when the assignment lands; read it back by name.
data "aws_iam_roles" "sso" {
  provider    = aws.target
  name_regex  = local.role_regex
  path_prefix = "/aws-reserved/sso.amazonaws.com/"
  depends_on  = [aws_ssoadmin_account_assignment.this]
}

locals {
  # EKS access entries take the role ARN without its /aws-reserved/sso.amazonaws.com/ path.
  # Exactly one role is required (the access entry's precondition refuses anything else).
  sso_roles    = [for a in data.aws_iam_roles.sso.arns : replace(a, "/:role\\/.*\\//", ":role/")]
  sso_role_arn = length(local.sso_roles) == 1 ? local.sso_roles[0] : "invalid: expected exactly one AWSReservedSSO role"
}

resource "aws_eks_access_entry" "this" {
  provider          = aws.target
  cluster_name      = var.cluster_name
  principal_arn     = local.sso_role_arn
  type              = "STANDARD"
  kubernetes_groups = []
  tags              = var.tags

  lifecycle {
    precondition {
      condition     = length(data.aws_iam_roles.sso.arns) == 1
      error_message = "Expected exactly one AWSReservedSSO_<permission_set_name>_* role in the target account."
    }
  }
}

resource "aws_eks_access_policy_association" "view" {
  provider      = aws.target
  cluster_name  = var.cluster_name
  principal_arn = aws_eks_access_entry.this.principal_arn
  policy_arn    = local.view_policy_arn
  access_scope { type = "cluster" }
}
