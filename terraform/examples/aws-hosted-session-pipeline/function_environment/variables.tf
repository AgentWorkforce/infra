variable "variables" {
  description = "The function's environment variables, as supplied (private). Must not carry the skipCurrent key; skip_current_enabled sets it."
  type        = map(string)
  sensitive   = true
  default     = {}
}

variable "skip_current_enabled" {
  description = "Add SEARCH_INDEX_SKIP_CURRENT_ENABLED = \"true\" to the environment."
  type        = bool
  default     = false
}
