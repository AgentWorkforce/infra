# Plans the pull-releases bucket and publisher role against a mock provider; no
# cloud credentials are needed.
mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "111111111111" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { id = "example-desktop-pull", arn = "arn:aws:s3:::example-desktop-pull", region = "us-west-2" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111111111111:role/desktop-pull-publisher", id = "desktop-pull-publisher" }
  }
  mock_resource "aws_iam_openid_connect_provider" {
    defaults = { arn = "arn:aws:iam::111111111111:oidc-provider/token.actions.githubusercontent.com" }
  }
}

variables {
  bucket_name = "example-desktop-pull"
  readers = {
    p1      = ["222222222222"]
    "p2-x9" = ["333333333333", "333333333333", "222222222222"]
  }
  publisher = {
    create                   = true
    github_oidc_provider_arn = "arn:aws:iam::111111111111:oidc-provider/token.actions.githubusercontent.com"
  }
}

run "private_versioned_encrypted" {
  command = apply
  assert {
    condition = alltrue([
      aws_s3_bucket_public_access_block.releases.block_public_acls,
      aws_s3_bucket_public_access_block.releases.block_public_policy,
      aws_s3_bucket_public_access_block.releases.ignore_public_acls,
      aws_s3_bucket_public_access_block.releases.restrict_public_buckets,
    ])
    error_message = "The bucket is never public."
  }
  assert {
    condition     = one(aws_s3_bucket_versioning.releases.versioning_configuration).status == "Enabled"
    error_message = "Versioning is on."
  }
  assert {
    condition     = one(one(aws_s3_bucket_server_side_encryption_configuration.releases.rule).apply_server_side_encryption_by_default).sse_algorithm == "AES256"
    error_message = "SSE-S3, so no KMS key policy has to name reader accounts."
  }
  assert {
    condition     = one(aws_s3_bucket_ownership_controls.releases.rule).object_ownership == "BucketOwnerEnforced"
    error_message = "ACLs are off."
  }
}

run "each_reader_reads_only_its_prefix" {
  command = apply
  assert {
    condition     = jsondecode(aws_s3_bucket_policy.releases.policy).Statement[0].Effect == "Deny" && jsondecode(aws_s3_bucket_policy.releases.policy).Statement[0].Condition.Bool["aws:SecureTransport"] == "false"
    error_message = "Requests without TLS are denied."
  }
  assert {
    condition     = length(jsondecode(aws_s3_bucket_policy.releases.policy).Statement) == 5
    error_message = "TLS deny plus a read and a list statement per profile."
  }
  assert {
    condition = alltrue([for st in slice(jsondecode(aws_s3_bucket_policy.releases.policy).Statement, 1, 5) : (
      st.Action == "s3:GetObject" ? contains(["arn:aws:s3:::example-desktop-pull/pull/p1/*", "arn:aws:s3:::example-desktop-pull/pull/p2-x9/*"], st.Resource) :
      st.Action == "s3:ListBucket" && st.Resource == "arn:aws:s3:::example-desktop-pull" && length(try(st.Condition.StringLike["s3:prefix"], [])) == 1
    )])
    error_message = "Readers get only GetObject on their prefix and a prefix-limited ListBucket."
  }
  assert {
    condition     = jsondecode(aws_s3_bucket_policy.releases.policy).Statement[3].Principal.AWS == ["arn:aws:iam::222222222222:root", "arn:aws:iam::333333333333:root"]
    error_message = "Each profile's accounts, by root, sorted and without duplicates."
  }
  assert {
    condition     = jsondecode(aws_s3_bucket_policy.releases.policy).Statement[4].Condition.StringLike["s3:prefix"] == ["pull/p2-x9/*"]
    error_message = "Listing is limited to the profile's own prefix."
  }
  assert {
    condition     = length(distinct([for st in jsondecode(aws_s3_bucket_policy.releases.policy).Statement : try(st.Sid, "")])) == 5
    error_message = "Every statement Sid is distinct."
  }
  assert {
    condition     = output.pull_s3_uris["p1"] == "s3://example-desktop-pull/pull/p1/"
    error_message = "The URI relay-app's PULL_RELEASES_S3_URI takes."
  }
}

run "one_publisher_per_profile_trusts_only_its_environment" {
  command = plan
  assert {
    condition     = toset(keys(aws_iam_role.publisher)) == toset(["p1", "p2-x9"]) && aws_iam_role.publisher["p2-x9"].name == "desktop-pull-publisher-p2-x9"
    error_message = "One publisher role per profile."
  }
  assert {
    condition     = jsonencode(one([for c in one(data.aws_iam_policy_document.trust["p2-x9"].statement).condition : c.values if c.variable == "token.actions.githubusercontent.com:sub"])) == jsonencode(["repo:AgentWorkforce/relay-app:environment:desktop-p2-x9"])
    error_message = "A profile's role trusts only relay-app's desktop-<profile> environment."
  }
  assert {
    condition     = jsonencode(one([for c in one(data.aws_iam_policy_document.trust["p1"].statement).condition : c.values if c.variable == "token.actions.githubusercontent.com:aud"])) == jsonencode(["sts.amazonaws.com"])
    error_message = "aud is pinned to sts.amazonaws.com."
  }
  assert {
    condition     = one(one(data.aws_iam_policy_document.trust["p1"].statement).principals).identifiers == toset(["arn:aws:iam::111111111111:oidc-provider/token.actions.githubusercontent.com"])
    error_message = "The trust names the given OIDC provider."
  }
  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 0
    error_message = "An existing OIDC provider is reused."
  }
  assert {
    condition     = jsonencode([for st in data.aws_iam_policy_document.publish["p1"].statement : st.resources if contains(st.actions, "s3:PutObject")]) == jsonencode([["arn:aws:s3:::example-desktop-pull/pull/p1/*"]])
    error_message = "A publisher writes only its own profile's prefix."
  }
  assert {
    condition     = !contains(flatten([for st in data.aws_iam_policy_document.publish["p1"].statement : st.actions]), "s3:DeleteObject")
    error_message = "The publisher cannot delete."
  }
  assert {
    condition     = length([for st in data.aws_iam_policy_document.publish["p1"].statement : st if contains(st.actions, "s3:ListBucket")]) == 1 && alltrue([for st in data.aws_iam_policy_document.publish["p1"].statement : length(st.condition) == 0 if contains(st.actions, "s3:ListBucket")])
    error_message = "ListBucket is unconditional, so HeadObject of a missing SHA256SUMS answers 404, not 403."
  }
}

run "creates_the_oidc_provider_when_asked" {
  command = apply
  variables {
    publisher = { create = true, create_oidc_provider = true }
  }
  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 1
    error_message = "The provider is created."
  }
}

run "bucket_only_by_default" {
  command = plan
  variables {
    publisher = {}
  }
  assert {
    condition     = length(aws_iam_role.publisher) == 0 && length(aws_iam_role_policy.publish) == 0 && length(aws_iam_openid_connect_provider.github) == 0
    error_message = "The default makes no IAM."
  }
}

run "off_with_a_stale_create_oidc_flag_still_plans" {
  command = plan
  variables {
    publisher = { create = false, create_oidc_provider = true }
  }
  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 0
    error_message = "No provider without a publisher."
  }
}

run "refuses_both_oidc_sources" {
  command = plan
  variables {
    publisher = { create = true, create_oidc_provider = true, github_oidc_provider_arn = "arn:aws:iam::111111111111:oidc-provider/token.actions.githubusercontent.com" }
  }
  expect_failures = [var.publisher]
}

run "refuses_an_empty_oidc_arn" {
  command = plan
  variables {
    publisher = { create = true, github_oidc_provider_arn = "" }
  }
  expect_failures = [var.publisher]
}

run "refuses_a_bad_reader" {
  command = plan
  variables {
    readers = { P1 = ["12345"] }
  }
  expect_failures = [var.readers]
}

run "refuses_bad_bucket_names" {
  command = plan
  variables {
    bucket_name = "example..pull"
  }
  expect_failures = [var.bucket_name]
}

run "refuses_an_ip_bucket_name" {
  command = plan
  variables {
    bucket_name = "192.168.5.4"
  }
  expect_failures = [var.bucket_name]
}

run "refuses_a_long_role_name_prefix" {
  command = plan
  variables {
    publisher = { create = true, create_oidc_provider = true, role_name_prefix = "a-role-name-prefix-too-long" }
  }
  expect_failures = [var.publisher]
}
