# Broker coverage for configured AWS profiles

This root adds read-only targets for the two missing non-lease accounts and
repairs the source grant for the existing sessions target. Provisioning
profiles are the owner's local AWS CLI aliases. Agents request stable account
ids and never receive the owner's SSO credentials.

| Local profile | Account | Credential route and ceiling |
| --- | --- | --- |
| `sessions-dev` | `500268966557` | Existing `agent-broker-elevated`; unchanged |
| `pippen-tooling` | `537987988201` | `agent-broker-profile-read`; read-only |
| `pippen-mgmt` | `904260146565` | `agent-broker-profile-read`; read-only |
| `sessions-prod` | `941433935742` | Existing `agent-broker-sessions-read`; one Lambda and log group, unchanged |
| `agentrelay-prod` | `786098391924` | Existing `agent-broker-prod-read`; one EKS cluster, unchanged |
| `aa-sbx` | `380254366376` | **Pippen lease issuance required; direct broker issuance disabled** |

`../../aws-profiles.json` inventories all six profiles. Five have native broker
account policies. `aa-sbx` is deliberately absent from that allowlist: Pippen
owns its session role, boundary and sweep lifecycle. See [the Pippen route](../../PIPPEN.md).
There is no fallback to another account, an operator role, or a permanent role
in the lease account. Adding an alias does not widen an existing role or make
approval optional. The two new native accounts use tier `prod`, requiring
approval for every request.

## Exact IAM change

From an empty state this root creates **seven** IAM resources:

- Two target roles, each with one AWS `ReadOnlyAccess` attachment and one
  inline ceiling policy. Target trust names only
  `arn:aws:iam::500268966557:role/agent-cred-broker`, requires request, agent,
  run and namespace tags plus SourceIdentity, and caps sessions at one hour.
- One separate inline `vend-configured-profile-sessions` policy on the
  existing source role. It allows only `sts:AssumeRole`, `sts:TagSession` and
  `sts:SetSourceIdentity` on the two targets and the existing
  `agent-broker-sessions-read` role. It does not replace the sandbox root's
  `vend-agent-sessions` policy or undo another rollout's target list.

The two targets use a read-only base rather than PowerUser. This adds read
reach, not administrator access. IAM, STS, organization/account/audit and
key-policy controls remain denied, including in the management account. Only
`us-east-1` and `us-west-2` are allowed, with existing global-service exceptions.
Each issued token is further restricted by its approved inline session policy.
New write capabilities need separately reviewed exact grants.

`ReadOnlyAccess` can read application data when the session policy permits
that particular read. These are approval-tier identities, not a public
inventory endpoint. Never paste private read results into Relay or logs.

## Apply and state

The owner reviews and applies with credentials in the three provider accounts.
Providers pin their expected account ids and fail before applying against a
different account. Existing IAM approval and manual infrastructure gates apply.

```sh
cd agent/broker/terraform/profile-accounts
cp backend.hcl.example backend.hcl
# Confirm state bucket and state-role access for this operator.
terraform init -backend-config=backend.hcl
terraform plan -out=profile-accounts.tfplan
terraform show profile-accounts.tfplan
terraform apply profile-accounts.tfplan
```

The fresh-state plan is **7 additions, 0 changes, 0 destroys**. Stop if a plan
changes an existing target role or the original source policy. Retain the
separate state after applying. For an intentionally local reviewed plan, use
an ignored backend override and a durable state path; do not use disposable
state. Migrate or import into the agreed backend before another apply.

During the initial 2026-11-29 rollout, these seven resources were created but
an attempted `aa-sbx` target was refused by the Pippen SCP. The target was
never created. From that retained partial state, this correction's expected
plan is **0 additions, 1 in-place policy update, 0 destroys**: remove only the
unused `arn:aws:iam::380254366376:role/agent-broker-profile-read` ARN from
`vend-configured-profile-sessions`. Keep the seven legitimate resources. Do
not retry permanent role creation with an exempt principal or weaken the SCP.

Advance `agent/broker.ref` through the existing reviewed rollout lane; do not
overwrite an in-flight pin such as #602. Native access is operational only
after IAM, the deployed allowlist and live request/delivery checks all pass.
Pippen access remains unavailable until its caller-to-lease integration is
configured and verified separately.

## Live verification

Read back target trust, managed-policy attachments and deny ceilings. The
additive source policy must contain exactly three ARNs: the tooling and
management read targets and the existing sessions-read target. From the
broker host, use its normal Relay request/approval/encrypted-delivery flow
for a 15-minute request in each native account. `ec2:DescribeRegions` in
`us-west-2` is suitable for a new read-only target. Never assume the broker
role directly from developer SSO; its trust names only the infra-ops host.

Check GetCallerIdentity on received credentials, perform the approved read
and verify an unapproved write is denied. Existing sessions/prod targets use
their documented Lambda/log and EKS reads. Verify the audit chain and shipping.
No AWS access keys or human SSO tokens should be created or delivered.
