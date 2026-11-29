# Read-only SSO access to the prod EKS cluster

A permission set for reading logs, pods and events in the prod EKS cluster without `AdministratorAccess`. It follows up
#owner-decisions 252485639653715968, where AdministratorAccess was used only because it was the only SSO role available.

## What it grants

| Layer | Grant |
|---|---|
| AWS (permission set inline policy) | `eks:DescribeCluster` on this one cluster's ARN, plus `sts:GetCallerIdentity`. Nothing else. That is enough for `aws eks update-kubeconfig`. |
| Kubernetes (EKS access entry) | `AmazonEKSViewPolicy` in the named `namespaces` only: get/list/watch on workloads, `pods/log` and events there. |

**Not granted:**
- Secrets.
- `exec`, `attach` and `port-forward`.
- Any write.
- Workloads in other namespaces.
- Any Kubernetes group: the entry has none, so it adds no group-based binding of its own.

Effective access is additive. This root grants no writes, but any other RBAC or access-policy grant to the same role
would add to it. The entry having no groups does not prove that nothing else applies.

Sessions last one hour by default.

## How it is wired

1. The permission set and its inline policy live in the IAM Identity Center account.
2. An account assignment gives the permission set to one Identity Store group (preferred) or user, in the cluster's
   account only.
3. Identity Center creates the role `AWSReservedSSO_<name>_<suffix>` in that account. The root reads it back by name
   and refuses unless exactly one matches.
4. EKS gets a STANDARD access entry for that exact role ARN (its `/aws-reserved/sso.amazonaws.com/` path included),
   plus the view policy in the named namespaces. The role is matched in HCL as the literal prefix
   `AWSReservedSSO_<name>_` followed by exactly 16 hex characters. The name is never put into a regex.

Two provider aliases cover the two accounts. `sso` assumes `sso_admin_role_arn` in the Identity Center account, and
`target` assumes `target_admin_role_arn` in the cluster account. They are distinct identities; `allowed_account_ids`
only checks whichever credentials are present. All ids are
private tfvars; see `terraform.tfvars.example` for the shape.

## Running it

This is code only. Nothing has been applied. Applying needs its own owner decision and a CI path with credentials in
both accounts: Identity Center admin in the SSO account, and EKS access-entry admin in the cluster account. Until then,
this root has no CI workflow.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.7 |
| aws | >= 6.0, < 7.0 |

### Providers

| Name | Version |
| ---- | ------- |
| aws.sso | >= 6.0, < 7.0 |
| aws.target | >= 6.0, < 7.0 |

### Resources

| Name | Type |
| ---- | ---- |
| [aws_eks_access_entry.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/eks_access_entry) | resource |
| [aws_eks_access_policy_association.view](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/eks_access_policy_association) | resource |
| [aws_ssoadmin_account_assignment.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ssoadmin_account_assignment) | resource |
| [aws_ssoadmin_permission_set.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ssoadmin_permission_set) | resource |
| [aws_ssoadmin_permission_set_inline_policy.this](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/ssoadmin_permission_set_inline_policy) | resource |
| [aws_iam_roles.sso](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/data-sources/iam_roles) | data source |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| cluster\_name | EKS cluster the permission set may read. | `string` | n/a | yes |
| namespaces | Namespaces whose workloads, pod logs and events the role may read. Named namespaces only (cluster scope would read unrelated workloads). | `list(string)` | n/a | yes |
| principal | Who gets the permission set in the target account: an Identity Store GROUP (preferred) or USER id (private tfvars). | ```object({ type = string id = string })``` | n/a | yes |
| region | Region of the cluster. | `string` | n/a | yes |
| sso\_account\_id | Account that holds the IAM Identity Center instance (private tfvars). | `string` | n/a | yes |
| sso\_admin\_role\_arn | Role in the Identity Center account that this root assumes to manage the permission set and assignment (private tfvars). | `string` | n/a | yes |
| sso\_instance\_arn | IAM Identity Center instance ARN (private tfvars). | `string` | n/a | yes |
| sso\_region | Region of the IAM Identity Center instance. | `string` | n/a | yes |
| target\_account\_id | Account that runs the cluster (private tfvars). | `string` | n/a | yes |
| target\_admin\_role\_arn | Role in the cluster account that this root assumes to manage the EKS access entry (private tfvars). A different identity from sso\_admin\_role\_arn. | `string` | n/a | yes |
| permission\_set\_name | Name of the permission set (and so of its role, AWSReservedSSO\_<name>\_<suffix>). | `string` | `"EksReadOnly"` | no |
| session\_duration | Session length (ISO 8601), PT1H to PT4H (IAM Identity Center's minimum for account permission sets is one hour). Short by default: this is for log and pod reads. | `string` | `"PT1H"` | no |
| tags | Tags for the permission set and access entry. | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| access\_entry\_principal\_arn | The SSO role the cluster's access entry trusts (exact ARN, SSO path included). |
| permission\_set\_arn | The read-only permission set. |
<!-- END_TF_DOCS -->
