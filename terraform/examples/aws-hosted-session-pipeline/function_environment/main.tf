# Renders the session-pipeline function's environment: the supplied variables, plus the skipCurrent flag only while
# it is on (off removes the key, so the function reads its built-in default). No provider, no resources.

locals {
  skip_current_key = "SEARCH_INDEX_SKIP_CURRENT_ENABLED"
  variables = merge(
    var.variables,
    var.skip_current_enabled ? { (local.skip_current_key) = "true" } : {},
  )
}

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
