# Every value here is hosted-specific and comes from the private tfvars (SSM SecureString read by CI).
# Nothing hosted is committed: the defaults are the session pipeline's own constants, not hosted values.

variable "account_id" {
  description = "The hosted sessions account. The provider refuses any other."
  type        = string
  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be 12 digits."
  }
}

variable "region" {
  description = "The hosted sessions region."
  type        = string
}

variable "name_prefix" {
  description = "Prefix every pipeline resource name carries (the old stack's 96bulls-<stage>)."
  type        = string
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{2,40}[a-z0-9]$", var.name_prefix))
    error_message = "name_prefix must be 4-42 lowercase letters, digits or hyphens."
  }
}

variable "tags" {
  description = "Tags on the pipeline resources, exactly as live (the old stack's stack/component/repo tags)."
  type        = map(string)
  default     = {}
}

# --- The existing function and its role (imported as-is) ---

variable "function_name" {
  description = "The existing session-pipeline Lambda. Its code and environment stay with the pipeline's deploy until it publishes a pinned artifact (phase 2); this root wires everything around it."
  type        = string
}

variable "function_timeout_seconds" {
  description = "The function's live timeout. The queue's visibility timeout must be at least this."
  type        = number
  default     = 300
}

variable "role" {
  description = "The function's execution role, imported into state as-is (Khaliq, 2026-11-27). Every field must equal live, or the plan shows a diff and nothing is applied."
  type = object({
    name                 = string
    path                 = optional(string, "/")
    description          = optional(string, "")
    assume_role_policy   = string # JSON, as live
    max_session_duration = optional(number, 3600)
    permissions_boundary = optional(string)
    inline_policies      = optional(map(string), {}) # name => JSON policy document, as live
    managed_policy_arns  = optional(set(string), [])
    tags                 = optional(map(string), {})
  })
}

variable "log_group" {
  description = "The function's log group, if it exists and should be managed. null leaves it alone."
  type = object({
    retention_in_days = number
    tags              = optional(map(string), {})
  })
  default = null
}

# --- Transcripts bucket and key ---

variable "bucket_name" {
  description = "The transcripts bucket."
  type        = string
}

variable "key_prefix" {
  description = "Tenant key base under which manifests are written (TENANT_KEY_BASE)."
  type        = string
  default     = "96bulls"
}

variable "layout_version" {
  description = "Object layout version the pipeline reads (LAYOUT_VERSION)."
  type        = string
  default     = "v1"
}

variable "bucket_policy_other_statements" {
  description = "JSON array of every transcripts-bucket policy statement this root does not render (other stacks' grants, TLS and encryption denies, the ingest-edge cross-account grants), exactly as live. Private: never committed."
  type        = string
  validation {
    condition     = can(regex("^\\s*\\[", var.bucket_policy_other_statements)) && can(length(jsondecode(var.bucket_policy_other_statements)))
    error_message = "bucket_policy_other_statements must be a JSON array."
  }
}

variable "bucket_policy_id" {
  description = "The bucket policy's Id field, if live has one."
  type        = string
  default     = null
}

variable "kms_policy_id" {
  description = "The key policy's Id field, if live has one."
  type        = string
  default     = null
}

variable "kms_key_id" {
  description = "The transcripts KMS key (id or ARN)."
  type        = string
}

variable "kms_policy_other_statements" {
  description = "JSON array of every transcripts-key policy statement this root does not render (key administration, other stacks, the ingest-edge cross-account grants), exactly as live. Private: never committed."
  type        = string
  validation {
    condition     = can(regex("^\\s*\\[", var.kms_policy_other_statements)) && can(length(jsondecode(var.kms_policy_other_statements)))
    error_message = "kms_policy_other_statements must be a JSON array."
  }
}

variable "analysis_results" {
  description = "Analysis jobs (lane F1): the role may write, version-list and erase analysis results, and get data keys for them."
  type        = bool
  default     = false
}

variable "other_notifications" {
  description = "Every other live notification on the transcripts bucket, verbatim (for example the upload-inbox queue). aws_s3_bucket_notification owns the bucket's WHOLE notification configuration, so anything live that is missing here would be removed (the gate refuses that plan)."
  type = object({
    queues = optional(list(object({
      id            = string
      queue_arn     = string
      events        = list(string)
      filter_prefix = optional(string)
      filter_suffix = optional(string)
    })), [])
    lambda_functions = optional(list(object({
      id                  = string
      lambda_function_arn = string
      events              = list(string)
      filter_prefix       = optional(string)
      filter_suffix       = optional(string)
    })), [])
    topics = optional(list(object({
      id            = string
      topic_arn     = string
      events        = list(string)
      filter_prefix = optional(string)
      filter_suffix = optional(string)
    })), [])
    eventbridge = optional(bool, false)
  })
  default = {}
}

# --- Queues and mapping ---

variable "delivery_delay_seconds" {
  description = "Session-events queue delivery delay. Keep the 30-second adoption baseline and use the protected plan-only override for the reviewed 10-second target."
  type        = number
  default     = 30
}

variable "visibility_timeout_seconds" {
  description = "session-events visibility timeout (old stack: 6 x 300 = 1800)."
  type        = number
  default     = 1800
}

variable "max_concurrency" {
  description = "Event source mapping MaximumConcurrency. Self-host's module default is 4; the hosted value is set in the private tfvars, equal to live."
  type        = number
  default     = 4
  validation {
    condition     = var.max_concurrency >= 2 && var.max_concurrency <= 1000
    error_message = "max_concurrency must be 2-1000."
  }
}

# --- Schedules ---

variable "reconcile_minutes" {
  description = "Reconcile schedule period."
  type        = number
  default     = 30
}

variable "briefs_enabled" {
  description = "The brief schedule's state. Enabling briefs in production needs its own go from Khaliq."
  type        = bool
  default     = false
}

variable "overlap_alerts" {
  description = "Mirror the old stack's overlapAlerts settings: add its object-root S3/KMS grants. Must equal the overlapAlerts schedule's enabled state. Default off; private environment settings and production activation have separate gates."
  type        = bool
  default     = false
  validation {
    condition     = var.overlap_alerts == lookup(var.optional_schedules, "overlapAlerts", false)
    error_message = "overlap_alerts and optional_schedules.overlapAlerts must both be true to enable the lane; omit the schedule or set it false when overlap_alerts is false."
  }
}

variable "optional_schedules" {
  description = "Optional schedule groups the old stack declared per stage (analysisCache, semanticCopy, analysisJob, bufferedSearchFeed, bufferedErasureDelete, overlapAlerts): key => enabled. Absent keys plan nothing."
  type        = map(bool)
  default     = {}
  validation {
    condition     = alltrue([for k in keys(var.optional_schedules) : contains(["analysisCache", "semanticCopy", "analysisJob", "bufferedSearchFeed", "bufferedErasureDelete", "overlapAlerts"], k)])
    error_message = "optional_schedules keys: analysisCache, semanticCopy, analysisJob, bufferedSearchFeed, bufferedErasureDelete, overlapAlerts."
  }
}

# --- Session read API outcome alarm (new: off by default, outside the import-only adoption) ---

variable "read_api_outcome_alarm" {
  description = <<-EOT
    The session read API's replay outcome alarm (ported from relayhistory-pipeline stacks/aws/session-read-api.ts at
    518696c5): three log metric filters on the read API function's log group, one metric-math alarm on the share of
    replay requests (GET /v1/sessions/:sessionId/events) answered 501 or 503, and one alarm on handled init failures
    ("read api init failed", which the share cannot see). null (the default) plans nothing, so the
    import-only adoption plan is unchanged; setting it is its own reviewed create plan, never part of an import. Neither
    alarm has an action (no approved destination): they expose ALARM state only. function_name is the live read API
    function (private tfvars); the log group must exist. Defaults: more than 50% over one 30-minute window, with at least
    20 replay requests in it.
  EOT
  type = object({
    function_name     = string
    threshold_percent = optional(number, 50)
    window_minutes    = optional(number, 30)
    min_requests      = optional(number, 20)
  })
  default = null
  validation {
    condition     = var.read_api_outcome_alarm == null || can(regex("^[A-Za-z0-9_-]{1,64}$", var.read_api_outcome_alarm.function_name))
    error_message = "read_api_outcome_alarm.function_name must be a Lambda function name (1-64 letters, digits, hyphens or underscores)."
  }
  validation {
    condition     = var.read_api_outcome_alarm == null || try(var.read_api_outcome_alarm.threshold_percent >= 1 && var.read_api_outcome_alarm.threshold_percent <= 99, false)
    error_message = "read_api_outcome_alarm.threshold_percent must be a number from 1 to 99."
  }
  validation {
    condition     = var.read_api_outcome_alarm == null || try(var.read_api_outcome_alarm.window_minutes >= 5 && var.read_api_outcome_alarm.window_minutes <= 360 && floor(var.read_api_outcome_alarm.window_minutes) == var.read_api_outcome_alarm.window_minutes, false)
    error_message = "read_api_outcome_alarm.window_minutes must be an integer from 5 to 360."
  }
  validation {
    condition     = var.read_api_outcome_alarm == null || try(var.read_api_outcome_alarm.min_requests >= 1 && var.read_api_outcome_alarm.min_requests <= 1000000 && floor(var.read_api_outcome_alarm.min_requests) == var.read_api_outcome_alarm.min_requests, false)
    error_message = "read_api_outcome_alarm.min_requests must be an integer from 1 to 1000000."
  }
}

# --- Secret ---

variable "secret_name" {
  description = "The pipeline secret container's name. Its value is set out of band and never managed here."
  type        = string
}

variable "secret_description" {
  description = "The secret's description, as live."
  type        = string
  default     = "96bulls session pipeline: Supabase HoopDb URL and ClickHouse ingest credentials (JSON)"
}

# --- Import ids (live identifiers; private) ---

variable "import_ids" {
  description = "Live identifiers for the first plan's imports. Once in state, the import blocks are no-ops."
  type = object({
    event_source_mapping_uuid = string
    secret_arn                = string
    # permission key (reconcile, reconcile_continue, brief, or an optional schedule's) => live statement id
    permission_statement_ids = map(string)
  })
}

variable "import_existing" {
  description = "Plan the first-run imports. true for every real plan; false only for offline rendering tests (mock providers cannot import)."
  type        = bool
  default     = true
}

# --- Function environment (off by default; see function_environment.tf) ---

variable "manage_function_environment" {
  description = "Own the session-pipeline function's environment variables here (import as-is first). Requires the pipeline deploy to be code-only; see function_environment.tf."
  type        = bool
  default     = false
}

variable "function_environment" {
  description = "The function's environment variables exactly as live (private tfvars), excluding SEARCH_INDEX_SKIP_CURRENT_ENABLED. Redacted in plan output and CI logs; stored in the saved plan and state (SSE-KMS, private state bucket)."
  type        = map(string)
  default     = {}
  sensitive   = true
  validation {
    condition     = !contains(keys(var.function_environment), "SEARCH_INDEX_SKIP_CURRENT_ENABLED")
    error_message = "Set skipCurrent with search_index_skip_current_enabled, not in function_environment."
  }
}

variable "search_index_skip_current_enabled" {
  description = "Render SEARCH_INDEX_SKIP_CURRENT_ENABLED = \"true\" (absent when false). Off until separately approved; needs SEARCH_INDEX_ENABLED = \"1\" and manage_function_environment."
  type        = bool
  default     = false
  validation {
    condition     = !var.search_index_skip_current_enabled || (var.manage_function_environment && lookup(nonsensitive(var.function_environment), "SEARCH_INDEX_ENABLED", "0") == "1")
    error_message = "search_index_skip_current_enabled needs manage_function_environment and SEARCH_INDEX_ENABLED = \"1\" (the worker reads the flag only with search indexing on)."
  }
}

variable "resource_tags" {
  description = "Extra tags per resource, merged over tags, exactly as live (for example the old stack's per-resource id tags). Keys: queue, dlq, event_source_mapping, reconcile_rule, brief_rule, alarm_dlq_not_empty, alarm_backlog_age, alarm_errors, secret, schedule_<key>. Private: lives in the tfvars."
  type        = map(map(string))
  default     = {}
  validation {
    condition     = alltrue([for k in keys(var.resource_tags) : contains(["queue", "dlq", "event_source_mapping", "reconcile_rule", "brief_rule", "alarm_dlq_not_empty", "alarm_backlog_age", "alarm_errors", "secret"], k) || can(regex("^schedule_", k))])
    error_message = "resource_tags keys: queue, dlq, event_source_mapping, reconcile_rule, brief_rule, alarm_dlq_not_empty, alarm_backlog_age, alarm_errors, secret, schedule_<key>."
  }
}

variable "queue_max_message_size" {
  description = "MaximumMessageSize (bytes) of the events queue and DLQ, as live."
  type        = number
  default     = null
  validation {
    condition     = var.queue_max_message_size == null ? true : (var.queue_max_message_size >= 1024 && var.queue_max_message_size <= 1048576)
    error_message = "queue_max_message_size must be 1024 to 1048576 bytes."
  }
}

variable "event_source_metrics" {
  description = "Event source mapping metrics_config, as live (for example [\"EventCount\"])."
  type        = list(string)
  default     = []
}

variable "briefs_queue" {
  description = "Push-summary queue. create plans the queue, DLQ, policy, alarm and a DISABLED mapping; esm_enabled turns consumption on (production enablement, held)."
  type = object({
    create            = optional(bool, false)
    esm_enabled       = optional(bool, false)
    max_concurrency   = optional(number, 2)
    batch_size        = optional(number, 10)
    max_receive_count = optional(number, 8)
    # The contract's producer is the ingest writer: it sends the hint right after the authoritative manifest CAS.
    # Its sending identities (for example the srv-writer IAM principal) come from the private tfvars. Empty: only the
    # pipeline role (recovery sweep) can send. Send-only, TLS-only.
    producer_principal_arns = optional(list(string), [])
  })
  default = {}
  validation {
    condition     = var.briefs_queue.max_concurrency >= 2 && var.briefs_queue.max_concurrency <= 1000 && var.briefs_queue.batch_size >= 1 && var.briefs_queue.batch_size <= 10
    error_message = "briefs_queue: max_concurrency 2-1000, batch_size 1-10."
  }
  validation {
    condition     = !var.briefs_queue.esm_enabled || var.briefs_queue.create
    error_message = "briefs_queue.esm_enabled needs create."
  }
  validation {
    condition     = alltrue([for a in var.briefs_queue.producer_principal_arns : can(regex("^arn:aws(-[a-z]+)*:iam::[0-9]{12}:(role|user)(/[A-Za-z0-9+=,.@_-]+)+$", a))])
    error_message = "briefs_queue.producer_principal_arns: exact IAM role or user ARNs only (no wildcard, account root or service principal)."
  }
  validation {
    condition     = var.briefs_queue.max_receive_count >= 1 && var.briefs_queue.max_receive_count <= 1000 && floor(var.briefs_queue.max_receive_count) == var.briefs_queue.max_receive_count
    error_message = "briefs_queue.max_receive_count must be a whole number from 1 to 1000 (SQS's redrive range)."
  }
}
