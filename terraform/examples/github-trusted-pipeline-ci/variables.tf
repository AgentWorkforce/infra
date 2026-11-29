variable "reviewer_id" {
  description = "Numeric GitHub user ID of the designated trusted-candidate reviewer."
  type        = number
  nullable    = false
  validation {
    condition     = var.reviewer_id > 0 && floor(var.reviewer_id) == var.reviewer_id
    error_message = "Supply a positive integer GitHub user ID."
  }
}

variable "bindings" {
  description = "Private sandbox workspace and sealed secrets. Omit for initial environment setup; supply after obtaining its public key."
  sensitive   = true
  type = object({
    workspace              = string
    key_id                 = string
    encrypted_github_token = string
    encrypted_bl_api_key   = string
  })
  default = null
  validation {
    condition = var.bindings == null ? true : alltrue([
      for v in values(var.bindings) : try(trimspace(v) != "", false)
    ])
    error_message = "Each binding field must be populated."
  }
}
