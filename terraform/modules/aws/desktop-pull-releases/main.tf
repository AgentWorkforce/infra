# A private bucket of attested Desktop pull bundles (relay-app
# docs/enterprise-distribution.md, Pull model). Desktop Promote uploads each
# profile's bundle to pull/<profile>/v<version>/; the customer's operator reads
# it with its own AWS account's credentials, so it needs no GitHub access.
data "aws_partition" "current" {}
data "aws_caller_identity" "current" {}

locals {
  p          = data.aws_partition.current.partition
  bucket_arn = "arn:${local.p}:s3:::${var.bucket_name}"
  oidc_host  = "token.actions.githubusercontent.com"
  publish    = var.publisher.create ? toset(keys(var.readers)) : toset([])
  oidc_arn = (var.publisher.create && var.publisher.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn :
  coalesce(var.publisher.github_oidc_provider_arn, "arn:${local.p}:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/${local.oidc_host}"))

  # A Sid is alphanumeric; profile ids are lowercase, so an upper-case X for
  # each hyphen keeps every profile's Sid distinct (p-1 -> pX1, never p1).
  # One statement pair per profile: read its objects, list only its prefix.
  reader_statements = flatten([
    for profile in sort(keys(var.readers)) : [
      {
        Sid       = "Read${replace(profile, "-", "X")}Bundles"
        Effect    = "Allow"
        Principal = { AWS = [for a in sort(distinct(var.readers[profile])) : "arn:${local.p}:iam::${a}:root"] }
        Action    = "s3:GetObject"
        Resource  = "${local.bucket_arn}/pull/${profile}/*"
      },
      {
        Sid       = "List${replace(profile, "-", "X")}Prefix"
        Effect    = "Allow"
        Principal = { AWS = [for a in sort(distinct(var.readers[profile])) : "arn:${local.p}:iam::${a}:root"] }
        Action    = "s3:ListBucket"
        Resource  = local.bucket_arn
        Condition = { StringLike = { "s3:prefix" = ["pull/${profile}/*"] } }
      },
    ]
  ])
}

resource "aws_s3_bucket" "releases" {
  #checkov:skip=CKV2_AWS_62:Nothing consumes upload events.
  #checkov:skip=CKV_AWS_18:Access logs need a separate target bucket; CloudTrail data events are the account's choice.
  #checkov:skip=CKV_AWS_144:Bundles are rebuilt from the attested candidate; replication needs a second region.
  #checkov:skip=CKV_AWS_145:SSE-S3 on purpose: SSE-KMS would need every reader account in a key policy.
  bucket = var.bucket_name
  tags   = var.tags
}

resource "aws_s3_bucket_ownership_controls" "releases" {
  bucket = aws_s3_bucket.releases.id
  rule { object_ownership = "BucketOwnerEnforced" }
}

resource "aws_s3_bucket_public_access_block" "releases" {
  bucket                  = aws_s3_bucket.releases.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "releases" {
  bucket = aws_s3_bucket.releases.id
  versioning_configuration { status = "Enabled" }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "releases" {
  bucket = aws_s3_bucket.releases.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "releases" {
  bucket     = aws_s3_bucket.releases.id
  depends_on = [aws_s3_bucket_versioning.releases]
  rule {
    id     = "noncurrent-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration { noncurrent_days = var.noncurrent_version_days }
    abort_incomplete_multipart_upload { days_after_initiation = 7 }
  }
}

resource "aws_s3_bucket_policy" "releases" {
  bucket     = aws_s3_bucket.releases.id
  depends_on = [aws_s3_bucket_public_access_block.releases]
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat([
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource  = [local.bucket_arn, "${local.bucket_arn}/*"]
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
    ], local.reader_statements)
  })
}

# --- The publishers: Desktop Promote, through GitHub OIDC, one role per profile ---

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.publisher.create && var.publisher.create_oidc_provider ? 1 : 0
  url            = "https://${local.oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
  tags           = var.tags
}

# Only relay-app's desktop-<profile> environment: the promote job runs there.
# The sub claim pins the environment, not the branch: give each desktop-<profile>
# environment a deployment-branch policy of main. A bundle uploaded from any other
# ref is still refused downstream, because 08 publish verifies the attestation
# against desktop-promote.yml on refs/heads/main before it runs anything.
data "aws_iam_policy_document" "trust" {
  for_each = local.publish
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.oidc_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.publisher_repository}:environment:desktop-${each.key}"]
    }
  }
}

resource "aws_iam_role" "publisher" {
  for_each             = local.publish
  name                 = "${var.publisher.role_name_prefix}-${each.key}"
  path                 = var.publisher.role_path
  permissions_boundary = var.publisher.permissions_boundary
  assume_role_policy   = data.aws_iam_policy_document.trust[each.key].json
  max_session_duration = 3600
  tags                 = var.tags
}

# Upload and read back under pull/<profile>/ only, with no delete. IAM does not
# stop a publisher overwriting a current object: the promote job refuses to
# replace a SHA256SUMS that differs, and a replaced object's old version stays
# recoverable for noncurrent_version_days, then expires. ListBucket is unconditional
# on purpose: the promote job's HeadObject of a SHA256SUMS that does not exist
# yet carries no s3:prefix, so a prefix-conditioned grant would turn S3's 404
# into a 403 and stop the first upload of every version. The bucket holds only
# these bundles; listing shows a publisher other profiles' key names, never
# their contents.
data "aws_iam_policy_document" "publish" {
  for_each = local.publish
  statement {
    sid       = "ListBundles"
    actions   = ["s3:ListBucket"]
    resources = [local.bucket_arn]
  }
  statement {
    sid       = "ReadWriteOwnBundles"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"]
    resources = ["${local.bucket_arn}/pull/${each.key}/*"]
  }
}

resource "aws_iam_role_policy" "publish" {
  for_each = local.publish
  name     = "desktop-pull-releases-publish"
  role     = aws_iam_role.publisher[each.key].id
  policy   = data.aws_iam_policy_document.publish[each.key].json
}
