# function_environment

Renders the hosted session-pipeline function's environment for [`aws-hosted-session-pipeline`](..): the supplied
variables, plus `SEARCH_INDEX_SKIP_CURRENT_ENABLED = "true"` only while skipCurrent is on. No provider and no
resources, so its tests check the rendering directly on Terraform and OpenTofu.

<!-- BEGIN_TF_DOCS -->
### Requirements

| Name | Version |
| ---- | ------- |
| terraform | >= 1.9 |

### Inputs

| Name | Description | Type | Default | Required |
| ---- | ----------- | ---- | ------- | :------: |
| skip\_current\_enabled | Add SEARCH\_INDEX\_SKIP\_CURRENT\_ENABLED = "true" to the environment. | `bool` | `false` | no |
| variables | The function's environment variables, as supplied (private). Must not carry the skipCurrent key; skip\_current\_enabled sets it. | `map(string)` | `{}` | no |

### Outputs

| Name | Description |
| ---- | ----------- |
| skip\_current | Whether the rendered environment turns skipCurrent on (read from the rendered map, not the input). |
| variable\_count | How many variables the rendered environment has. |
| variables | The rendered environment (sensitive). |
<!-- END_TF_DOCS -->
