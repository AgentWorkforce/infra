# desktop-pull-releases

A private S3 bucket of attested Agent Relay Desktop pull bundles, plus the
role relay-app's Desktop Promote assumes through GitHub OIDC to upload them
(relay-app `docs/enterprise-distribution.md`, Pull model).

- Desktop Promote uploads each profile's bundle to
  `pull/<profile>/v<version>/` (`PULL_RELEASES_S3_URI` and
  `PULL_RELEASES_AWS_ROLE_ARN` in the profile's `desktop-<profile>`
  environment).
- The customer's operator reads that prefix with its own AWS account's
  credentials and publishes to its own feed
  (`08-desktop-updates.sh publish <version> --from-s3 s3://<bucket>/pull/<profile>/`).
  It needs no GitHub access: `gh attestation verify --bundle` needs no
  sign-in.
- Block Public Access, bucket-owner-enforced ownership, SSE-S3 (no KMS key
  policy has to name reader accounts), versioned, TLS only.
- Each `readers` account's root gets `s3:GetObject` on its profile's prefix
  and `s3:ListBucket` limited to that prefix, nothing else. The customer
  grants its own principals with an IAM policy such as:

  ```json
  {"Version": "2012-10-17", "Statement": [
    {"Effect": "Allow", "Action": "s3:GetObject", "Resource": "arn:aws:s3:::<bucket>/pull/<profile>/*"},
    {"Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::<bucket>",
     "Condition": {"StringLike": {"s3:prefix": "pull/<profile>/*"}}}]}
  ```

- The publisher role may list, read and upload under `pull/` and cannot
  delete. It trusts only the named relay-app `desktop-<profile>`
  environments.

Keep real profile ids and account ids in private tfvars, never in this
repository.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.6 |
| aws | >= 6.0, < 7.0 |

### Providers

| Name | Version |
| ---- | ------- |
| aws | >= 6.0, < 7.0 |

### Resources

| Name | Type |
| ---- | ---- |
| [aws_iam_openid_connect_provider.github](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_openid_connect_provider) | resource |
| [aws_iam_role.publisher](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.publish](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_s3_bucket.releases](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket_lifecycle_configuration.releases](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_lifecycle_configuration) | resource |
| [aws_s3_bucket_ownership_controls.releases](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_ownership_controls) | resource |
| [aws_s3_bucket_policy.releases](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_policy) | resource |
| [aws_s3_bucket_public_access_block.releases](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_public_access_block) | resource |
| [aws_s3_bucket_server_side_encryption_configuration.releases](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_server_side_encryption_configuration) | resource |
| [aws_s3_bucket_versioning.releases](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_versioning) | resource |
| [aws_caller_identity.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/caller_identity) | data source |
| [aws_iam_policy_document.publish](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_iam_policy_document.trust](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_partition.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/partition) | data source |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| bucket\_name | The private pull-releases bucket. One bucket serves every pull profile, one prefix each (pull/<profile>/). | `string` | n/a | yes |
| noncurrent\_version\_days | Days a replaced or deleted object version is kept. | `number` | `90` | no |
| publisher | The role relay-app's Desktop Promote assumes through GitHub OIDC to upload bundles (its PULL\_RELEASES\_AWS\_ROLE\_ARN). create = false makes no IAM. environments are the relay-app GitHub environments (desktop-<profile>) whose OIDC subject may assume it. The account has at most one GitHub OIDC provider: set create\_oidc\_provider only where none exists, else pass its ARN. | ```object({ create = optional(bool, true) role_name = optional(string, "desktop-pull-releases-publisher") role_path = optional(string, "/") permissions_boundary = optional(string) repository = optional(string, "AgentWorkforce/relay-app") environments = optional(list(string), []) create_oidc_provider = optional(bool, false) github_oidc_provider_arn = optional(string) })``` | `{}` | no |
| readers | The AWS accounts that may read each profile's prefix: profile id => account ids. Each account's root is granted s3:GetObject on pull/<profile>/* and s3:ListBucket limited to that prefix, so the customer decides which of its own principals may read (their IAM policy must also allow it). Keep real values in private tfvars. | `map(list(string))` | `{}` | no |
| tags | Tags for every resource. | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| bucket\_name | The pull-releases bucket. |
| bucket\_region | The bucket's region (relay-app's PULL\_RELEASES\_AWS\_REGION variable). |
| publisher\_role\_arn | PULL\_RELEASES\_AWS\_ROLE\_ARN for the publishing environments; null when publisher.create is false. |
| pull\_s3\_uris | Each reader profile's PULL\_RELEASES\_S3\_URI (relay-app desktop-<profile> environment secret). |
<!-- END_TF_DOCS -->
