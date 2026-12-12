# Plans the whole example with every add-on on, so module wiring (including
# search <-> functions, which reference each other's outputs) stays acyclic.
mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111111111111" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-west-2" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }
  # Realistic values: OpenTofu fills computed attributes at plan time, and
  # the provider validates ARNs.
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111111111111:role/mock" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:us-west-2:111111111111:log-group:mock" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::relay-sessions", region = "us-west-2" }
  }
  mock_resource "aws_sqs_queue" {
    defaults = { arn = "arn:aws:sqs:us-west-2:111111111111:mock", url = "https://sqs.us-west-2.amazonaws.com/111111111111/mock" }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-west-2:111111111111:secret:mock" }
  }
  mock_resource "aws_lambda_function" {
    defaults = { arn = "arn:aws:lambda:us-west-2:111111111111:function:mock" }
  }
  mock_resource "aws_cloudwatch_event_rule" {
    defaults = { arn = "arn:aws:events:us-west-2:111111111111:rule/mock" }
  }
  mock_resource "aws_opensearch_domain" {
    defaults = { arn = "arn:aws:es:us-west-2:111111111111:domain/mock", endpoint = "vpc-mock.us-west-2.es.amazonaws.com" }
  }
  mock_resource "aws_db_instance" {
    defaults = {
      address            = "mock.abc.us-west-2.rds.amazonaws.com"
      arn                = "arn:aws:rds:us-west-2:111111111111:db:mock"
      master_user_secret = [{ secret_arn = "arn:aws:secretsmanager:us-west-2:111111111111:secret:rds", kms_key_id = "", secret_status = "active" }]
    }
  }
}

mock_provider "random" {}

variables {
  region                      = "us-west-2"
  eks_cluster_name            = "relay"
  private_subnet_ids          = ["subnet-a", "subnet-b"]
  database_security_group_ids = ["sg-db"]
  sessions_bucket_name        = "relay-sessions"
  enable_search               = true
  search_subnet_ids           = ["subnet-a", "subnet-b", "subnet-c"]
  search_security_group_ids   = ["sg-search"]
  search_master_user_arn      = "arn:aws:iam::111111111111:role/search-admin"
  indexer_service_account     = "agent-relay-search-indexer"
  reader_service_account      = "agent-relay-session-read"
  enable_functions            = true
  function_security_group_ids = ["sg-fn"]
  pipeline_package            = { s3_bucket = "artifacts", s3_key = "session-pipeline.zip" }
}

run "search_service_accounts_must_be_distinct" {
  command = plan

  variables {
    indexer_service_account = "agent-relay-worker"
  }

  expect_failures = [terraform_data.service_account_checks]
}

run "all_add_ons_plan" {
  command = plan

  assert {
    condition     = !module.functions[0].activation_enabled
    error_message = "Preparing per-service database infrastructure must not activate unqualified application processing."
  }

  assert {
    condition = toset(keys(module.search[0].pod_identity_association_ids)) == toset([
      "indexer/relay/agent-relay/agent-relay-search-indexer",
      "reader/relay/agent-relay/agent-relay-session-read",
    ])
    error_message = "The indexer and reader ServiceAccounts each get their own role's Pod Identity association."
  }
}

run "separate_service_database_layout" {
  command = apply
  assert {
    condition     = output.postgres_service_bindings.control.database == "relaycontrol" && output.postgres_service_bindings.hoopdb.database == "hoopdb" && output.postgres_service_bindings.relaycast.database == "relaycast"
    error_message = "The thin AWS composition must use one instance with separate service databases."
  }
  assert {
    condition     = output.postgres_service_bindings.control.schema != output.postgres_service_bindings.hoopdb.schema && !output.postgres_topology.application_sql_ready
    error_message = "Distinct schema bindings are required, with no unsupported SQL-ready claim."
  }
}

run "rds_internal_database_refused" {
  command = plan
  variables { application_database_name = "rdsadmin" }
  expect_failures = [var.application_database_name]
}

run "existing_service_database_names_preserved" {
  command = apply
  variables {
    service_database_names = { hoopdb = "existing_pipeline", relaycast = "existing_cast", relayfile = "existing_files" }
  }
  assert {
    condition     = output.postgres_service_bindings.control.database == "relaycontrol" && output.postgres_service_bindings.hoopdb.database == "existing_pipeline" && output.postgres_service_bindings.relaycast.database == "existing_cast" && output.postgres_service_bindings.relayfile.database == "existing_files"
    error_message = "Database binding overrides must preserve existing service names without changing Control's initial database."
  }
}

run "service_database_collides_with_control_refused" {
  command = plan
  variables { service_database_names = { hoopdb = "relaycontrol", relaycast = "relaycast", relayfile = "relayfile" } }
  expect_failures = [var.service_database_names]
}

run "search_sessions_bucket_read_is_on_by_default" {
  assert {
    condition = toset(flatten([for s in jsondecode(module.search[0].sessions_read_policy_json).Statement : s.Resource])) == toset([
      "arn:aws:s3:::relay-sessions",
      "arn:aws:s3:::relay-sessions/*",
    ])
    error_message = "By default the search roles read only the sessions bucket; the AWS-managed key needs no key grant."
  }
  assert {
    condition     = toset(flatten([for s in jsondecode(module.search[0].sessions_read_policy_json).Statement : s.Action])) == toset(["s3:ListBucket", "s3:GetObject"])
    error_message = "The default grant must be read-only and include no kms:Decrypt for the AWS-managed key."
  }
}

run "search_sessions_bucket_read_uses_the_bucket_key" {
  variables {
    kms_key_arn = "arn:aws:kms:us-west-2:111111111111:key/11111111-2222-3333-4444-555555555555"
  }
  assert {
    condition = toset(flatten([for s in jsondecode(module.search[0].sessions_read_policy_json).Statement : s.Resource])) == toset([
      "arn:aws:s3:::relay-sessions",
      "arn:aws:s3:::relay-sessions/*",
      "arn:aws:kms:us-west-2:111111111111:key/11111111-2222-3333-4444-555555555555",
    ])
    error_message = "The default grant must decrypt only with the bucket's customer-managed key."
  }
}

run "search_sessions_bucket_read_opt_out_adds_nothing" {
  command = plan
  variables {
    search_sessions_bucket_read_enabled = false
  }
  assert {
    condition     = module.search[0].sessions_read_policy_json == null
    error_message = "Opting out must add no sessions read policy."
  }
}

# Operator session erase (08-session-erase.sh) needs a versioned sessions bucket
# with no lifecycle rule expiring objects, noncurrent versions or delete markers.
run "sessions_bucket_meets_session_erase" {
  command = plan
  assert {
    condition     = module.sessions_bucket.versioning_status == "Enabled"
    error_message = "The sessions bucket must be versioned (session erase supports versioned buckets only)."
  }
  assert {
    condition     = length(module.sessions_bucket.expiring_lifecycle_rule_ids) == 0
    error_message = "The sessions bucket must have no lifecycle rule that expires objects or noncurrent versions by default."
  }
}

run "sessions_bucket_noncurrent_expiry_is_opt_in" {
  command = plan
  variables {
    sessions_bucket_noncurrent_version_expiration_days = 30
  }
  assert {
    condition     = toset(module.sessions_bucket.expiring_lifecycle_rule_ids) == toset(["expire-noncurrent-versions"])
    error_message = "A positive sessions_bucket_noncurrent_version_expiration_days adds the noncurrent expiry rule."
  }
}

# infra#730 Option A: SSE-KMS stays the default (no change for an existing
# state); AES256 is the opt-in a new fence-aware session-erase install sets.
run "sessions_bucket_keeps_sse_kms_by_default" {
  command = plan
  assert {
    condition     = module.sessions_bucket.sse_algorithm == "aws:kms"
    error_message = "Without sessions_bucket_encryption the sessions bucket stays SSE-KMS."
  }
}

run "sessions_bucket_sse_s3_for_fence_aware_erase" {
  command = plan
  variables {
    sessions_bucket_encryption = "AES256"
  }
  assert {
    condition     = module.sessions_bucket.sse_algorithm == "AES256"
    error_message = "sessions_bucket_encryption = AES256 gives the sessions bucket SSE-S3, which the fence-aware erase accepts."
  }
}

run "sessions_bucket_encryption_is_validated" {
  command = plan
  variables {
    sessions_bucket_encryption = "aws:kms:dsse"
  }
  expect_failures = [var.sessions_bucket_encryption]
}
