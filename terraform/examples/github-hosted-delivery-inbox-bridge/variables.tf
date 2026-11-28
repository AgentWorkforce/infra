variable "owner" {
  description = "GitHub organization that owns the repository."
  type        = string
  default     = "AgentWorkforce"
}

variable "repository" {
  description = "Repository whose deploy workflow reads the variable."
  type        = string
  default     = "relayhistory-cloud"
}

variable "environment" {
  description = "GitHub Actions environment that holds the variable. Only production may carry a bridge list (the deploy refuses other stages)."
  type        = string
  default     = "production"

  validation {
    condition     = var.environment == "production"
    error_message = "The deploy refuses a bridge list outside production."
  }
}

variable "mode" {
  description = "\"on\" bridges the listed orgs; \"off\" keeps the bridge deployed and bridges none. No default: the value comes from private tfvars only, so a missing input fails instead of turning the bridge off."
  type        = string

  validation {
    condition     = contains(["on", "off"], var.mode)
    error_message = "mode must be \"on\" or \"off\"."
  }
}

variable "orgs" {
  description = <<-EOT
    The bridged orgs, in list order (private tfvars only; org ids never go in this repo).
    basis records why each org is listed: "baseline" for an org already in the live list when this root
    adopted it, or "wave" for an org added later. A wave entry needs evidence: a private receipt reference
    (no customer names) for that org's sessions-pipeline decision 0005 checklist and its consent check.
  EOT
  type = list(object({
    id       = string
    basis    = string
    evidence = optional(string)
  }))
  default = []
  # Sensitive so no plan error, validation message or log ever prints an org id.
  sensitive = true

  validation {
    condition     = alltrue([for o in var.orgs : can(regex("^[A-Za-z0-9_-][A-Za-z0-9._-]{0,127}$", o.id))])
    error_message = "Each org id must be one key segment: 1-128 of [A-Za-z0-9._-], not starting with a dot (the runtime parser's SEGMENT)."
  }

  validation {
    condition     = length(distinct([for o in var.orgs : o.id])) == length(var.orgs)
    error_message = "An org is listed twice."
  }

  validation {
    condition     = alltrue([for o in var.orgs : contains(["baseline", "wave"], o.basis)])
    error_message = "basis must be \"baseline\" or \"wave\"."
  }

  validation {
    condition     = alltrue([for o in var.orgs : o.basis != "wave" || trimspace(o.evidence == null ? "" : o.evidence) != ""])
    error_message = "A wave org needs evidence: a private receipt reference for its 0005 checklist and consent check."
  }
}

variable "witness_ttl_seconds" {
  description = "Optional witnessTtlSeconds, 14 to 30 days. Null omits the key and the Worker uses its 14-day default."
  type        = number
  default     = null

  validation {
    condition     = var.witness_ttl_seconds == null ? true : (floor(var.witness_ttl_seconds) == var.witness_ttl_seconds && var.witness_ttl_seconds >= 1209600 && var.witness_ttl_seconds <= 2592000)
    error_message = "witness_ttl_seconds must be a whole number from 1209600 (14 days) to 2592000 (30 days)."
  }
}

variable "approved_removals" {
  description = "Orgs to drop from the live list (private tfvars only). Each needs evidence: a private receipt reference for the approved removal. Any live org missing from orgs and not listed here refuses the plan."
  type = list(object({
    id       = string
    evidence = string
  }))
  default   = []
  sensitive = true

  validation {
    condition     = alltrue([for r in var.approved_removals : trimspace(r.evidence) != ""])
    error_message = "Each approved removal needs evidence."
  }
}

variable "live_baseline_value" {
  description = <<-EOT
    The live DELIVERY_INBOX_BRIDGE value: the authoritative baseline that membership changes are checked against.
    Set only by this root's protected CI plan job, which fetches exactly this one variable through GitHub's
    single-variable REST endpoint and records its sha256 in the write-once plan manifest; the apply re-fetches it and
    refuses on a digest mismatch (README, "CI contract"). No default: a missing baseline fails the plan.
  EOT
  type        = string
  sensitive   = true

  validation {
    condition     = var.live_baseline_value != null && trimspace(coalesce(var.live_baseline_value, " ")) != ""
    error_message = "live_baseline_value is required: the live variable must exist and be non-empty."
  }
}

variable "import_existing" {
  description = "Adopt the existing variable into state on the first apply instead of creating it."
  type        = bool
  default     = true
}
