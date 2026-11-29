# The session-pipeline function's ENVIRONMENT, owned here (#owner-decisions 252490231752855552), so flags such as
# SEARCH_INDEX_SKIP_CURRENT_ENABLED ship through CI. Off by default: manage_function_environment = false leaves the
# function exactly as the pipeline deploy owns it today.
#
# Ownership split, once enabled:
# - Terraform owns the function's environment variables and nothing else. Every other attribute (code, runtime,
#   handler, memory, timeout, role, layers, VPC, logging, tags, ...) is in ignore_changes, so this root never
#   deploys code or changes configuration beyond the environment.
# - The pipeline deploy ships code only (update-function-code of a pinned artifact, as the 12:10 PM PT 2026-11-28
#   exception did) and must no longer apply the function through Alchemy, which would re-render the environment.
#   That code deploy changes the function's code hash, size, version and last_modified outside Terraform; the gate
#   treats drift limited to those fields as expected (zero_diff_gate.py CODE_DEPLOY_FIELDS) and refuses any other.
#   Until relayhistory-pipeline makes that switch, keep manage_function_environment = false: a plan would otherwise
#   show every Alchemy-side environment change as drift, and the gate refuses it (the lockstep guard).
# - The environment is imported as-is first (an import with no change: IMPORT_ONLY keeps working). Changing a
#   variable later, such as turning skipCurrent on, is a separate, separately approved plan with its own GATE_ALLOW.

# The merge lives in a provider-free module so its rendering is tested directly (tests in function_environment/).
module "function_environment" {
  source               = "./function_environment"
  variables            = var.function_environment
  skip_current_enabled = var.search_index_skip_current_enabled
}

locals {
  function_environment = module.function_environment.variables
}

resource "aws_lambda_function" "pipeline" {
  count         = var.manage_function_environment ? 1 : 0
  function_name = var.function_name
  role          = local.role_arn
  # Required by the provider schema; ignored below and never used: code ships through the pipeline deploy.
  s3_bucket = "code-is-not-managed-by-this-root"
  s3_key    = "code-is-not-managed-by-this-root"

  environment {
    variables = local.function_environment
  }

  lifecycle {
    # Adopted, never created or destroyed here; only the environment is managed.
    prevent_destroy = true
    ignore_changes = [
      architectures, code_signing_config_arn, description, filename, handler, image_uri, kms_key_arn, layers,
      memory_size, package_type, publish, replace_security_groups_on_destroy, replacement_security_group_ids,
      reserved_concurrent_executions, role, runtime, s3_bucket, s3_key, s3_object_version, skip_destroy,
      source_code_hash, tags, timeout, dead_letter_config, ephemeral_storage, file_system_config, image_config,
      logging_config, snap_start, tracing_config, vpc_config,
    ]
    precondition {
      condition     = var.import_existing
      error_message = "The function is only ever adopted by import; this root must not create it."
    }
  }
}

import {
  for_each = var.manage_function_environment && var.import_existing ? toset(["function"]) : toset([])
  to       = aws_lambda_function.pipeline[0]
  id       = var.function_name
}
