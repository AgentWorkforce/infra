output "variables" {
  description = "The rendered environment (sensitive)."
  value       = local.variables
  sensitive   = true
}

output "variable_count" {
  description = "How many variables the rendered environment has."
  value       = nonsensitive(length(local.variables))
}

output "skip_current" {
  description = "Whether the rendered environment turns skipCurrent on (read from the rendered map, not the input)."
  value       = nonsensitive(lookup(local.variables, local.skip_current_key, null) == "true")
}
