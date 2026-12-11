# aws/search

**Optional.** An Amazon OpenSearch Service **VPC domain** as the transcript search index. It replaces ClickHouse; the default stays Postgres `pg_trgm`. It is meant for the sessions pipeline's OpenSearch `SearchIndexAdapter` (sessions-pipeline-cloud); the charts set no value for it.

- VPC domain in your subnets and security groups. Zone awareness follows the number of subnets (2 or 3).
- Encryption at rest (customer key optional), node-to-node encryption, HTTPS enforced with `Policy-Min-TLS-1-2-PFS-2023-10`.
- Fine-grained access control with an **IAM master user** (`master_user_arn`). There is no internal user database and no anonymous access.
- Sized for per-event transcript text: 3 `r7g.large.search` data nodes (4 with two subnets, a multiple of the AZ count) with 200 GiB gp3 each, plus 3 dedicated `m7g.large.search` cluster managers. Every size is a variable.
- **Destroy guard:** default domains retain literal `prevent_destroy=true`; the unindexed historical address moves to `aws_opensearch_domain.this[0]`. New synthetic fixtures may explicitly select `disposable=true` and retire through a reviewed Terraform destroy with state intact. An unconditional built-in `terraform_data.creation_mode` stores the selected mode and rejects ordinary flips after correct enrollment. Its destruction remains allowed so disposable teardown works. Never use disposable mode for durable/customer data.
- **Old/unmarked states remain held for independently reviewed unchanged-mode enrollment.** The marker cannot prove historical mode when first added. The two known reviewed AWS runners additionally classify exact native saved-plan prior state and before IDs: an unmarked domain may enroll only its existing branch, with the same ID, all search AWS resources no-op and only the fixed marker created. The qualification is `legacy-or-missing-marker unchanged-domain`: a single snapshot cannot distinguish genuine legacy from an earlier lost marker. Unmarked destroy, a mode flip, mixed/deposed/unknown history, mismatched IDs, marker replacement or marker-only removal while the domain survives is refused. An enrolled full owned disposable destroy deletes its marker and all managed search objects together. Protected retirement still needs a separately reviewed source/lifecycle change.
- **Retrying a failed first create.** The marker has no dependencies, so a first apply whose domain create fails (for example, without the `AWSServiceRoleForAmazonOpenSearchService` service-linked role) still records the marker, workload roles and policies, log groups, log resource policy and Pod Identity associations. The runners admit the retry as `fresh-retry` only when prior state has the marker but no domain and no domain policy (which depends on the domain, so its presence means a domain once existed), the domain is created in the branch the stored marker names, the marker is an exact no-op with the same ID and mode, and every other search object is either unchanged or newly created. Any update, replacement or deletion of a recorded object, drift, a mode change or a lost-domain history still holds. Fix the cause (create the service-linked role), then prepare and review a new plan; do not `state rm` or target-destroy the partial objects.
- This is source/plan history validation, not remote backend attestation or a guard against an operator removing source/state or replacing the marker with raw Terraform. Standalone Terraform cannot enforce first legacy-enrollment provenance. Do not state-rm, natively delete, blindly upgrade/adopt old state, or silently repin existing proof source/inputs to bypass a refusal.

- Two workload roles trusted by EKS Pod Identity (and IRSA): **indexer** (the sessions-pipeline search stage: `ESHttpGet/Head/Post/Put/Delete/Patch`) and **reader** (the session read API: `ESHttpGet/Head/Post`). With the master user, map them as `backend_roles` to OpenSearch roles scoped to the transcript indices.
- Pod Identity allows one role per ServiceAccount. When the pod already has a role, set `workload_roles = { create = false }`, attach `indexer_policy_json` / `reader_policy_json` to that role, and list it in `additional_principal_arns`. Do not attach the indexer policy to a role shared with pods that only read. `examples/aws` binds the two roles to their own `indexer_service_account` and `reader_service_account`.
- Application, search-slow and index-slow logs go to CloudWatch. Add `AUDIT_LOGS` once audit logging is configured in the security plugin.
- Prerequisite: the `AWSServiceRoleForAmazonOpenSearchService` service-linked role.

Search drift holds a plan, with one exception: the domain's `access_policies` and a workload role's `inline_policy`, which separate managed resources write, so Terraform reports them as drift after create. Each is admitted only as the sole changed field, while the managed resource is a no-op. A role's `inline_policy` must read back exactly the policies managed in state: the OpenSearch policy and, once created, the sessions read policy. The control is that an out-of-band edit makes the managed resource report its own drift, which still holds. Comparing values only ties the field to that resource's refreshed read; it does not prove the value matches the configuration.

## Sessions bucket read

Set `sessions_bucket_read` to give the indexer and reader roles read-only access to the sessions bucket: `s3:ListBucket` on the bucket, `s3:GetObject` on its objects and `kms:Decrypt` on its key through S3. There are no write permissions. Set `kms_key_arn` to the bucket's customer-managed key; leave it null when the bucket uses the AWS-managed `aws/s3` key, whose key policy already allows S3 use in the account.

Leaving it unset adds nothing. Setting it creates one `sessions-read-<domain_name>` inline policy on each role, as a new `aws_iam_role_policy.sessions_read` resource: no role or domain is replaced, and the existing OpenSearch policy does not change. On a state that has not recorded `creation_mode` yet, apply once with the input unset so the marker enrolls, then set it; the classifier holds a plan that does both. With `workload_roles.create = false`, the module creates no policy: attach `sessions_read_policy_json` to your roles.

### After apply

IAM only opens the door: OpenSearch fine-grained access control still has to map each role. Both steps run once per domain, signed as `master_user_arn`. No other AWS change is needed, and pods pick up the IAM policy without a restart.

`scripts/selfhost/opensearch-roles.sh` does both steps below (through the same relay pod), keeps any mapping entries the domain already has, and verifies the result; `--check` only verifies ([docs/self-hosted-eks.md](../../../../docs/self-hosted-eks.md#opensearch-roles)). The manual requests follow.

**Index pattern.** The sessions-pipeline search indexer writes one index, `<indexPrefix>-transcript-events`, where `<indexPrefix>` is the chart's `sessions-pipeline.searchIndexer.search.opensearch.indexPrefix` (rendered as `SEARCH_INDEX_OPENSEARCH_INDEX_PREFIX`). The chart defaults it to `relayhistory`, and the `aws-rds-native` profile sets `relayhistory` on both `searchIndexer` and `sessionReadApi` (an empty read API `indexPrefix` also means `relayhistory` in the pipeline), so the default pattern is `relayhistory-*`. If you override `indexPrefix`, set the same value on `searchIndexer` and `sessionReadApi` and use `<indexPrefix>-*` below. The `aws-environments` output `verification.search.index_prefix` (`<name_prefix>-<environment>-`, e.g. `agent-relay-dev-`) is different: it names only the data-path verifier's scratch indices (`<name>-proof-<run-id>`), and the verifier maps its own scoped roles. It does not cover the application index unless you deliberately set `indexPrefix` to match it.

```sh
INDEX_PATTERN='relayhistory-*'   # <indexPrefix>-* when the chart overrides indexPrefix
```

**In-VPC access.** The domain has only a VPC endpoint, so the requests must originate inside the VPC. From an operator laptop without a VPC route, relay through a temporary pod in the cluster (the node security groups already reach the domain on 443). It runs in `default` because the application namespace may not exist before the Helm install. Run the `kubectl` steps with your operator identity, and assume the master role only inside a subshell so the cleanup still runs as the operator:

```sh
ENDPOINT="$(aws opensearch describe-domain --domain-name "$DOMAIN" --query 'DomainStatus.Endpoints.vpc' --output text)"
kubectl -n default run opensearch-relay --image=alpine/socat --restart=Never -- \
  TCP-LISTEN:9443,fork,reuseaddr "TCP:$ENDPOINT:443"
kubectl -n default wait --for=condition=Ready pod/opensearch-relay --timeout=120s
kubectl -n default port-forward pod/opensearch-relay 9443:9443 & PF=$!

(
  # Master-user credentials exist only in this subshell.
  read -r AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN < <(
    aws sts assume-role --role-arn "$MASTER_ROLE_ARN" --role-session-name opensearch-role-mapping \
      --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text)
  # TLS and the SigV4 Host stay the real endpoint; --connect-to only redirects the TCP connection.
  os() {  # os METHOD PATH [curl args...]
    local method="$1" path="$2"; shift 2
    curl -sS --fail-with-body --connect-to "$ENDPOINT:443:127.0.0.1:9443" \
      --aws-sigv4 "aws:amz:$REGION:es" --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
      -H "x-amz-security-token: $AWS_SESSION_TOKEN" -H 'Content-Type: application/json' \
      -X "$method" "https://$ENDPOINT$path" "$@"
  }
  os GET /_plugins/_security/api/account   # must report the master role ARN
  # ...the four mapping requests below...
)

kill "$PF"; kubectl -n default delete pod opensearch-relay
```

Put the four `os PUT` requests from the steps below inside the subshell. An approved runner that already has a route into the VPC can skip the pod and call the endpoint directly (for example with `awscurl --service es`).

`indexer_role_arn` and `reader_role_arn` are module outputs.

1. Map the indexer to write and index bootstrap on the pattern, with cluster monitor and bulk:

   ```sh
   os PUT /_plugins/_security/api/roles/relayhistory_indexer \
     -d '{"cluster_permissions":["cluster_monitor","indices:data/write/bulk","indices:data/read/mget","indices:data/read/scroll*"],"index_permissions":[{"index_patterns":["'"$INDEX_PATTERN"'"],"allowed_actions":["write","create_index","indices:data/write/bulk*","indices:monitor/settings/get","indices:admin/mapping/put","indices:data/read/search*","indices:data/read/scroll*","indices:data/read/mget*","indices:data/write/delete/byquery","indices:admin/refresh*","indices:admin/get","indices:admin/analyze"]}]}'
   os PUT /_plugins/_security/api/rolesmapping/relayhistory_indexer \
     -d "{\"backend_roles\":[\"$INDEXER_ROLE_ARN\"]}"
   ```

2. Map the reader to read on the pattern:

   ```sh
   os PUT /_plugins/_security/api/roles/relayhistory_reader \
     -d '{"index_permissions":[{"index_patterns":["'"$INDEX_PATTERN"'"],"allowed_actions":["read"]}]}'
   os PUT /_plugins/_security/api/rolesmapping/relayhistory_reader \
     -d "{\"backend_roles\":[\"$READER_ROLE_ARN\"]}"
   ```

The indexer needs this whole list. OpenSearch checks `_bulk` and `_mget` at cluster level, so it needs the `indices:data/write/bulk` and `indices:data/read/mget` cluster permissions (the indexer sends `_mget` after a `_bulk` version conflict to tell a delete tombstone from a newer document, for example when an erased session is reconciled; without it that session's search-index stage fails with `http_403:security_exception`). `_delete_by_query` scrolls as soon as a document matches, and OpenSearch checks `indices:data/read/scroll` at cluster level too, so the indexer also needs the `indices:data/read/scroll*` cluster permission: without it the indexer's delete of an erased session's documents, or of stale rows on a reindex, fails with `http_403:security_exception` while documents match (the index-level grant alone is not enough), and index bootstrap returns 403 without `create_index`, `indices:monitor/settings/get`, `indices:admin/mapping/put` and `indices:admin/analyze` on the pattern. Transcript v2 schema creation calls `POST /<prefix>-transcript-events-v2/_analyze`. The reader mapping is the minimum: a reader that sends `_msearch` or `_mget` also needs `cluster_composite_ops_ro`, because those are checked at cluster level too.

The mandatory pure classifier is `creation_mode.py`; it accepts only native saved-plan `show -json` objects for exact `module.search` addresses used by `examples/aws-environments` and `examples/aws-search-proof`. It accepts no caller mode, path override, skip flag or digest as authority. Both runner paths check before publishing the plan receipt and again before apply; existing exact-plan review, source/input seals and state locks remain required. Search-proof's closed AWS address/action contract remains unchanged apart from the new built-in marker.

Offline validation separates native HCL history from classifier fixtures. Both pinned engines run shared-root creation/flip/same-mode/ordinary disposable mock-teardown checks. The separate manual Terraform legacy cross-module harness requires historical Git commit `d3040fa209ef5c90ce61bde2a776f783c01cfaba`; it was replayed locally, and is not newly required by shallow-checkout CI. OpenTofu 1.11.14 lacks `state_key`, so equivalent native legacy history remains unproven. `test_plan` UI output is not saved-plan JSON and omits prior state. Pure classifier tests use explicit saved-plan schema fixtures and exact native built-in marker fragments from offline `show -json`; they do not claim a full AWS saved-plan or cloud proof. Primary schemas: [lifecycle](https://developer.hashicorp.com/terraform/language/meta-arguments/lifecycle), [saved-plan JSON](https://developer.hashicorp.com/terraform/internals/json-format).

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
| terraform | n/a |

### Resources

| Name | Type |
| ---- | ---- |
| [aws_cloudwatch_log_group.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_group) | resource |
| [aws_cloudwatch_log_resource_policy.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/cloudwatch_log_resource_policy) | resource |
| [aws_eks_pod_identity_association.workload](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/eks_pod_identity_association) | resource |
| [aws_iam_role.workload](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.sessions_read](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.workload](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_opensearch_domain.disposable](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/opensearch_domain) | resource |
| [aws_opensearch_domain.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/opensearch_domain) | resource |
| [aws_opensearch_domain_policy.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/opensearch_domain_policy) | resource |
| [terraform_data.creation_mode](https://registry.terraform.io/providers/hashicorp/terraform/latest/docs/resources/data) | resource |
| [aws_caller_identity.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/caller_identity) | data source |
| [aws_partition.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/partition) | data source |
| [aws_region.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/region) | data source |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| domain\_name | OpenSearch domain name (3-28 characters, lowercase letter first). | `string` | n/a | yes |
| master\_user\_arn | IAM principal ARN that becomes the fine-grained access control master user (an admin role, not a workload role). It maps the indexer and reader roles to OpenSearch roles; see the README. | `string` | n/a | yes |
| security\_group\_ids | Existing security groups for the domain ENIs. Allow TCP 443 only from the indexer and read API pods (or their nodes). | `list(string)` | n/a | yes |
| subnet\_ids | Private subnets for the VPC domain, one per Availability Zone (2 or 3). The zone awareness count follows their number. | `list(string)` | n/a | yes |
| additional\_principal\_arns | Extra IAM principals allowed to send HTTP requests to the domain (still subject to fine-grained access control). | `list(string)` | `[]` | no |
| advanced\_options | Extra OpenSearch advanced options. | `map(string)` | `{}` | no |
| auto\_software\_update\_enabled | Apply service software updates in the off-peak window. | `bool` | `true` | no |
| automated\_snapshot\_start\_hour | Hour (UTC) of the daily automated snapshot. Ignored by OpenSearch 5.3+ domains, which take hourly snapshots. | `number` | `3` | no |
| create\_log\_resource\_policy | Create the CloudWatch Logs resource policy that lets OpenSearch write to the log groups. Disable when the account manages one centrally (the per-region limit is 10). | `bool` | `true` | no |
| dedicated\_master\_count | Cluster manager nodes (3 or 5). | `number` | `3` | no |
| dedicated\_master\_enabled | Dedicated cluster manager nodes (recommended for production). | `bool` | `true` | no |
| dedicated\_master\_type | Cluster manager node type. | `string` | `"m7g.large.search"` | no |
| disposable | Explicitly create a new disposable domain with Terraform destruction enabled. Defaults to protected. Stored-mode enrollment blocks later ordinary flips; unmarked existing states require independently reviewed unchanged-mode enrollment. Raw Terraform cannot prove first-enrollment history. | `bool` | `false` | no |
| ebs\_iops | Provisioned IOPS for gp3 (null uses the baseline). | `number` | `null` | no |
| ebs\_throughput | Provisioned throughput (MiB/s) for gp3 (null uses the baseline). | `number` | `null` | no |
| ebs\_volume\_size | gp3 volume per data node in GiB. Size for the transcript text plus replicas plus ~25% headroom. | `number` | `200` | no |
| ebs\_volume\_type | EBS volume type. | `string` | `"gp3"` | no |
| enabled | Create the domain. false creates no AWS resource (for a stack whose search lives elsewhere): no domain, policy, log groups, workload roles or Pod Identity associations, and subnet\_ids, security\_group\_ids and master\_user\_arn are not required. Only the local creation\_mode marker remains in state. Default true; turning it off on an existing protected domain is refused by prevent\_destroy. | `bool` | `true` | no |
| engine\_version | Engine version (OpenSearch\_X.Y). | `string` | `"OpenSearch_2.19"` | no |
| instance\_count | Data nodes, a multiple of the subnet (AZ) count. null picks the smallest multiple that is at least 3 (3 for one or three AZs, 4 for two). | `number` | `null` | no |
| instance\_type | Data node type. Memory-optimized (r7g) fits a full-text index of transcript events; use or1/or2 (OpenSearch Optimized) for heavy ingest. | `string` | `"r7g.large.search"` | no |
| kms\_key\_arn | Customer managed KMS key for encryption at rest. null uses the AWS managed aws/es key. | `string` | `null` | no |
| log\_kms\_key\_arn | KMS key for the log groups (its key policy must allow CloudWatch Logs). null uses CloudWatch's default encryption. | `string` | `null` | no |
| log\_publishing | CloudWatch log types to publish (ES\_APPLICATION\_LOGS, SEARCH\_SLOW\_LOGS, INDEX\_SLOW\_LOGS, AUDIT\_LOGS). Empty disables log publishing. | `list(string)` | ```[ "ES_APPLICATION_LOGS", "SEARCH_SLOW_LOGS", "INDEX_SLOW_LOGS" ]``` | no |
| log\_retention\_days | Retention of the published log groups. | `number` | `30` | no |
| multi\_az\_with\_standby\_enabled | Multi-AZ with Standby (needs 3 AZs, dedicated masters and a multiple of 3 data nodes). | `bool` | `false` | no |
| off\_peak\_window\_start | Off-peak window start (UTC) for service software updates and Auto-Tune. | ```object({ hours = number minutes = number })``` | ```{ "hours": 7, "minutes": 0 }``` | no |
| sessions\_bucket\_read | Grant the indexer and reader roles read-only access to the sessions bucket: s3:ListBucket on the bucket, s3:GetObject on its objects, and kms:Decrypt on its key through S3 in this Region. Set kms\_key\_arn to the bucket's customer-managed key; leave it null for a bucket on the AWS-managed aws/s3 key. null grants nothing. With workload\_roles.create = false, attach sessions\_read\_policy\_json to your roles instead. | ```object({ bucket_arn = string kms_key_arn = optional(string) })``` | `null` | no |
| tags | Tags applied to every resource. | `map(string)` | `{}` | no |
| tls\_security\_policy | Minimum TLS policy for the HTTPS endpoint. | `string` | `"Policy-Min-TLS-1-2-PFS-2023-10"` | no |
| workload\_roles | The two workload roles the module creates, trusted by EKS Pod Identity (and IRSA when oidc\_provider\_arn is set): indexer (the sessions-pipeline search stage: writes transcript events) and reader (the session read API: searches). Set create = false to skip them: attach indexer\_policy\_json / reader\_policy\_json to existing roles and list them in additional\_principal\_arns. EKS Pod Identity allows one association per ServiceAccount, so a ServiceAccount that already has a role (the sessions worker has the bucket role) needs a separate ServiceAccount for search. | ```object({ create = optional(bool, true) name_prefix = optional(string) path = optional(string, "/") permissions_boundary_arn = optional(string) oidc_provider_arn = optional(string) indexer_service_accounts = optional(list(object({ cluster_name = optional(string) namespace = string service_account = string })), []) reader_service_accounts = optional(list(object({ cluster_name = optional(string) namespace = string service_account = string })), []) })``` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| dashboard\_endpoint | OpenSearch Dashboards host inside the VPC. |
| domain\_arn | Domain ARN. |
| domain\_name | Domain name. |
| enabled | Whether the domain exists. false (enabled = false) creates no AWS resource and every domain, role and policy output is null or empty. |
| endpoint | Private VPC HTTPS endpoint host (no scheme). https://<endpoint> is meant for the sessions pipeline's OpenSearch SearchIndexAdapter (no chart value). |
| indexer\_policy\_json | The indexer's IAM policy, to attach to an existing role (EKS Pod Identity allows one role per ServiceAccount, so a pod that already has a role gets this policy on that role). |
| indexer\_role\_arn | Indexer workload role (Pod Identity). Map it to an OpenSearch role with write permissions on the transcript indices (backend\_roles) using the master user. |
| pod\_identity\_association\_ids | Pod Identity associations created, keyed by role/cluster/namespace/service-account. |
| reader\_policy\_json | The reader's IAM policy, to attach to an existing role. |
| reader\_role\_arn | Read API workload role (Pod Identity). Map it to an OpenSearch role with read permissions on the transcript indices. |
| sessions\_read\_policy\_json | Read-only sessions bucket policy for existing roles (workload\_roles.create = false), or null when sessions\_bucket\_read is unset. |
| url | https://<endpoint>. |
<!-- END_TF_DOCS -->
