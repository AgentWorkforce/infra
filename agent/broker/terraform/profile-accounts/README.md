# Broker coverage for configured AWS profiles

This root adds the three accounts missing from the broker and repairs the
broker's source grant for the existing sessions target. Provisioning profiles
are only the owner's local AWS CLI aliases. Agents request stable account
ids and never receive the owner's SSO credentials.

| Local profile | Account | Broker target and ceiling |
| --- | --- | --- |
| `sessions-dev` | `500268966557` | Existing `agent-broker-elevated`; unchanged |
| `pippen-tooling` | `537987988201` | New `agent-broker-profile-read`; read-only |
| `pippen-mgmt` | `904260146565` | New `agent-broker-profile-read`; read-only |
| `sessions-prod` | `941433935742` | Existing `agent-broker-sessions-read`; one Lambda and log group, unchanged |
| `agentrelay-prod` | `786098391924` | Existing `agent-broker-prod-read`; one EKS cluster, unchanged |
| `aa-sbx` | `380254366376` | New `agent-broker-profile-read`; read-only |

`../../aws-profiles.json` pins that mapping. The allowlist contains every
account. Adding an alias does not widen an existing role or make approval
optional. The new accounts deliberately use tier `prod`, including `aa-sbx`:
the broker's existing automatic sandbox grant belongs to a different account.

## Exact change

Ten new IAM resources, with nothing replaced or destroyed:

- Three target roles, each with one AWS `ReadOnlyAccess` attachment and one
  inline ceiling policy. Target trust names only
  `arn:aws:iam::500268966557:role/agent-cred-broker`, requires request, agent,
  run and namespace tags plus SourceIdentity, and caps sessions at one hour.
- One separate inline `vend-configured-profile-sessions` policy on the
  **existing** source role. It allows only `sts:AssumeRole`, `sts:TagSession`
  and `sts:SetSourceIdentity` on the three new targets and the existing
  `agent-broker-sessions-read` role. It does not replace the sandbox root's
  `vend-agent-sessions` policy or undo another rollout's target list.

The three new roles are deliberately **not** PowerUser roles. They reuse the
existing target-role trust and deny ceiling with a read-only base. This adds
read access to these accounts to the host's reach; it does not grant it
administrator access. IAM, STS, organization/account/audit and key-policy
controls remain denied, including in the management account. Only
`us-east-1` and `us-west-2` are allowed, with the existing global-service
exceptions. Each issued token is further restricted by its approved inline
session policy. New write capabilities need separately reviewed exact grants.

`ReadOnlyAccess` can read application data when the session policy permits
that particular read. These are approval-tier identities, not a public
inventory endpoint. Never paste private read results into Relay or logs.

## Apply

The owner reviews and applies the plan with credentials in all four provider
accounts. Providers pin their expected account ids and fail before applying
against a different account. This is an IAM change; the existing approval
and manual infrastructure gates apply. No CI or unreviewed automatic apply.

```sh
cd agent/broker/terraform/profile-accounts
cp backend.hcl.example backend.hcl
# Confirm the state bucket and state-role access for this operator.
terraform init -backend-config=backend.hcl
terraform plan -out=profile-accounts.tfplan
terraform show profile-accounts.tfplan
terraform apply profile-accounts.tfplan
```

The expected plan is **10 additions, 0 changes, 0 destroys**. Stop if the plan
changes any existing target role or the original source policy. The state
holds IAM metadata only; keep it in its separate backend key and retain the
state after apply. For an intentionally local reviewed plan, use an ignored
backend override and a durable local state path; do not apply with disposable
state. Move or import it into the agreed remote state before another apply.

Then advance `agent/broker.ref` through the existing reviewed rollout lane.
Do not overwrite a pending pin such as #602. Until both IAM and the new
allowlist are deployed, the added accounts are **prepared**, not operational.

## Live verification

Read back the roles, managed-policy attachments and inline deny ceilings.
Verify the source policy contains exactly the four target ARNs. From the
broker host, use its normal Relay request/approval/encrypted-delivery flow
for a 15-minute request in each account. In a new read-only account,
`ec2:DescribeRegions` in `us-west-2` is a suitable metadata read. Do not use
the broker role directly from a developer SSO session: its trust names only
the infra-ops host role.

Check GetCallerIdentity on the received credentials for the expected account
and broker role, perform the approved read, and verify an unapproved write is
denied. For the existing sessions/prod roles, use their existing documented
Lambda/log and EKS reads; the new profile coverage does not broaden those
roles. Verify the broker audit hash chain and CloudWatch shipping. No AWS
access keys or human SSO tokens should be created or delivered.
