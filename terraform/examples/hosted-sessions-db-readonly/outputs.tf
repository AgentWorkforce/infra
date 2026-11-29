output "role_name" {
  description = "The read-only role's name (the credential is issued by the applying job, never output)."
  value       = postgresql_role.readonly.name
}

output "functions" {
  description = "The check functions the role may call, in the <role>_ops schema."
  value       = sort(keys(local.functions))
}
