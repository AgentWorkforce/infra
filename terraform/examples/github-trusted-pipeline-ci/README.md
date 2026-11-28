# Trusted pipeline flow environment

This root manages the GitHub environment used by the relayhistory-pipeline coordinator. The launcher at `3f9c6312` runs on `blacksmith-16vcpu-ubuntu-2404` and checks out the candidate separately from its trusted gate. The environment reviewer must inspect the exact candidate before releasing credentials to its tests. [Launcher](https://github.com/AgentWorkforce/relayhistory-pipeline/blob/3f9c6312/.github/workflows/trusted-pipeline-flow.yml)

Set the designated reviewer's numeric GitHub user ID in private inputs. The reviewer needs repository read access and must be different from the dispatcher. The environment allows only the main branch and disables administrator bypass. Check for existing environment rules and bindings before adoption, including any unmanaged branch or tag patterns.

Under a separate provisioning decision, use a private encrypted and locked S3 backend. First plan the environment and branch rule with bindings omitted. After the environment exists, its custodian can seal both secret values with that environment's GitHub Actions public key. Supply the ciphertexts, matching key ID and sandbox workspace in private inputs for a separately reviewed plan. Retain those inputs on subsequent runs; omitting bindings after creation proposes their removal.

The GitHub token is for the launcher's approved snapshot push and workflow dispatch and remains subject to main branch protection. The Blaxel credential must be scoped to the sandbox workspace. This root consumes existing credentials. Runner selection, workflow dispatch and landing CI belong to Pipeline.

The Infra workflow `trusted-pipeline-provision.yml` is manual-only and accepts plans on main. It needs separately configured Infra environments `trusted-pipeline-provision-plan` and `trusted-pipeline-provision` with main-only branch rules. Apply requires independent review by khaliqgant and admin bypass disabled. Configure the shared private state and plan-store settings (`AWS_REGION`, `STATE_BUCKET`, `STATE_KEY`, `STATE_KMS_KEY_ARN`, `TFVARS_PARAMETER`) in each environment, with a dedicated state key, private KMS-encrypted storage, OIDC plan/apply roles, and a protected `TARGET_REPOSITORY_TOKEN` scoped to the target repository. Plan needs metadata, environment, secret-name and variable read access; apply additionally needs writes to the target environment and bindings. These are operator prerequisites.

For an authorized provisioning run, plan the `environment` phase using only the private reviewer input. Review the saved plan, then submit its run-attempt ID and SHA-256 to the apply mode for the same phase and commit. After obtaining the new environment public key, stage the sealed bindings and repeat the plan/review/apply sequence for `bindings`. Both phases refuse adoption and unrelated changes. Existing target names require separate reconciliation. The binding phase verifies live protections and the key ID before plan and apply. A successful bind should be followed by independent readback of the environment rules and binding names before releasing the trusted launcher.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.7 |
| github | ~> 6.13 |

### Providers

| Name | Version |
| ---- | ------- |
| github | ~> 6.13 |

### Resources

| Name | Type |
| ---- | ---- |
| [github_actions_environment_secret.launcher](https://registry.terraform.io/providers/integrations/github/latest/docs/resources/actions_environment_secret) | resource |
| [github_actions_environment_variable.workspace](https://registry.terraform.io/providers/integrations/github/latest/docs/resources/actions_environment_variable) | resource |
| [github_repository_environment.trusted](https://registry.terraform.io/providers/integrations/github/latest/docs/resources/repository_environment) | resource |
| [github_repository_environment_deployment_policy.main](https://registry.terraform.io/providers/integrations/github/latest/docs/resources/repository_environment_deployment_policy) | resource |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| reviewer\_id | Numeric GitHub user ID of the designated trusted-candidate reviewer. | `number` | n/a | yes |
| bindings | Private sandbox workspace and sealed secrets. Omit for initial environment setup; supply after obtaining its public key. | ```object({ workspace = string key_id = string encrypted_github_token = string encrypted_bl_api_key = string })``` | `null` | no |
<!-- END_TF_DOCS -->