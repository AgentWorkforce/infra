output "role_name" {
  description = "The read-only role's name (the credential is issued by the applying job, never output)."
  value       = postgresql_role.readonly.name
}

output "column_grants" {
  description = "Table => columns the role may SELECT in the sessions schema."
  value       = local.column_grants
}
