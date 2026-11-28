output "permission_set_arn" {
  description = "The read-only permission set."
  value       = aws_ssoadmin_permission_set.this.arn
}

output "access_entry_principal_arn" {
  description = "The SSO role the cluster's access entry trusts (path removed)."
  value       = aws_eks_access_entry.this.principal_arn
}
