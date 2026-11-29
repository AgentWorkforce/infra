variable "broker_profile" {
  description = "Provisioning-only CLI profile for broker account 500268966557; never used for vended sessions."
  type        = string
  default     = "sessions-dev"
}

variable "tooling_profile" {
  description = "Provisioning-only CLI profile for tooling account 537987988201."
  type        = string
  default     = "pippen-tooling"
}

variable "management_profile" {
  description = "Provisioning-only CLI profile for management account 904260146565."
  type        = string
  default     = "pippen-mgmt"
}

variable "automation_profile" {
  description = "Provisioning-only CLI profile for automation sandbox account 380254366376."
  type        = string
  default     = "aa-sbx"
}
