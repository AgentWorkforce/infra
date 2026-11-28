# A read-only SSO permission set for the prod EKS cluster (#owner-decisions 252485639653715968 follow-up: log and pod
# reads should not need AdministratorAccess).
#
# AWS side: eks:DescribeCluster on this one cluster, plus sts:GetCallerIdentity (enough for `aws eks update-kubeconfig`).
# Kubernetes side: an EKS access entry for the permission set's role with AmazonEKSViewPolicy in the named namespaces
# only: get/list/watch on workloads, pods/log and events there; no Secrets, no exec, attach or port-forward, no writes.
# Effective access is additive: this grants no writes, but any other RBAC or access grant to the same role would add
# to it. The entry carries no Kubernetes groups, so it adds no group-based binding of its own.

locals {
  aws_policy = {
    Version = "2012-10-17"
    Statement = [
      { Sid = "EksDescribeCluster", Effect = "Allow", Action = "eks:DescribeCluster", Resource = local.cluster_arn },
      { Sid = "Identity", Effect = "Allow", Action = "sts:GetCallerIdentity", Resource = "*" },
    ]
  }
  view_policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
  cluster_arn     = "arn:aws:eks:${var.region}:${var.target_account_id}:cluster/${var.cluster_name}"
  role_prefix     = "AWSReservedSSO_${var.permission_set_name}_"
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
  provider = aws.target
  # The name is matched in HCL below, never interpolated into a regex.
  path_prefix = "/aws-reserved/sso.amazonaws.com/"
  depends_on  = [aws_ssoadmin_account_assignment.this]
}

locals {
  # Exactly one role named AWSReservedSSO_<permission_set_name>_<16 hex>. STANDARD access entries take the exact
  # discovered role ARN, SSO path included.
  sso_roles = [for a in data.aws_iam_roles.sso.arns : a
    if startswith(element(split("/", a), length(split("/", a)) - 1), local.role_prefix)
    && can(regex("^[0-9a-f]{16}$", trimprefix(element(split("/", a), length(split("/", a)) - 1), local.role_prefix)))
  ]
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
      condition     = length(local.sso_roles) == 1
      error_message = "Expected exactly one AWSReservedSSO_<permission_set_name>_* role in the target account."
    }
  }
}

resource "aws_eks_access_policy_association" "view" {
  provider      = aws.target
  cluster_name  = var.cluster_name
  principal_arn = aws_eks_access_entry.this.principal_arn
  policy_arn    = local.view_policy_arn
  access_scope {
    type       = "namespace"
    namespaces = var.namespaces
  }
}
