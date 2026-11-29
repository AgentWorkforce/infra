# Pippen lease credentials (`aa-sbx`)

`aa-sbx` identifies account `380254366376`; it is a **Pippen lease account**,
not a native broker target. All six local profiles remain in
`aws-profiles.json`, but this account is absent from the AWS broker allowlist.
A direct request is denied before STS and never falls back to another role or
account. `src/pippen.ts` reports the explicit `pippen-lease` route and its
unconfigured caller/lease binding; it does not pretend to issue credentials.

## Why a persistent target is wrong

The live `pippen-sandbox-baseline` SCP requires the existing
`pippen-agent-session-boundary` when creating a role. Adding that boundary
would satisfy only the creation rule. Pippen's sweeper deletes every
non-baseline role and quarantines an account if one remains. A permanent
`agent-broker-profile-read` would therefore be deleted or cause quarantine.

Pippen already owns `/pippen/agent-session`, recreates it per lease, attaches
the required boundary and issues sessions capped to the lease and one hour.
Its trust names its own provisioner; do not change it to trust this broker.
Do not modify the SCP or boundary, use an exempt StackSets principal, rename
an extra role as a baseline role, or add a sweeper exception for this task.

## Existing caller-owned route

After the caller has a legitimate Pippen client identity and active lease,
use the existing CLI from the managed checkout (Node 24 and its dependencies
must be installed):

```sh
cd ~/src/pippen-tools
node bin/pippen.js sandbox status <authenticated-caller-agent>
node bin/pippen.js sandbox exec <authenticated-caller-agent> --duration 900 -- \
  aws sts get-caller-identity
```

The status must identify the caller's own lease and the expected account. If
it names a different account, refuse the `aa-sbx` request rather than changing
the agent id or borrowing another caller's lease. Do not create a lease merely
to probe credentials; acquiring a sandbox is a separately authorized cloud
operation. `sandbox exec` touches the lease and uses a refreshing
`credential_process` profile; it passes no parent AWS credentials to the child.

The internal `sandbox credentials-process` command prints secrets for the AWS
SDK to read. Do not run it in a terminal, log it, or paste its output into
Relay. Any future broker adapter must capture credential bytes privately and
use the existing encrypted delivery flow.

## Broker integration prerequisites

No adapter is activated yet, because the current production contract proves
one caller's identity and permits only **that caller's** lease. Forwarding a
Relay agent name as `agent_id` does not establish authority.

1. A reviewed, short-lived Pippen client identity for each intended caller,
   or an explicitly supported delegation contract binding the broker's
   verified immutable Relay requester to that caller's active lease. The
   broker must not substitute its own lease for other requesters.
2. The actual tooling service instance (or its fixed SSM parameter),
   `PIPPEN_REGION`, and the existing `pippen-sandbox-port-7096` tunnel contract.
   The production transport uses nonce-bound, request-bound IAM proofs with
   exactly one keyless credential source: workload web identity, container
   credentials, or Roles Anywhere. Static keys and saved profiles are refused.
   The dev `PIPPEN_TOKEN` bearer mode is not an activation workaround.
3. Live status proving the exact caller, active lease/session UUID and account
   `380254366376`. Request duration is 900–3600 seconds and cannot exceed the
   remaining lease. Preserve Pippen's session UUID SourceIdentity, boundary,
   cost rules and cleanup ownership.
4. A reviewed broker adapter using existing Relay message verification,
   single-use receipts, audit and encrypted delivery. Bind reply metadata to
   account, caller and lease/session UUID, validate returned expiry and role,
   and never log credentials. An expired lease, mismatched caller/account or
   unavailable transport must deny issuance without native STS fallback.
5. Live encrypted-delivery and expiry/lease-closure checks before reporting
   this sixth profile as operational. Do not close another agent's active
   lease for testing.

The underlying contract is in `AgentWorkforce/pippen-tools`:
`src/cli/ssm-transport.ts`, `src/service/iam-auth.ts`,
`src/cli/exec.ts`, `src/cli/main.ts` (`credentials-process`), and
`src/sandbox/sweeper.ts`. Pippen owns changes to its credential issuer and
lifecycle; this repository owns the broker adapter. No new authentication
scheme or provider credential fallback is introduced here.
