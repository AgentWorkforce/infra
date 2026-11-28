# Renders the session-pipeline function's environment: the supplied variables, plus the skipCurrent flag only while
# it is on (off removes the key, so the function reads its built-in default). No provider, no resources.

locals {
  skip_current_key = "SEARCH_INDEX_SKIP_CURRENT_ENABLED"
  variables = merge(
    var.variables,
    var.skip_current_enabled ? { (local.skip_current_key) = "true" } : {},
  )
}
