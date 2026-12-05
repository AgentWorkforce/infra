# Hosted plan diagnostic reader

This root adds one temporary inline policy to the existing sessions broker role.
It enables Infra Ops to read the current version of these two diagnostics:

- Queue-delay run 47559995021, attempt 1
- Indexer-cap run 47561588321, attempt 1

Each object key is derived from that run's verified hosted state key, using
the same prefix as the hosted workflow and the fixed run-attempt suffix.
The S3 allow names only those two objects. KMS decrypt is restricted to each
object's verified key, account, encryption context, and regional S3 service.
This root has no AWS data sources and does not read either diagnostic.

Confirm each object's S3 Bucket Key status and exact key before configuring
the grant. AWS uses the bucket ARN as the KMS context for objects with a Bucket
Key and the object ARN otherwise. Both objects and keys must belong to the
sessions account in us-east-1, the only region the deployed broker allows.
[S3 SSE-KMS permissions and context](https://docs.aws.amazon.com/AmazonS3/latest/userguide/UsingKMSEncryption.html)

## Protected issuance and retirement

1. Infra Ops names the verified operator who will request and use the credential.
   The requester must have a different verified Relay identity from the broker,
   which rejects its own messages. Use an encrypted 15-minute broker request in
   the sessions account with account scope and run tag `hosted-plan-diagnostics`.
   Request only `s3:GetObject` on the two exact diagnostics and `kms:Decrypt`
   on their exact keys. Keep resource identifiers
   and payloads in an approved private broker intake. Confirm that path before
   preparing the pending request. Leave the grant disabled if the only available
   intake would put the exact resources on Relay.
2. Bind the pending broker request ID and operator source identity in private inputs.
   Review a plan that adds only `aws_iam_role_policy.diagnostic[0]`, and schedule
   the 15-minute window using the fixed UTC start time in that plan. The AWS
   policy enforces both time bounds, including for a session minted near expiry.
   Use a separately approved protected IaC executor and saved-plan apply. The
   hosted pipeline and bootstrap workflows do not own this inline policy.
3. Infra Ops completes the approved broker issuance and reads the two objects
   over TLS, without a version selector or checksum-mode override. Keep raw
   diagnostics and credentials in Infra Ops custody. Return only the sanitized
   error category and static resource address for each run. Expiry cuts off access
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
| account\_id | Account that owns the existing sessions broker role, diagnostic buckets, and KMS keys. | `string` | n/a | yes |
| region | Verified diagnostic storage and KMS region. The existing sessions-prod broker approval route is restricted to us-east-1. | `string` | n/a | yes |
| grant | Private binding for one approved Infra Ops broker request. Null removes the temporary inline policy. | ```object({ queue_delay = object({ bucket_name = string state_key = string kms_key_id = string bucket_key = bool }) indexer_cap = object({ bucket_name = string state_key = string kms_key_id = string bucket_key = bool }) source_identity = string request_id = string starts_at = string })``` | `null` | no |
<!-- END_TF_DOCS -->
