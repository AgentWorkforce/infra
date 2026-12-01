# Cyclon legacy upload metadata reader

A broker-only, one-hour AWS role for checking an already known staged upload
under the one reviewed Cyclon organization and workspace. The role and the
legacy buffered-upload bucket share an AWS account. Its single allow is
`s3:ListBucket` for that bucket owner and the buffered workspace prefix,
including its trailing slash. Explicit denies cover other owners, buckets,
prefixes, and actions. The broker must supply its standard request tags and
source identity to assume the role.

Use `ListObjectsV2` with the exact active staging key as the prefix and confirm
an exact key match locally. The result provides existence, modification time,
size, ETag and storage class. [AWS ListObjectsV2](https://docs.aws.amazon.com/AmazonS3/latest/API/API_ListObjectsV2.html)

`HeadObject` needs the same IAM permission as an object download, so this
role uses listing metadata. [AWS HeadObject permissions](https://docs.aws.amazon.com/AmazonS3/latest/API/API_HeadObject.html)

## Review and operation

The code-only plan for an empty root adds an IAM role and its inline listing
policy. The checked examples use synthetic values and a mocked AWS provider.
Before any separately approved production apply, resolve the organization
and workspace together through the authorized directory lookup, verify the
bucket owner and the deployed writer's key root, and review the exact saved
plan using private variables. Keep tenant identifiers, resource names,
and plan and state artifacts in approved private storage.

The S3 backend enables native locking. Configure the private state bucket and
key without overriding locking. The separately approved backend identity
needs access to the state key and Get, Put, and Delete on its exact
`.tflock` key. [Terraform S3 backend permissions](https://developer.hashicorp.com/terraform/language/backend/s3#s3-bucket-permissions)

Issuance also needs a separately reviewed exact broker target grant and
runtime policy entry. The committed broker allowlist and source policies do
not reference this target. The role provides storage evidence only. Admission
and attempt records, index status, and caller-scoped readability require
their own verified read paths.

```bash
terraform init -backend=false -input=false
terraform validate
terraform test
```

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.11 |
| aws | >= 6.0, < 7.0 |

### Providers

| Name | Version |
| ---- | ------- |
| aws | >= 6.0, < 7.0 |

### Resources

| Name | Type |
| ---- | ---- |
| [aws_iam_role.reader](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.metadata](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| account\_id | Account that owns both the legacy buffered-upload bucket and its reader role. | `string` | n/a | yes |
| broker\_role\_arn | Exact layered-infra-ops credential broker role from the broker provisioning root. | `string` | n/a | yes |
| bucket | The verified legacy buffered-upload bucket and the deployed writer's key root. | ```object({ name = string key_root = string })``` | n/a | yes |
| region | Commercial AWS region for the reader's Terraform provider. | `string` | n/a | yes |
| tenant | Privately verified Cyclon organization and Default workspace IDs from the same directory binding. | ```object({ organization_id = string workspace_id = string })``` | n/a | yes |

### Outputs

| Name | Description |
| ---- | ----------- |
| role\_arn | Exact reader role ARN for separately reviewed broker vending. |
<!-- END_TF_DOCS -->
