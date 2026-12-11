# Infra-ops access to organization environments

This is operator provisioning for the existing `layered-infra-ops` lead, not a
customer installation or a change to the credential broker. Khaliq requested
access to all AWS environments on December 7, 2026. The checked-in inventory pins
the 12 ACTIVE organization accounts observed that day. Six SUSPENDED accounts are
excluded. Future accounts require an explicit inventory update and review.

The lead already assumes its platform-owned administrator role in sessions-dev
from EC2 metadata. Agentrelay-prod already has a trusted `layered-infra-ops` role;
reuse it without importing or replacing its existing trust. The other ten accounts
need a target role. Nine use AdministratorAccess for environment operations;
the organization-management account (`pippen-mgmt`) uses ReadOnlyAccess. Access to
all environments does not itself request organization-governance administration.
This capability does not change the
lead's approval requirements for deployments, IAM, secrets or production actions.

Each new role trusts the exact existing infra-ops administrator role using an
account-root principal plus `StringEquals` on `aws:PrincipalArn`. It does not trust
the EC2 host directly, a wildcard, all account principals, or another agent. STS
sessions last at most one hour. Existing host boundary, broker allowlist and
session/model identity remain unchanged. No SSO or static credentials go onto the
agent host.

## Human infrastructure apply

The layered-agents instructions require a human to apply infrastructure. The
following produces a reviewable per-account plan; it performs no IAM writes.

```sh
python3 agent/operator-aws-access/profiles.py tfvars --output-dir /path/to/private-plans
terraform -chdir=agent/operator-aws-access/terraform init
```

For each generated file, select an authenticated HUMAN AWS profile for that exact
target account. Use a separate persistent Terraform state per account. For example:

```sh
AWS_PROFILE=sessions-prod terraform -chdir=agent/operator-aws-access/terraform plan \
  -state=/path/to/private-plans/sessions-prod.tfstate \
  -var-file=/path/to/private-plans/sessions-prod.tfvars.json \
  -out=/path/to/private-plans/sessions-prod.tfplan
AWS_PROFILE=sessions-prod terraform -chdir=agent/operator-aws-access/terraform apply \
  -state=/path/to/private-plans/sessions-prod.tfstate \
  /path/to/private-plans/sessions-prod.tfplan
```

Review that the plan contains only one new `layered-infra-ops` role and its
explicit manifest permission set: ReadOnlyAccess for management, AdministratorAccess
for the other nine new environment roles.

The Sandbox OU's `pippen-sandbox-baseline` SCP refuses any role created without the
account-local `pippen-agent-session-boundary` permissions boundary. The inventory
names that boundary for the two Sandbox OU accounts (`sandbox-aa-manual` and
`sandbox-automation-resources`), and the module attaches it there. In those accounts
infra-ops' AdministratorAccess is therefore capped by the sandbox boundary (workload
services, and role management only for boundary-carrying roles), as the sandbox
design intends. Check that the plan shows that boundary ARN for those two accounts
and no boundary elsewhere. Do not loosen the SCP to avoid it. `allowed_account_ids` refuses the wrong account.
If that role already exists, stop and inspect its ownership and trust; do not
import, replace it or widen its trust automatically. Do not apply this module to
sessions-dev or agentrelay-prod. The former's administrator role belongs to
layered-agents; the latter is already provisioned separately.

Store plans and state privately with normal infrastructure state protections.
After applying all ten plans, record the exact reviewed source and per-account
plan/apply result on the operator handoff. Account IDs, identity documents and
credentials must not be pasted into Relay messages.

## Activate and prove on the existing infra-ops host

Copy this directory to the existing host through the approved operator path.
Run as `agent`, with its usual metadata-based default profile, after the human
applies. There is no lead or shared Core restart.

```sh
python3 profiles.py verify
python3 profiles.py install
```

`verify` builds a temporary config and checks STS identity for default and all 12
named profiles. It strips ambient static/web/container credentials and custom STS
endpoints, requires the exact source account AND administrator role, then requires
the exact account AND target role for every destination. It emits profile labels
and boolean verdicts only, never credentials or AWS stderr. A failure prevents
installation and must not be reported as complete access.

`install` repeats that proof under a lock shared with setup-lane.sh before replacing the managed block in
`~/.aws/config.local` and current `~/.aws/config`. It preserves existing default,
instance and legacy numeric profiles, rejects unmanaged name collisions and
concurrent edits, refuses symlinks, and retains private `.before-org-access`
backups. If the second config replacement fails, it restores both originals.
Existing backups require operator review before a repeat installation. Install
the reviewed setup-lane.sh before profile activation so both writers share this
lock; keep other manual AWS config editors closed during activation.
The existing setup-lane script appends config.local on future runs, so named
profiles survive setup without an instance replacement or credential copy.

The source alias uses instance metadata; other profiles assume their pinned target
role through default. Example: `aws sts get-caller-identity --profile sessions-prod`.
After activation, run a fresh `verify` and ask the incumbent lead to confirm it can
use the named profiles. Preserve its current session and model throughout.

If verification fails before installation, config is unchanged and no backup is
created: fix the missing access and rerun verification. If configuration activation
fails after backups exist, the installer attempts to restore both originals;
inspect its result, restore the saved files as `agent` if needed, and rerun the
old two-account identity checks. Do not automatically
destroy roles or revoke existing access; IAM rollback needs the infrastructure
owner's explicit instruction. The Terraform role has `prevent_destroy`.

## Local validation

```sh
python3 -m unittest discover -s agent/operator-aws-access -p 'test_*.py'
terraform -chdir=agent/operator-aws-access/terraform fmt -check -recursive
terraform -chdir=agent/operator-aws-access/terraform validate
terraform -chdir=agent/operator-aws-access/terraform test
```

Terraform tests use a mock provider and do not contact AWS or write IAM. The
Python tests cover identity and credential isolation, profile collisions,
inventory duplication, preserved config, private writes and symlink rejection.
On the SF mini, run Terraform initialization/testing through `aw-heavy`.
