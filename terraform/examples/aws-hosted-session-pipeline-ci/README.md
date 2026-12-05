# examples/aws-hosted-session-pipeline-ci

One-time bootstrap for [`.github/workflows/hosted-session-pipeline.yml`](../../../.github/workflows/hosted-session-pipeline.yml),
which plans and applies [`aws-hosted-session-pipeline`](../aws-hosted-session-pipeline). It creates the GitHub
OIDC trust, the state bucket and its KMS key, the private tfvars SecureString, and two roles:

| Role | Trusted subject | Can |
|---|---|---|
| plan | `repo:AgentWorkforce@252050005/infra@1330523622:environment:hosted-session-pipeline-plan` | read the pipeline resources, state and tfvars; take the lock; write the plan store once. Denied: state writes, secret values |
| apply | `repo:AgentWorkforce@252050005/infra@1330523622:environment:hosted-session-pipeline` | the same reads, plus changes to the same named resources and state writes. Denied: every delete, secret values |
| bootstrap-plan | `repo:AgentWorkforce@252050005/infra@1330523622:environment:hosted-session-pipeline-bootstrap-plan` | plan **this** root from CI: read what it manages, take its lock, write its plan store once. Denied: state writes, every policy write, any change to the bootstrap roles, secret values |
| bootstrap | `repo:AgentWorkforce@252050005/infra@1330523622:environment:hosted-session-pipeline-bootstrap` | apply an approved saved plan of this root: the same reads, its own state, and `iam:PutRolePolicy` on the plan and apply roles only. Denied: any change to the bootstrap roles, any other IAM write, secret values |

The subjects carry GitHub's immutable owner and repository ids. Check them before any apply with
`gh api repos/AgentWorkforce/infra/actions/oidc/customization/sub`: `sub_claim_prefix` must equal
`repo:<github_subject_repository>`. The first hand run trusted the plain `repo:AgentWorkforce/infra` form, so no
CI role could be assumed (plan run 46306020361). `policy_diff_gate.py` refuses trust changes by design, so
correcting the live roles needs its own owner decision; this change alone doesn't touch them.

Both are scoped by name to what the hosted root manages: `<name_prefix>-session-*` queues, rules and alarms; the
pipeline function's policy and its event source mappings; the pipeline role; the secret's metadata; and the
transcripts bucket's policy and notification and key policy.

## Indexer mapping scope

For a separately approved cap change or rollback, set `apply_scope = "indexer-mapping"` and supply
`indexer_mapping_uuid` from the privately verified session-events mapping. In adoption mode the apply role
can write its Terraform state. Indexer mapping mode adds only `lambda:UpdateEventSourceMapping` for the
one mapping. Verify that its UUID matches the adopted mapping and that the
mapping already targets the intended function. The function condition applies
when AWS supplies that context key. The AWS provider omits `FunctionName` from
cap-only updates. Terraform's exact saved-plan gate limits the update to the
cap field. [AWS Lambda IAM actions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_awslambda.html) and
[AWS provider update implementation](https://github.com/hashicorp/terraform-provider-aws/blob/v6.73.0/internal/service/lambda/event_source_mapping.go).

After the transition is approved, the protected bootstrap gate can add the single
`UpdateIndexerMapping` statement to the apply role using its privately calculated digest. Keep the existing
shared state-write, lock, deny, and read statements. Verify that the saved policy plan contains only that
addition. The reverse policy transition returns to adoption scope and clears
the private mapping pin once the change and rollback window are complete. The
saved plan for that transition removes the same statement. State adoption,
writer transfer, and production workflow approval are separate prerequisites.

## Run once (#owner-decisions 252479780496695296 and 252481389935652864: one hand run, by infra-expert)

The only change to this root outside CI. It creates the bootstrap role along with everything else, so every later
change has a CI path.

```sh
printf 'terraform {\n  backend "local" {}\n}\n' > backend_override.tf   # local state for the hand run only; never commit it
terraform init && terraform plan -var-file=private.tfvars -out=bootstrap.tfplan   # layered-infra-ops reviews this plan
terraform apply bootstrap.tfplan                                                                 # local state
rm -f backend_override.tf && terraform init -migrate-state -backend-config=bucket=<state bucket> -backend-config=key=hosted/ci-bootstrap.tfstate \
  -backend-config=region=<region> -backend-config=encrypt=true -backend-config=kms_key_id=<STATE_KMS_KEY_ARN> \
  -backend-config=use_lockfile=true
terraform output -json github_environment_variables     # hosted-session-pipeline-plan and hosted-session-pipeline
terraform output -json bootstrap_environment_variables  # both hosted-session-pipeline-bootstrap* environments
```

Then, once:

- **GitHub environments:**
  - `hosted-session-pipeline-plan`: branch `main`, with `PLAN_ROLE_ARN`.
  - `hosted-session-pipeline`: branch `main`, required reviewers, with `APPLY_ROLE_ARN`.
  - `hosted-session-pipeline-bootstrap-plan`: branch `main`, with `BOOTSTRAP_PLAN_ROLE_ARN`.
  - `hosted-session-pipeline-bootstrap`: branch `main`, required reviewer Khaliq, with `BOOTSTRAP_ROLE_ARN`.
  - Each gets its output's variables. The bootstrap environments also use
    `GATE_ALLOW` for reviewed policy changes. The pipeline workflow pins its
    gate by operation in code. Leave the pipeline environment's `GATE_ALLOW`
    empty for adoption.
- **Private inputs, as SecureStrings with the state key:**
  - the hosted root's tfvars JSON to the `TFVARS_PARAMETER` of the first two environments;
  - this root's own `private.tfvars`, as JSON, to `/<name>/bootstrap-tfvars`.

## Changing this root later (CI only)

`.github/workflows/hosted-session-pipeline-bootstrap.yml` runs `scripts/hosted/session-pipeline-ci.sh` with
`CI_TARGET=bootstrap`. It is the same plan, write-once plan store and apply-the-exact-plan flow as the hosted root, with
`gate/policy_diff_gate.py` as the gate. The manifest records the target, and an apply refuses a plan from the
other workflow or target. Before any AWS credentials are assumed, each job runs `session-pipeline-ci.sh
check-environment plan|apply` as its own step. It requires custom deployment branches with `main` as the only branch,
and, for apply, the pinned `CI_REQUIRED_REVIEWER` as a required reviewer. Anything else stops before STS.

- **What passes:** a plan whose only changes are named statements added to (`+`) or removed from (`-`) the plan
  or apply role's inline policy. Each statement is pinned by its digest.
- **What is refused:** every other create, update, replace or delete, including the trust policy, the bootstrap
  role's own policy, the bucket, the key and the parameters.

```sh
GATE_ALLOW='aws_iam_role_policy.ci["apply"]:+<Sid>@<sha256>'
python3 gate/policy_diff_gate.py --digest < statement.json   # sha256 of one statement (compact JSON, sorted keys)
```

Only `aws_iam_role_policy.ci["plan"]` and `aws_iam_role_policy.ci["apply"]` may be named in `GATE_ALLOW`; the gate
rejects any other address. The bootstrap roles cannot widen themselves or each other. An explicit deny covers every IAM
change to both. A change to their own policies therefore cannot be applied by this workflow and needs a new owner
decision.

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
| [aws_iam_openid_connect_provider.github](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_openid_connect_provider) | resource |
| [aws_iam_role.bootstrap](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role.ci](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role) | resource |
| [aws_iam_role_policy.bootstrap](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_iam_role_policy.ci](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/iam_role_policy) | resource |
| [aws_kms_alias.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_alias) | resource |
| [aws_kms_key.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/kms_key) | resource |
| [aws_s3_bucket.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket) | resource |
| [aws_s3_bucket_lifecycle_configuration.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_lifecycle_configuration) | resource |
| [aws_s3_bucket_ownership_controls.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_ownership_controls) | resource |
| [aws_s3_bucket_policy.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_policy) | resource |
| [aws_s3_bucket_public_access_block.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_public_access_block) | resource |
| [aws_s3_bucket_server_side_encryption_configuration.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_server_side_encryption_configuration) | resource |
| [aws_s3_bucket_versioning.state](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/s3_bucket_versioning) | resource |
| [aws_ssm_parameter.bootstrap_tfvars](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ssm_parameter) | resource |
| [aws_ssm_parameter.tfvars](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ssm_parameter) | resource |
| [aws_iam_policy_document.trust](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_policy_document) | data source |
| [aws_partition.current](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/partition) | data source |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| account\_id | The hosted sessions account. | `string` | n/a | yes |
| pipeline | What the hosted root manages, so both roles are scoped to it and nothing else. | ```object({ name_prefix = string # 96bulls-<stage> function_name = string role_name = string bucket_name = string kms_key_arn = string secret_name = string # 96bulls/<stage>/session-pipeline log_group_names = optional(list(string), []) })``` | n/a | yes |
| region | The hosted sessions region. | `string` | n/a | yes |
| apply\_environment | GitHub environment of the apply job (protected: required reviewers, main only). | `string` | `"hosted-session-pipeline"` | no |
| apply\_scope | Apply role scope. adoption (default) writes state only. indexer-mapping adds one exact event source mapping update. full allows later reviewed writes across the hosted root. | `string` | `"adoption"` | no |
| bootstrap\_environment | GitHub environment of the bootstrap-root workflow's apply job (hosted-session-pipeline-bootstrap.yml). Protected: required reviewer Khaliq, main only. Its role may edit only the plan and apply roles' inline policies. | `string` | `"hosted-session-pipeline-bootstrap"` | no |
| bootstrap\_plan\_environment | GitHub environment of the bootstrap-root workflow's plan job (main only). Its role reads and plans; it never writes state or a policy. | `string` | `"hosted-session-pipeline-bootstrap-plan"` | no |
| bootstrap\_state\_key | State key of this bootstrap root in the state bucket (migrated there after the one hand-run apply). | `string` | `"hosted/ci-bootstrap.tfstate"` | no |
| create\_oidc\_provider | Create the GitHub OIDC provider. false when the account already has one. | `bool` | `true` | no |
| github\_subject\_repository | Owner and repository exactly as GitHub's OIDC subject carries them. A repository with immutable subjects uses owner@ownerID/repo@repoID: sub\_claim\_prefix from `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`, without repo:. The ids are public. | `string` | `"AgentWorkforce@252050005/infra@1330523622"` | no |
| indexer\_mapping\_uuid | Exact session-events event source mapping UUID. Supply from the reviewed private binding when using indexer-mapping scope. | `string` | `null` | no |
| name | Prefix for the CI resources (roles, state bucket, key alias, parameter). | `string` | `"hosted-session-pipeline-ci"` | no |
| plan\_environment | GitHub environment of the plan job (its OIDC subject). | `string` | `"hosted-session-pipeline-plan"` | no |
| state\_key | Object key of the hosted root's state. | `string` | `"hosted/session-pipeline.tfstate"` | no |
| tags | Tags on the CI resources. | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| apply\_role\_arn | APPLY\_ROLE\_ARN for the hosted-session-pipeline environment. |
| bootstrap\_environment\_variables | Variables for both bootstrap GitHub environments (set them there; never commit them), plus the role ARN of each and GATE\_ALLOW. |
| bootstrap\_plan\_role\_arn | BOOTSTRAP\_PLAN\_ROLE\_ARN for the hosted-session-pipeline-bootstrap-plan environment (plan job). |
| bootstrap\_role\_arn | BOOTSTRAP\_ROLE\_ARN for the hosted-session-pipeline-bootstrap environment (apply job). |
| github\_environment\_variables | Shared variables for both GitHub environments (set them there; never commit them). |
| plan\_role\_arn | PLAN\_ROLE\_ARN for the hosted-session-pipeline-plan environment. |
<!-- END_TF_DOCS -->
