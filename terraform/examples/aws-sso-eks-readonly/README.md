# Read-only SSO access to the prod EKS cluster

A permission set for reading logs, pods and events in the prod EKS cluster without `AdministratorAccess`. It follows up
#owner-decisions 252485639653715968, where AdministratorAccess was used only because it was the only SSO role available.

## What it grants

| Layer | Grant |
|---|---|
| AWS (permission set inline policy) | `eks:Describe*`, `eks:List*`, `sts:GetCallerIdentity`. Nothing else. That is enough for `aws eks update-kubeconfig`. |
| Kubernetes (EKS access entry) | `AmazonEKSViewPolicy`, cluster scope: the Kubernetes `view` role, which allows get/list/watch on workloads, `pods/log` and events. |

**Not granted:**
- Secrets.
- `exec`, `attach` and `port-forward`.
- Any write.
- Any Kubernetes group: the entry has none, so no other RBAC binding can widen it.

Sessions last one hour by default.

## How it is wired

1. The permission set and its inline policy live in the IAM Identity Center account.
2. An account assignment gives the permission set to one Identity Store group (preferred) or user, in the cluster's
   account only.
3. Identity Center creates the role `AWSReservedSSO_<name>_<suffix>` in that account. The root reads it back by name
   and refuses unless exactly one matches.
4. EKS gets an access entry for that role ARN with its `/aws-reserved/sso.amazonaws.com/` path removed, as EKS
   expects for SSO roles, plus the view policy.

Two provider aliases cover the two accounts: `sso` for Identity Center and `target` for the cluster. All ids are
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
| principal | Who gets the permission set in the target account: an Identity Store GROUP (preferred) or USER id (private tfvars). | ```object({ type = string id = string })``` | n/a | yes |
| region | Region of the cluster. | `string` | n/a | yes |
| sso\_account\_id | Account that holds the IAM Identity Center instance (private tfvars). | `string` | n/a | yes |
| sso\_instance\_arn | IAM Identity Center instance ARN (private tfvars). | `string` | n/a | yes |
| sso\_region | Region of the IAM Identity Center instance. | `string` | n/a | yes |
| target\_account\_id | Account that runs the cluster (private tfvars). | `string` | n/a | yes |
| permission\_set\_name | Name of the permission set (and so of its role, AWSReservedSSO\_<name>\_<suffix>). | `string` | `"EksReadOnly"` | no |
| session\_duration | Session length (ISO 8601). Short by default: this is for log and pod reads. | `string` | `"PT1H"` | no |
| tags | Tags for the permission set and access entry. | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| access\_entry\_principal\_arn | The SSO role the cluster's access entry trusts (path removed). |
| permission\_set\_arn | The read-only permission set. |
<!-- END_TF_DOCS -->
