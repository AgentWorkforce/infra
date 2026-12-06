mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-1:111111111111:key/00000000-0000-0000-0000-000000000000" }
  }
}

variables {
  account_id = "111111111111"
  region     = "us-east-1"
  pipeline = {
    name_prefix   = "96bulls-test"
    function_name = "96bulls-test-session-pipeline"
    role_name     = "96bulls-test-session-pipeline-role"
    bucket_name   = "test-transcripts"
    kms_key_arn   = "arn:aws:kms:us-east-1:111111111111:key/11111111-1111-1111-1111-111111111111"
    secret_name   = "96bulls/test/session-pipeline"
  }
}

run "roles_are_scoped" {
  command = apply

  assert {
    condition     = toset(keys(aws_iam_role.ci)) == toset(["plan", "apply"])
    error_message = "Two roles: plan and apply."
  }
  assert {
    condition     = contains([for s in jsondecode(aws_iam_role_policy.ci["plan"].policy).Statement : s.Sid], "NeverWriteState") && !contains([for s in jsondecode(aws_iam_role_policy.ci["plan"].policy).Statement : s.Sid], "WriteState")
    error_message = "The plan role never writes state and gets no write grants."
  }
  assert {
    condition     = alltrue([for k in ["plan", "apply"] : contains([for s in jsondecode(aws_iam_role_policy.ci[k].policy).Statement : s.Sid if s.Effect == "Deny"], "NoSecretValues")])
    error_message = "Neither role can read a secret value."
  }
  assert {
    condition     = contains([for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : s.Sid if s.Effect == "Deny"], "NoDeletes")
    error_message = "The apply role cannot delete what the root owns."
  }
  assert {
    condition     = alltrue([for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : s.Effect == "Deny" || s.Resource != "*" if s.Sid != "Identity" && s.Sid != "ReadMappings" && s.Sid != "ReadAlarms" && s.Sid != "ReadLogs"])
    error_message = "Every allow except the list-style reads is resource-scoped."
  }
  assert {
    condition     = aws_s3_bucket.state.bucket == "hosted-session-pipeline-ci-111111111111-us-east-1" && aws_ssm_parameter.tfvars.type == "SecureString"
    error_message = "State bucket and SecureString parameter."
  }
}

run "adoption_scope_is_minimal" {
  command = apply
  assert {
    condition     = toset([for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : s.Sid if s.Effect == "Allow" && !contains([for c in jsondecode(aws_iam_role_policy.ci["plan"].policy).Statement : c.Sid], s.Sid)]) == toset(["WriteState"])
    error_message = "Adoption scope: the apply role adds only state writes to the plan role's reads (import-only)."
  }
}

run "indexer_mapping_scope" {
  command = plan

  variables {
    apply_scope          = "indexer-mapping"
    indexer_mapping_uuid = "00000000-0000-0000-0000-000000000024"
  }

  assert {
    condition     = !issensitive(aws_iam_role_policy.ci["plan"].policy) && issensitive(aws_iam_role_policy.ci["apply"].policy)
    error_message = "The private mapping pin must not mark the unchanged plan policy sensitive and create an extra plan action."
  }

  assert {
    condition = toset([
      for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : s.Sid
      if s.Effect == "Allow" && !contains([for c in jsondecode(aws_iam_role_policy.ci["plan"].policy).Statement : c.Sid], s.Sid)
    ]) == toset(["WriteState", "UpdateIndexerMapping"])
    error_message = "The exact indexer scope adds only state and mapping updates."
  }

  assert {
    condition = one([
      for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : s
      if s.Sid == "UpdateIndexerMapping"
      ]) == {
      Sid       = "UpdateIndexerMapping"
      Effect    = "Allow"
      Action    = "lambda:UpdateEventSourceMapping"
      Resource  = "arn:aws:lambda:us-east-1:111111111111:event-source-mapping:00000000-0000-0000-0000-000000000024"
      Condition = { ArnEqualsIfExists = { "lambda:FunctionArn" = "arn:aws:lambda:us-east-1:111111111111:function:96bulls-test-session-pipeline" } }
    }
    error_message = "Only UpdateEventSourceMapping on one exact indexer mapping, without tag or other writes."
  }
}

run "indexer_mapping_scope_requires_a_pin" {
  command = plan
  variables { apply_scope = "indexer-mapping" }
  expect_failures = [var.apply_scope]
}

run "indexer_mapping_scope_rejects_a_wildcard_pin" {
  command = plan
  variables {
    apply_scope          = "indexer-mapping"
    indexer_mapping_uuid = "*"
  }
  expect_failures = [var.indexer_mapping_uuid]
}

run "adoption_scope_rejects_an_indexer_mapping_pin" {
  command = plan

  variables { indexer_mapping_uuid = "00000000-0000-0000-0000-000000000024" }
  expect_failures = [var.apply_scope]
}

run "full_scope" {
  command = apply
  variables { apply_scope = "full" }
  assert {
    condition     = contains([for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : s.Sid], "WriteTranscriptsKey")
    error_message = "Full scope grants the writes later reviewed changes need."
  }
}

run "bootstrap_role_edits_only_ci_role_policies" {
  command = apply
  assert {
    condition     = toset([for s in jsondecode(aws_iam_role_policy.bootstrap["bootstrap"].policy).Statement : s.Sid if s.Effect == "Allow" && can(regex("^iam:(Put|Create|Delete|Attach|Detach|Update|Tag|Untag|PassRole)", join(",", flatten([s.Action]))))]) == toset(["WriteCiRolePolicies"])
    error_message = "The only IAM write the bootstrap role is allowed is WriteCiRolePolicies."
  }
  assert {
    condition     = one([for s in jsondecode(aws_iam_role_policy.bootstrap["bootstrap"].policy).Statement : s if s.Sid == "WriteCiRolePolicies"]).Action == "iam:PutRolePolicy" && toset(one([for s in jsondecode(aws_iam_role_policy.bootstrap["bootstrap"].policy).Statement : s if s.Sid == "WriteCiRolePolicies"]).Resource) == toset(["arn:aws:iam::111111111111:role/hosted-session-pipeline-ci-plan", "arn:aws:iam::111111111111:role/hosted-session-pipeline-ci-apply"])
    error_message = "PutRolePolicy on the plan and apply roles only."
  }
  assert {
    condition     = toset(one([for s in jsondecode(aws_iam_role_policy.bootstrap["bootstrap"].policy).Statement : s if s.Sid == "NeverChangeBootstrapRoles"]).Resource) == toset(["arn:aws:iam::111111111111:role/hosted-session-pipeline-ci-bootstrap", "arn:aws:iam::111111111111:role/hosted-session-pipeline-ci-bootstrap-plan"]) && one([for s in jsondecode(aws_iam_role_policy.bootstrap["bootstrap"].policy).Statement : s if s.Sid == "NeverChangeBootstrapRoles"]).Effect == "Deny"
    error_message = "Both bootstrap roles are explicitly denied every change to themselves."
  }
  assert {
    condition     = aws_iam_role.bootstrap["bootstrap"].name == "hosted-session-pipeline-ci-bootstrap" && aws_iam_role.bootstrap["bootstrap-plan"].name == "hosted-session-pipeline-ci-bootstrap-plan" && aws_ssm_parameter.bootstrap_tfvars.name == "/hosted-session-pipeline-ci/bootstrap-tfvars"
    error_message = "Role and its tfvars parameter."
  }
  assert {
    condition     = !contains(flatten([for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : flatten([s.Action]) if s.Effect == "Allow"]), "iam:PutRolePolicy")
    error_message = "The hosted apply role never gets an IAM policy write (no self-widening)."
  }
  assert {
    condition     = length([for s in jsondecode(aws_iam_role_policy.bootstrap["bootstrap-plan"].policy).Statement : s if s.Effect == "Allow" && (contains(flatten([s.Action]), "iam:PutRolePolicy") || (contains(flatten([s.Action]), "s3:PutObject") && contains(flatten([s.Resource]), "arn:aws:s3:::hosted-session-pipeline-ci-111111111111-us-east-1/hosted/ci-bootstrap.tfstate")))]) == 0 && contains([for s in jsondecode(aws_iam_role_policy.bootstrap["bootstrap-plan"].policy).Statement : s.Sid], "NeverWritePolicies") && contains([for s in jsondecode(aws_iam_role_policy.bootstrap["bootstrap-plan"].policy).Statement : s.Sid], "NeverWriteState")
    error_message = "The bootstrap plan role can write neither a policy nor state, and denies both explicitly."
  }
}

run "tfvars_value_is_write_only" {
  command = apply
  assert {
    condition     = aws_ssm_parameter.tfvars.value_wo_version == 1 && aws_ssm_parameter.tfvars.type == "SecureString" && aws_ssm_parameter.bootstrap_tfvars.value_wo_version == 1 && aws_ssm_parameter.bootstrap_tfvars.type == "SecureString"
    error_message = "Both tfvars SecureStrings are created with a write-only placeholder, so no refresh stores their values in state."
  }
}

run "full_scope_writes_function_environment_but_never_code" {
  command = apply
  variables { apply_scope = "full" }
  assert {
    condition     = one([for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : s if s.Sid == "WriteFunctionEnvironment"]).Action == "lambda:UpdateFunctionConfiguration" && contains([for s in jsondecode(aws_iam_role_policy.ci["apply"].policy).Statement : s.Sid if s.Effect == "Deny"], "NeverDeployFunctionCode")
    error_message = "Full scope may update the function configuration (environment) but is denied code updates and publishing."
  }
  assert {
    condition     = !contains([for s in jsondecode(aws_iam_role_policy.ci["plan"].policy).Statement : s.Sid], "WriteFunctionEnvironment")
    error_message = "The plan role never gets the configuration write."
  }
}

run "trust_uses_the_immutable_subject" {
  command = plan
  assert {
    condition = alltrue([for k, env in {
      plan = "hosted-session-pipeline-plan", apply = "hosted-session-pipeline", bootstrap = "hosted-session-pipeline-bootstrap", bootstrap-plan = "hosted-session-pipeline-bootstrap-plan"
      } : [for c in data.aws_iam_policy_document.trust[k].statement[0].condition : one(c.values) if endswith(c.variable, ":sub")] == ["repo:AgentWorkforce@252050005/infra@1330523622:environment:${env}"]
      && alltrue([for c in data.aws_iam_policy_document.trust[k].statement[0].condition : c.test == "StringEquals"])
    ])
    error_message = "Each role trusts exactly its own environment, with GitHub's immutable owner and repository ids."
  }
}

run "plain_or_wildcard_subject_refused" {
  command = plan
  variables {
    github_subject_repository = "AgentWorkforce/infra"
  }
  expect_failures = [var.github_subject_repository]
}
