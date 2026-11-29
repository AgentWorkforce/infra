variable "database" {
  description = "Name of the hosted sessions database (the one the pipeline's runtime roles connect to). Private tfvars."
  type        = string
}

variable "role_name" {
  description = "Login role for read-only operational checks; its functions live in <role_name>_ops."
  type        = string
  default     = "sessions_readonly"
  validation {
    condition     = can(regex("^[a-z_][a-z0-9_]{0,62}$", var.role_name))
    error_message = "role_name must be a lowercase Postgres identifier."
  }
}

variable "password_wo" {
  description = "Login password, write-only: sent to Postgres and never stored in plan or state. Supplied by the applying CI job; rotate by changing password_wo_version."
  type        = string
  sensitive   = true
  ephemeral   = true
}

variable "password_wo_version" {
  description = "Bump to send a new password_wo (rotation)."
  type        = number
  default     = 1
}

variable "connection_limit" {
  description = "Concurrent connections the role may hold."
  type        = number
  default     = 3
  validation {
    condition     = var.connection_limit >= 1 && var.connection_limit <= 10
    error_message = "connection_limit must be 1 to 10."
  }
}

variable "statement_timeout_ms" {
  description = "Default statement_timeout for the role's sessions. A session can SET a different value, so it is a default guard, not a hard bound."
  type        = number
  default     = 30000
  validation {
    condition     = var.statement_timeout_ms >= 1000 && var.statement_timeout_ms <= 300000
    error_message = "statement_timeout_ms must be 1000 to 300000."
  }
}

variable "org_id_tables" {
  description = "sessions.* tables the admission gate scans (ingest_*, upload_*): the gap functions count unadmitted orgs that have a row in them (counts only, never ids). Names only, from the pipeline's schema; the pattern admits any ingest_*/upload_* name, so the reviewed list is the actual scope."
  type        = list(string)
  # The admission gate's tables as of 2026-11-25 (sessions ingest_*/upload_* with org_id, minus migration 041000's
  # frozen-copy and control-head exclusions; ingest_seed_source_epochs is read separately). Re-derive at apply time
  # from the same predicate: the list drifts as migrations land, and the reviewed list is the actual scope.
  default = [
    "ingest_acquisition_enrollment",
    "ingest_acquisition_grants",
    "ingest_acquisition_operations",
    "ingest_acquisition_owners",
    "ingest_acquisition_revoked_grants",
    "ingest_acquisition_revoked_lineages",
    "ingest_batches",
    "ingest_buffer_outbox",
    "ingest_claim_attempts",
    "ingest_claim_sessions",
    "ingest_control_receipts",
    "ingest_custody_imports",
    "ingest_custody_records",
    "ingest_fence_owners",
    "ingest_fence_versions",
    "ingest_history_mask_pages",
    "ingest_history_native_locations",
    "ingest_history_plans",
    "ingest_history_pointer_refs",
    "ingest_history_privacy_outbox",
    "ingest_history_required_scopes",
    "ingest_history_scope_builds",
    "ingest_history_scope_current",
    "ingest_history_scope_keys",
    "ingest_history_scope_owners",
    "ingest_history_scope_versions",
    "ingest_history_states",
    "ingest_history_summaries",
    "ingest_lazy_native_slots",
    "ingest_lazy_user_seals",
    "ingest_publication_attempts",
    "ingest_publication_frontiers",
    "ingest_publication_generations",
    "ingest_publication_heads",
    "ingest_record_revisions",
    "ingest_seed_captures",
    "ingest_seed_fence_baselines",
    "ingest_session_ownership",
    "ingest_stage_intents",
    "ingest_tenant_slots",
    "upload_consent_holds",
    "upload_consent_origins",
    "upload_consent_policies",
    "upload_consent_sessions",
    "upload_deletions",
    "upload_erasure_rearm",
    "upload_resets",
  ]
  validation {
    condition     = alltrue([for t in var.org_id_tables : can(regex("^(ingest|upload)_[a-z0-9_]+$", t))])
    error_message = "org_id_tables entries must be sessions ingest_* or upload_* table names."
  }
  validation {
    condition     = length(var.org_id_tables) > 0
    error_message = "org_id_tables must list at least one admission-gate table."
  }
  validation {
    condition     = length(setintersection(toset(var.org_id_tables), toset(["session_index", "ingest_buffer_admission", "ingest_seed_source_epochs"]))) == 0 && length(distinct(var.org_id_tables)) == length(var.org_id_tables)
    error_message = "org_id_tables must not repeat a table or name session_index, ingest_buffer_admission or ingest_seed_source_epochs (read separately)."
  }
}

variable "idle_in_transaction_timeout_ms" {
  description = "idle_in_transaction_session_timeout for the role: an idle open transaction would hold back xmin and block vacuum."
  type        = number
  default     = 60000
  validation {
    condition     = var.idle_in_transaction_timeout_ms >= 1000 && var.idle_in_transaction_timeout_ms <= 600000
    error_message = "idle_in_transaction_timeout_ms must be 1000 to 600000."
  }
}
