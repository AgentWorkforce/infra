variable "database" {
  description = "Name of the hosted sessions database (the one the pipeline's runtime roles connect to). Private tfvars."
  type        = string
}

variable "role_name" {
  description = "Login role created for read-only operational checks (migration ledger, admission and cohort aggregates, lock and activity views)."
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
  description = "sessions.* tables the admission gate scans (ingest_*, upload_*), on which the role may read only org_id (existence checks). Names only, from the pipeline's schema. The pattern admits any ingest_*/upload_* name, so the reviewed tfvars list is the actual scope."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for t in var.org_id_tables : can(regex("^(ingest|upload)_[a-z0-9_]+$", t))])
    error_message = "org_id_tables entries must be sessions ingest_* or upload_* table names."
  }
  validation {
    condition     = length(setintersection(toset(var.org_id_tables), toset(["__96bulls_migrations", "session_index", "ingest_buffer_admission", "ingest_seed_source_epochs"]))) == 0 && length(distinct(var.org_id_tables)) == length(var.org_id_tables)
    error_message = "org_id_tables must not repeat a table or name one with fixed grants (ingest_buffer_admission, ingest_seed_source_epochs, ...)."
  }
}
