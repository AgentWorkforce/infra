variable "profile_inventory_path" {
  description = "Operator-private JSON file mapping provisioning profile aliases to exact account ids. No live inventory is packaged in this repository."
  type        = string
  validation {
    condition     = try(length(keys(jsondecode(file(var.profile_inventory_path)))) > 0 && alltrue([for account in values(jsondecode(file(var.profile_inventory_path))) : can(regex("^\\d{12}$", account))]), false)
    error_message = "profile_inventory_path must identify a JSON object mapping profile aliases to 12-digit account ids."
  }
}

variable "allowlist_path" {
  description = "Operator-private runtime broker policy JSON, including the approved additional account entries. The legacy committed baseline is not modified by this root."
  type        = string
  validation {
    condition     = try(length(keys(jsondecode(file(var.allowlist_path)).accounts)) > 0, false)
    error_message = "allowlist_path must identify a broker policy JSON file with an accounts object."
  }
}

variable "broker_profile" {
  description = "Provisioning-only AWS CLI profile and private inventory key for the source broker account."
  type        = string
}

variable "tooling_profile" {
  description = "Provisioning-only AWS CLI profile and private inventory key for the tooling read target."
  type        = string
}

variable "management_profile" {
  description = "Provisioning-only AWS CLI profile and private inventory key for the management read target."
  type        = string
}

variable "sessions_profile" {
  description = "Private inventory key for the existing jobs/session read target; this root only adds source access to its exact approved role."
  type        = string
}
