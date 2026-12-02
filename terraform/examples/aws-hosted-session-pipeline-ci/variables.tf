# Private values (account, names, ARNs) come from a tfvars file the administrator keeps out of the repository.

variable "account_id" {
  description = "The hosted sessions account."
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

variable "name" {
  description = "Prefix for the CI resources (roles, state bucket, key alias, parameter)."
  type        = string
  default     = "hosted-session-pipeline-ci"
}

variable "github_subject_repository" {
  description = "Owner and repository exactly as GitHub's OIDC subject carries them. A repository with immutable subjects uses owner@ownerID/repo@repoID: sub_claim_prefix from `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`, without repo:. The ids are public."
  type        = string
  default     = "AgentWorkforce@252050005/infra@1330523622"
  validation {
    condition     = can(regex("^[A-Za-z0-9-]+@[0-9]+/[A-Za-z0-9._-]+@[0-9]+$", var.github_subject_repository))
    error_message = "github_subject_repository must be owner@ownerID/repo@repoID, with no wildcard: the plain owner/repo form never matches this repository's tokens."
  }
}

variable "plan_environment" {
  description = "GitHub environment of the plan job (its OIDC subject)."
  type        = string
  default     = "hosted-session-pipeline-plan"
}

variable "apply_environment" {
  description = "GitHub environment of the apply job (protected: required reviewers, main only)."
  type        = string
  default     = "hosted-session-pipeline"
}

variable "bootstrap_environment" {
  description = "GitHub environment of the bootstrap-root workflow's apply job (hosted-session-pipeline-bootstrap.yml). Protected: required reviewer Khaliq, main only. Its role may edit only the plan and apply roles' inline policies."
  type        = string
  default     = "hosted-session-pipeline-bootstrap"
}

variable "bootstrap_plan_environment" {
  description = "GitHub environment of the bootstrap-root workflow's plan job (main only). Its role reads and plans; it never writes state or a policy."
  type        = string
  default     = "hosted-session-pipeline-bootstrap-plan"
}

variable "bootstrap_state_key" {
  description = "State key of this bootstrap root in the state bucket (migrated there after the one hand-run apply)."
  type        = string
  default     = "hosted/ci-bootstrap.tfstate"
}

variable "create_oidc_provider" {
  description = "Create the GitHub OIDC provider. false when the account already has one."
  type        = bool
  default     = true
}

variable "state_key" {
  description = "Object key of the hosted root's state."
  type        = string
  default     = "hosted/session-pipeline.tfstate"
}

variable "pipeline" {
  description = "What the hosted root manages, so both roles are scoped to it and nothing else."
  type = object({
    name_prefix     = string # 96bulls-<stage>
    function_name   = string
    role_name       = string
    bucket_name     = string
    kms_key_arn     = string
    secret_name     = string # 96bulls/<stage>/session-pipeline
    log_group_names = optional(list(string), [])
  })
}

variable "tags" {
  description = "Tags on the CI resources."
  type        = map(string)
  default     = {}
}

variable "apply_scope" {
  description = "Apply role scope. adoption (default) writes state only. indexer-mapping adds one exact event source mapping update. full allows later reviewed writes across the hosted root."
  type        = string
  default     = "adoption"
  validation {
    condition     = contains(["adoption", "indexer-mapping", "full"], var.apply_scope)
    error_message = "apply_scope must be adoption, indexer-mapping, or full."
  }
  validation {
    condition     = var.apply_scope != "indexer-mapping" || var.indexer_mapping_uuid != null
    error_message = "indexer-mapping requires the exact verified indexer_mapping_uuid."
  }
  validation {
    condition     = var.apply_scope == "indexer-mapping" || var.indexer_mapping_uuid == null
    error_message = "indexer_mapping_uuid may be set only with indexer-mapping scope."
  }
}

variable "indexer_mapping_uuid" {
  description = "Exact session-events event source mapping UUID. Supply from the reviewed private binding when using indexer-mapping scope."
  type        = string
  default     = null
  sensitive   = true

  validation {
    condition     = var.indexer_mapping_uuid == null || can(regex("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", var.indexer_mapping_uuid))
    error_message = "indexer_mapping_uuid must be one literal lowercase Lambda mapping UUID."
  }
}
