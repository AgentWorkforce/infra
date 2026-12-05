# Hosted queue plan diagnostic reader

This root adds one temporary inline policy to the existing sessions broker role.
It enables Infra Ops to read the current version of the queue-delay diagnostic
for run 47559995021, attempt 1. The policy admits only
`plans/<hosted state key without .tfstate>/47559995021-1/plan.err` in the verified
plan-store bucket. The only KMS permission is decrypt through regional S3 using
the verified key, account, and encryption context. This root has no AWS data
sources and does not read the diagnostic contents. Confirm that the store
and key are in us-east-1, the only region the deployed sessions broker allows.

Confirm whether the diagnostic object uses an S3 Bucket Key when establishing
the private inputs. AWS uses the bucket ARN as the KMS context when it does,
and the object ARN otherwise. In either case the S3 allow names only the single
object. [S3 SSE-KMS permissions and context](https://docs.aws.amazon.com/AmazonS3/latest/userguide/UsingKMSEncryption.html)

## Protected issuance and retirement

1. Infra Ops names the verified operator who will request and use the credential.
   The requester must have a different verified Relay identity from the broker,
   which rejects its own messages. Use an encrypted 15-minute broker request in
   the sessions account with account scope, run tag
   `queue-plan-diag-47559995021-1`, and only `s3:GetObject` on the
   exact diagnostic and `kms:Decrypt` on its exact key. Keep resource identifiers
   and payloads in an approved private broker intake. Confirm that path before
   preparing the pending request. Leave the grant disabled if the only available
   intake would put the exact resources on Relay.
2. Bind the pending broker request ID and operator source identity in private inputs.
   Review a plan that adds only `aws_iam_role_policy.diagnostic[0]`, and schedule
   the 15-minute window using the fixed UTC start time in that plan. The AWS
   policy enforces both time bounds, including for a session minted near expiry.
   Use a separately approved protected IaC executor and saved-plan apply. The
   hosted pipeline and bootstrap workflows do not own this inline policy.
3. Infra Ops completes the approved broker issuance and reads the object over
   TLS, without a version selector or checksum-mode override. Keep the raw
   diagnostic and credentials in Infra Ops custody. Return only the sanitized
   category and static resource address. Expiry cuts off the read permission
   even if the inline policy still exists.
4. After readback, plan with `grant = null` in the same root and state. Review
   and apply only the removal of `aws_iam_role_policy.diagnostic[0]` through the
   approved protected IaC path. The existing broker role, policy attachments,
   and permissions for other requests stay with their existing Terraform roots.

The default plan adds no resources. The mocked tests cover the one-policy
enablement, expiry, and retirement. The S3 backend uses native locking and needs
an approved state identity for only this root's state and lock keys.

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
| [aws_iam_role_policy.diagnostic](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| account\_id | Account that owns the existing sessions broker role, plan store bucket, and KMS key. | `string` | n/a | yes |
| region | Verified plan-store and KMS region. The existing sessions-prod broker approval route is restricted to us-east-1. | `string` | n/a | yes |
| grant | Private binding for one approved Infra Ops broker request. Null removes the temporary inline policy. | ```object({ bucket_name = string state_key = string kms_key_id = string bucket_key = bool source_identity = string request_id = string starts_at = string })``` | `null` | no |
<!-- END_TF_DOCS -->
