# Account-profile provisioning

This root provisions two approval-tier read-only target roles and one
separate source policy. The broker engine lives in `layered-agents`;
this repository supplies provisioning and operator-controlled configuration.
No live profile inventory or added account grant is packaged here.

## Private configuration

Supply both required JSON paths explicitly:

- `profile_inventory_path`: profile alias → exact AWS account id.
  `../../aws-profiles.example.json` contains fake values only.
- `allowlist_path`: the operator's runtime broker policy, including reviewed
  extra account entries. This root does not extend the committed legacy
  allowlist. Its runtime policy must agree with the roles being provisioned.

`broker_profile`, `tooling_profile`, `management_profile` and `sessions_profile`
select keys from that private inventory. The first three also select the
operator's local provisioning credentials. Runtime agent sessions use the
broker role, never those human credentials. There are no ambient account
fallbacks. Providers check their expected account ids before applying.

Keep these files and the real `.tfvars` file outside the checkout, mode 0600.
For example, an operator may use a private directory under
`~/.local/state/agent-cred-broker/`. Start from `terraform.tfvars.example`,
replace every example path/alias locally, and pass it with `-var-file`.
Do not put tokens, access keys or passwords in these configuration files.
Operator account/role identifiers and private plan/state artifacts also stay
out of commits, tests, issue comments and public logs.

The mock policy is `tests/fixtures/allowlist.json`; its accounts are synthetic.
Production plans must use the operator's private files, not that fixture.

## IAM scope and ownership

From empty state, this root creates **7 resources**: two roles, two
`ReadOnlyAccess` attachments, two deny ceilings and one source-role inline
policy. It retains stable resource addresses for already provisioned roles.
The source policy contains exactly three reviewed target ARNs: the two new
read targets and an existing jobs/session read target. The original sandbox
root continues to own its five original targets and its separate policy.
Do not fold these added accounts into that root by iterating the allowlist.

Each target trusts only the source broker role, requires request/run/namespace/
agent tags and SourceIdentity, and caps sessions at one hour. IAM, STS,
organization/account/audit and key-policy controls stay denied. Access is
bounded by the read-only identity policy, deny ceiling, approved request policy
and the two allowed regions. `ReadOnlyAccess` can read application data if the
approved request policy permits that exact read; this is not public metadata
access. New write capabilities require separately reviewed grants.

Pippen lease accounts are deliberately excluded from persistent target
creation and native brokerage; [their lease route](../../PIPPEN.md) needs its
own authenticated caller binding. Do not alter an SCP or boundary, use an
exempt principal, or add a sweeper exception to force role creation.

## Backend prerequisite

The existing sandbox-state role is scoped to its existing state objects.
It is **not** a working backend identity for this root's separate key.
`backend.hcl.example`, `backend-trust.example.json` and
`backend-policy.example.json` are fake templates, not applied access grants.
An authorized owner must separately approve the exact backend principal,
caller trust, bucket policy and state/lock-object permissions before init or
migration. The caller also needs permission to assume that backend role.

The template grants state Get/Put, lock Get/Put/Delete, and ListBucket only
for this root's exact state and workspace-list prefixes. It does not grant
DeleteObject on state, broad bucket access or non-default workspace writes.
Match those strings to the backend configuration. A KMS-encrypted bucket also
needs a separately reviewed exact-key grant and key-policy access; none is
implied here. See [HashiCorp's backend permissions](https://developer.hashicorp.com/terraform/language/backend/s3#permissions-required).

Do not migrate or reinitialize an existing durable local state merely to test
this example. Retain the existing state and its override until the backend
identity and migration are explicitly approved. State loss would cause a later
plan to propose duplicate resources.

## Review and apply

The owner reviews the exact saved plan with existing IAM/manual-apply gates:

```sh
cd agent/broker/terraform/profile-accounts
# Use an approved backend config only when creating/migrating that backend.
terraform init -backend-config=/operator/private/profile-accounts.backend.hcl
terraform plan -var-file=/operator/private/profile-accounts.tfvars.json \
  -out=profile-accounts.tfplan
terraform show profile-accounts.tfplan
terraform apply profile-accounts.tfplan
```

A fresh installation expects 7 additions and no replacement/deletion. An
existing installation using the retained state should show no resource
changes for this configuration-only refactor. Stop if another root's policy,
an existing target, a Pippen role or a guardrail would change. The earlier
partial rollout's unused lease-account ARN was removed separately; it must
not reappear in private configuration.

Then use the reviewed broker rollout lane and verify real encrypted issuance,
expected account/role, the approved read, rejected write, expiry and audit
shipping. Do not call a configured route operational before those checks pass.
Approval checks protect Relay requesters from each other; the host and its
privileged operators remain trusted as described in `../../DESIGN.md`.
