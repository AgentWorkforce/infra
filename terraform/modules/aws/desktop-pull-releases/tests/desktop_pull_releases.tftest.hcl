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
    defaults = { arn = "arn:aws:iam::111111111111:role/desktop-pull-releases-publisher", id = "desktop-pull-releases-publisher" }
  }
}

variables {
  bucket_name = "example-desktop-pull"
  readers = {
    p1      = ["222222222222"]
    "p2-x9" = ["333333333333", "333333333333", "222222222222"]
  }
  publisher = {
    environments             = ["desktop-p1", "desktop-p2-x9"]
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
    condition     = jsondecode(aws_s3_bucket_policy.releases.policy).Statement[0].Condition.Bool["aws:SecureTransport"] == "false" && jsondecode(aws_s3_bucket_policy.releases.policy).Statement[0].Effect == "Deny"
    error_message = "Requests without TLS are denied."
  }
  assert {
    condition     = length(jsondecode(aws_s3_bucket_policy.releases.policy).Statement) == 5
    error_message = "TLS deny plus a read and a list statement per profile."
  }
  assert {
    condition = alltrue([for s in jsondecode(aws_s3_bucket_policy.releases.policy).Statement : (
      s.Effect == "Deny" ||
      (s.Action == "s3:GetObject" && (s.Resource == "arn:aws:s3:::example-desktop-pull/pull/p1/*" || s.Resource == "arn:aws:s3:::example-desktop-pull/pull/p2-x9/*")) ||
      (s.Action == "s3:ListBucket" && s.Resource == "arn:aws:s3:::example-desktop-pull" && length(s.Condition.StringLike["s3:prefix"]) == 1)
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
    condition     = output.pull_s3_uris["p1"] == "s3://example-desktop-pull/pull/p1/"
    error_message = "The URI relay-app's PULL_RELEASES_S3_URI takes."
  }
}

run "publisher_trusts_only_named_environments" {
  command = plan
  assert {
    condition     = jsonencode(sort(flatten([for s in data.aws_iam_policy_document.trust[0].statement : [for c in s.condition : c.values if c.variable == "token.actions.githubusercontent.com:sub"]]))) == jsonencode(["repo:AgentWorkforce/relay-app:environment:desktop-p1", "repo:AgentWorkforce/relay-app:environment:desktop-p2-x9"])
    error_message = "Only relay-app's named desktop-<profile> environments may assume the role."
  }
  assert {
    condition     = alltrue([for s in data.aws_iam_policy_document.trust[0].statement : length([for c in s.condition : c if c.variable == "token.actions.githubusercontent.com:aud" && contains(c.values, "sts.amazonaws.com")]) == 1])
    error_message = "Every trust statement pins aud to sts.amazonaws.com."
  }
  assert {
    condition     = !contains(flatten([for s in data.aws_iam_policy_document.publish[0].statement : s.actions]), "s3:DeleteObject")
    error_message = "The publisher cannot delete."
  }
  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 0
    error_message = "An existing OIDC provider is reused."
  }
}

run "no_iam_when_publisher_is_off" {
  command = plan
  variables {
    publisher = { create = false }
  }
  assert {
    condition     = length(aws_iam_role.publisher) == 0 && length(aws_iam_role_policy.publish) == 0
    error_message = "publisher.create = false makes no IAM."
  }
}

run "refuses_a_bad_reader" {
  command = plan
  variables {
    readers = { P1 = ["12345"] }
  }
  expect_failures = [var.readers]
}
