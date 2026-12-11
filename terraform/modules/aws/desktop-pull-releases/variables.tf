variable "bucket_name" {
  description = "The private pull-releases bucket. One bucket serves every pull profile, one prefix each (pull/<profile>/)."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name must be a valid S3 bucket name."
  }
}

variable "readers" {
  description = <<-EOT
    The AWS accounts that may read each profile's prefix: profile id => account ids. Each account's root is
    granted s3:GetObject on pull/<profile>/* and s3:ListBucket limited to that prefix, so the customer decides
    which of its own principals may read (their IAM policy must also allow it). Keep real values in private
    tfvars.
  EOT
  type        = map(list(string))
  default     = {}

  validation {
    condition = alltrue([
      for profile, accounts in var.readers :
      can(regex("^[a-z0-9]+(-[a-z0-9]+)*$", profile)) && length(profile) <= 40 &&
      length(accounts) > 0 && alltrue([for a in accounts : can(regex("^[0-9]{12}$", a))])
    ])
    error_message = "readers maps a profile id (lowercase letters and digits, single hyphens, at most 40) to one or more 12-digit account ids."
  }
}

variable "publisher" {
  description = <<-EOT
    The role relay-app's Desktop Promote assumes through GitHub OIDC to upload bundles (its
    PULL_RELEASES_AWS_ROLE_ARN). create = false makes no IAM. environments are the relay-app GitHub
    environments (desktop-<profile>) whose OIDC subject may assume it. The account has at most one GitHub
    OIDC provider: set create_oidc_provider only where none exists, else pass its ARN.
  EOT
  type = object({
    create                   = optional(bool, true)
    role_name                = optional(string, "desktop-pull-releases-publisher")
    role_path                = optional(string, "/")
    permissions_boundary     = optional(string)
    repository               = optional(string, "AgentWorkforce/relay-app")
    environments             = optional(list(string), [])
    create_oidc_provider     = optional(bool, false)
    github_oidc_provider_arn = optional(string)
  })
  default = {}

  validation {
    condition     = !var.publisher.create || (length(var.publisher.environments) > 0 && alltrue([for e in var.publisher.environments : can(regex("^desktop-[a-z0-9]+(-[a-z0-9]+)*$", e))]))
    error_message = "publisher.environments must list the desktop-<profile> environments that may publish."
  }

  validation {
    condition     = !var.publisher.create || var.publisher.create_oidc_provider || var.publisher.github_oidc_provider_arn != null
    error_message = "Pass publisher.github_oidc_provider_arn, or set publisher.create_oidc_provider where the account has none."
  }
}

variable "noncurrent_version_days" {
  description = "Days a replaced or deleted object version is kept."
  type        = number
  default     = 90
}

variable "tags" {
  description = "Tags for every resource."
  type        = map(string)
  default     = {}
}
