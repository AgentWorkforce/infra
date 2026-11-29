output "queue_url" {
  description = "session-events queue URL."
  value       = module.pipeline.queue_url
}

output "event_source_mapping_max_concurrency" {
  description = "The mapping's MaximumConcurrency as planned."
  value       = var.max_concurrency
}

output "optional_schedules" {
  description = "Optional schedule rule names and states (reconcile and brief live in the module)."
  value       = { for k, r in aws_cloudwatch_event_rule.schedule : k => { name = r.name, state = r.state } }
}

output "function_environment_summary" {
  description = "Non-identifying summary of the managed function environment (null when not managed): variable count and whether skipCurrent is on."
  value = var.manage_function_environment ? {
    variables    = module.function_environment.variable_count
    skip_current = module.function_environment.skip_current
  } : null
}

output "briefs_queue_url" {
  description = "Push-summary queue URL (SESSION_BRIEF_QUEUE_URL), or null."
  value       = var.briefs_queue.create ? aws_sqs_queue.briefs["briefs"].id : null
}
