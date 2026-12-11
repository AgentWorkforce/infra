variable "bucket_name" {
  description = "The private pull-releases bucket. One bucket serves every pull profile, one prefix each (`pull/<profile>/`)."
  type        = string

  validation {
    condition = (can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.bucket_name)) && !strcontains(var.bucket_name, "..") &&
    !can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$", var.bucket_name)))
    error_message = "bucket_name must be a valid S3 bucket name (no adjacent periods, not an IP address)."
  }
}

variable "readers" {
  description = <<-EOT
    The AWS accounts that may read each profile's prefix: profile id => account ids. Each account's root is
    granted s3:GetObject on `pull/<profile>/*` and s3:ListBucket limited to that prefix, so the customer decides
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
    One upload role per readers profile, for relay-app's Desktop Promote (that profile's
    PULL_RELEASES_AWS_ROLE_ARN). Each role trusts only GitHub OIDC tokens for
    `repo:<publisher_repository>:environment:desktop-<profile>` and may write only `pull/<profile>/`, so one profile's
    environment can never overwrite another's bundles. create = false (the default) makes no IAM. The
    account has at most one GitHub OIDC provider: pass exactly one of github_oidc_provider_arn (an existing
    provider) or create_oidc_provider = true.
  EOT
  type = object({
    create                   = optional(bool, false)
    role_name_prefix         = optional(string, "desktop-pull-publisher")
    role_path                = optional(string, "/")
    permissions_boundary     = optional(string)
    create_oidc_provider     = optional(bool, false)
    github_oidc_provider_arn = optional(string)
  })
  default = {}

  validation {
    condition     = !var.publisher.create || (var.publisher.create_oidc_provider != (try(length(var.publisher.github_oidc_provider_arn), 0) > 0))
    error_message = "With publisher.create, set exactly one of publisher.github_oidc_provider_arn (non-empty) or publisher.create_oidc_provider = true."
  }

  # A role is named <role_name_prefix>-<profile>; profiles are at most 40
  # characters and IAM role names at most 64.
  validation {
    condition     = can(regex("^[A-Za-z0-9+=,.@_-]{1,23}$", var.publisher.role_name_prefix))
    error_message = "publisher.role_name_prefix must be 1-23 IAM role-name characters, so <prefix>-<profile> fits IAM's 64."
  }
}

variable "publisher_repository" {
  description = "The GitHub repository whose `desktop-<profile>` environments may assume the publisher roles (owner/name)."
  type        = string
  default     = "AgentWorkforce/relay-app"

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.publisher_repository))
    error_message = "publisher_repository must be owner/name."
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
