# AWS credential broker (layered-infra-ops)

Status (2026-11-15):
- **The AWS side is live**, applied with Khaliq's SSO on his go-ahead:
  `agent-cred-broker` (500268966557), `agent-broker-sandbox-scoped`
  (805532413586), and the bootstrap role and state bucket
  (`terraform/bootstrap-sandbox`).
- The infra-ops host boundary and host role allow
  `sts:AssumeRole` on `agent-cred-broker` (layered-agents#43, `credentialBroker`).
- **The program ships to the host** (see [Running it](#running-it-after-the-roles-exist)):
  `setup-lane.sh` installs `agent/broker` at the commit pinned in
  `agent/broker.ref`. The lead runs it per `lead-prompt.md`, taking the
  requester from the Relay header and roster (interim, until the Relay
  listener in open question 1).
- **Delivery still needs 1Password** (open question 4). A `file` delivery
  is readable only by `credbroker` on the broker's host.

**Internal only.** This is AgentWorkforce's own tooling for its agents, kept
in layered-infra-ops' lane (`agent/`), not part of the self-hosted product: no
chart, Terraform module under `terraform/` or install guide uses it, and a
self-hosted customer has no reason to deploy it.

## Trusted host and operator boundary

The approval flow authorizes verified Relay requesters. It is not an IAM proof
that a human approved each STS session, and it does not defend against a
malicious administrator of the broker host. The host role can assume the
broker master role; a privileged host operator can invoke that role directly
without running the policy engine. Root-owned code, policy and custody files
protect normal unprivileged requesters, not root itself.

IAM target trust checks the source role, tags and SourceIdentity. Those fields
are supplied by that source caller; they are not cryptographic evidence of a
Relay message or approval. Under the normal verified engine path, receipts
and the broker audit bind them to the requester and decision. The role's
identity/ceiling/session policies still bound the issued credential, but an
operator able to administer IAM is part of the trusted control plane.

Likewise, the local hash chain detects edits when checked against an intact
history; it is not protection against root rewriting the local log and its
hashes. Remote audit shipping and CloudTrail provide independent records of
cloud calls, not independent proof that the application approval flow ran.
Do not describe these controls as preventing a hostile host administrator
from issuing sessions. Strengthening that boundary needs a separate issuer
and authorization design; no new IAM approval enforcement is implied here.

## Why

Agents on linuyc reach AWS through interactive SSO, which needs a human at a
browser and gives each agent the human's whole SSO role. The broker replaces
that with credentials that last 15 to 60 minutes, are scoped to one request
and name the agent that asked:

- **One long-lived identity.** Only the broker (layered-infra-ops) holds
  a standing role, `agent-cred-broker`. Agents hold nothing between requests.
- **Scoped to the request.** Every session gets an inline session policy
  built from the request. STS intersects it with the target role's own
  policy, so the session can do no more than either allows.
- **Traceable.** RoleSessionName and SourceIdentity are both the agent's
  name. Session tags carry `broker-request-id`, `agent-run` (the run tag),
  `agent-ns` (the run's namespace) and `agent`. Every CloudTrail event names
  the agent and the request, and the
  broker's audit log maps the request to the Relay message it came from.

## Flow

```
agent ──Relay DM──▶ layered-infra-ops (broker)
   {account, purpose, actions, durationMinutes, runTag, scope?, resources?, regions?, delivery}
                      │ requester = the Relay envelope's sender (never the body)
                      ▼
                policy engine (broker/src/policy.ts, allowlist.json)
          deny ◀──────┼──────▶ auto (sandbox, own run tag)
                      │                    │
                      ▼                    ▼
        pending: DM khaliq-gant      host role ─▶ agent-cred-broker ─▶ target role
        "approve <id> <digest>"      (AssumeRole, session policy, tags, SourceIdentity)
                      │                    │
     Khaliq (human) ──┘                    ▼
                               out-of-band delivery (file 0600 | 1Password item)
                                           │
agent ◀──Relay reply: request id, pointer, expiry, access key id (no secret)
```

## Tiers

| Tier | When | Result |
| --- | --- | --- |
| Never | `sts:*`, `organizations:*`, `account:*`, billing, `iam:CreateAccessKey` / login profiles, `*`, or any wildcard that overlaps them; an account not on the allowlist; a bad shape (duration outside 15 to 60 min, run tag, region) | Refused, audited, STS never called |
| Auto | Sandbox account `805532413586`, every action literal and on an `autoRules` entry, scope `run-tag`, the run tag unclaimed or claimed by this agent | Issued on `agent-broker-sandbox-scoped` |
| Workspace auto | A requester the Relay server verifies as an agent of our workspace (`workspaceAuto.workspaceId`), with a request wholly inside a `workspaceAuto` capability. A capability that lists `requesters` counts only for the agents it names. The same rules and checks as a delegation (never IAM, identity or audit controls, deletes or wildcards), with the capability's IAM tag guards added to the policy. Khaliq's rule, 2026-11-16 | Issued with no approval, audited as `approver: workspace-auto` |
| Approval | A prod account, `iam:*` / identity / audit actions, wildcards, `scope: account` with any non-read action (changes outside the run's tag), off-list actions, another agent's run tag | Parked. Khaliq is DMed the full request and a digest |

Auto rules (allowlist `autoRules`) have three scopes:

- `any`: reads (Describe/List/GetMetricData), plus the inputs RunInstances needs (image, subnet, security group, key pair);
- `request-tag`: creates must carry `agent-run=<runTag>` (`aws:RequestTag`);
- `resource-tag`: use, stop and delete only on resources tagged `agent-run=<runTag>` (`aws:ResourceTag`).

So a delete is automatic only on the run's own resources.

**Tag-on-create.** AWS checks a second permission when a create carries tags:
`sqs:CreateQueue` also needs `sqs:TagQueue`, `sns:CreateTopic` needs
`sns:TagResource`, `logs:CreateLogGroup` needs `logs:TagResource` and
`logs:TagLogGroup`, and so on. Each create rule pulls in its tag rule
(`impliedBy`). Outside EC2, IAM can't tell tagging at create time apart from
tagging an existing resource. Those creates are therefore named for the run's
**namespace**, and the tag permission applies only to those names.

The namespace comes from the broker, not the requester. When a run tag is
first claimed, the broker records a namespace `<runTag>-<8 random hex>`
(e.g. `terse-mig-42-0a1b2c3d`) in `run-tags.json`. It returns the namespace
in every reply and puts it on every session as the `agent-ns` tag. The run's
queues, topics, log groups, tables and secrets must be named
`<namespace>--…`. Tag-on-create is granted only there: by the session policy
(`{ns}` in the allowlist), and by the ceiling
(`${aws:PrincipalTag/agent-ns}--*`).
- **No claiming existing resources.** Nobody can predict a namespace before
  the broker picks it, so a resource that existed before the claim can't
  carry one. An untagged queue someone named `foo--shared` is not run `foo`'s,
  and a session can't tag it and then delete it. A name chosen by the
  requester would not prove the run created the resource; the broker's
  random part does.
- **No overlap between runs.** Neither run tags nor the random part may
  contain `--`, so no namespace's `<ns>--*` matches another's names, even
  when one run tag prefixes another (`foo` vs `foo-bar`). A test checks every
  pair.
- **A second layer.** No session can overwrite a run tag a resource already
  carries (`DenyOverwritingAnotherRunsTag`, in the session policy and the
  ceiling).

EC2 uses `ec2:CreateAction` instead (`ec2:CreateTags` only during
RunInstances or CreateVolume).

Each session policy also carries denies:
- creating anything with another run's tag;
- removing the run tag;
- adding it anywhere except the run's own names;
- overwriting another run's tag on a resource;
- EC2 tagging after create;
- regions outside the account's list (one `DenyOutsideRegions` statement).

A session policy only narrows, so the broker keeps only the deny actions the
session also allows. That keeps it under STS's 2,048-character limit. A
request too large for one policy (for example creates in five services at
once) is refused with "split the request". The role's ceiling holds every
deny in full.

A run tag is claimed by the first agent that receives credentials for it
(`run-tags.json`). A different agent asking for that tag needs approval.

### Approval

- Only principals in `humanApprovers` (`khaliq-gant`) whose Relay envelope
  says `kind: human` count, plus the delegated approvers below within their
  capability. Any other agent's approval never counts, even under a human's
  name. A requester can't approve its own request.
- The approval names the request id and at least 12 hex characters of a
  digest over the request, the requester, the role, the session policy and the
  duration. Khaliq approves exactly what he was shown.
- An approval is single use and expires after `approvalWindowMinutes` (30).
  When it arrives, the broker decides the request again against the current
  allowlist. If the policy changed, the approval is void.
- Each approved action gets the condition IAM can enforce for it. Under
  scope `run-tag`, an action an auto rule covers keeps that rule's scope,
  including tag-on-create. Otherwise the verb decides: Describe/List reads
  are unconditioned (account-level reads have no tagged resource), creates
  must carry the run tag, and everything else applies only to resources
  carrying it. Under scope `account` there is no tag condition, only the
  requested resources, one statement per service: each action gets the
  named resources its service can apply to (SSM actions also the EC2
  instances), so a request that mixes a secret write with an SSM session
  reads as what IAM will allow, and a delegate's check sees each action only
  on its own resources. An action none of the resources fits keeps them all.
  The approval prompt lists every grant with its condition, so Khaliq sees
  exactly what IAM will enforce, including which grants are account-wide.
- **Delegated approvers** (`delegatedApprovers`, Khaliq's call). A named
  Relay agent may approve a pending request, over the same verified path
  (its own DM to the broker, under 15 minutes old, each message id once),
  only if all of these hold:
  - the Relay server resolves the sender to the `agentId` the delegation
    pins, not just its name. A name can be re-registered by another
    session; the new holder doesn't inherit the delegation, and re-pinning
    is an allowlist change. The id comes from `aws-cred-broker whois --name
    <agent>` on the broker's host: a read-only Relay lookup with the
    broker's observer token that prints only the name, agent id and type,
    and writes no state or audit line. Until `agentId` is set, the config
    is unsound and every delegated approval is refused;
  - its delegation hasn't passed `expiresAt`, and `expiresAt` is at most 30
    days from now;
  - the requester named it (`"delegate": "<agent>"` in the request), and
    isn't the delegate itself, and is on its `requesters` list (required: a
    delegation without one is unsound);
  - one capability covers the account, the request's explicitly named
    regions, and every allowed action on every resource of the session
    policy the broker built. Read-only auto rules it lists may be on any
    resource. Everything else goes through a grant, on literal resources
    the grant names. Secrets match by name prefix ending in `/`, or by exact
    name plus AWS's 6-character suffix. SSM grants match only the literal
    `instanceIds` they list, plus listed documents: `SendCommand` is a root
    shell, which reaches the instance profile's credentials too, so each
    listed instance's profile must stay minimal. As a second check, when the
    request names the delegate, the broker adds an IAM deny on instances
    without the grant's tag;
  - nothing is never-delegable: IAM, `approvalOnly`, `neverIssue`, deletes
    (Delete/Terminate/Remove/Purge/Destroy/Untag/Schedule…Deletion verbs),
    or wildcard actions or resources. A config that lists one is unsound and
    refuses every delegated approval.
  The check runs again on the policy re-decided at approval time. The
  `approved` audit line carries `delegation: {delegate, capability, grants,
  expiresAt}` next to the request id and digest. Khaliq's approvals don't
  change: he can approve anything, including requests that name a delegate.
  The risk: a delegate that has been prompt-injected will approve whatever
  it is shown within its capability. That's why the scope is narrow, the
  expiry short, every approval audited, and IAM and deletes never delegable.
- **Owner delegates** (`ownerDelegates`, Khaliq's call, 2026-11-23). An
  owner delegate is a Relay agent a human approver has named as their
  delegate: the owner tells it to approve, and it sends the broker the
  `approve <id> <digest>` line. It has no capability list and no
  `requesters` list, and a request doesn't name it.
  - **Where grants live.** Never in this repo. The allowlist block holds
    only the switch: `source` (only `host-file` exists), `grantedBy`, a
    human approver, and optionally `notDelegable`, a list of IAM actions
    (below). A key that names anyone, an unknown `source`, a `grantedBy`
    who isn't a human approver, or a `notDelegable` that isn't a non-empty
    list of `service:Action` (`*` is the only wildcard) makes the block
    unsound, and owner delegation is off. Without the block the broker behaves exactly
    as it did before this rule. The grants are Relay agent ids with an
    expiry, read from the host file below (`src/owner-delegates.ts`).
  - **What counts.** The approval arrives over the same verified path as
    every other (the delegate's own DM to the broker, under 15 minutes old,
    each message id once, the same digest), and all of these hold:
    - the Relay server resolves the sender to an agent id that has a live
      grant. The name is never matched: an agent that re-registers a
      delegate's name gets nothing;
    - the grant is from the block's `grantedBy`, hasn't expired, and expires
      at most 30 days from now;
    - the approver isn't the requester (by agent id or by name), and isn't
      the broker's own Relay identity. The requester must be Relay-verified
      too, so the local-mode `approve` command can never use a grant;
    - nothing in the request or in the session policy the broker built is
      never-delegable (the same test as above: IAM, `approvalOnly`,
      `neverIssue`, deletes, wildcard actions), every statement is a plain
      allow, and the resources are literal. No action in the request or
      the session policy matches an entry of `notDelegable`; that is checked
      last, so the other reasons read the same. On a wildcard resource only two
      things pass: the reads of an auto rule a capability could list in
      `readOnlyRules`, and the actions IAM authorizes on `*` alone. A
      statement narrowed only by a tag or a name pattern needs Khaliq.
    The check runs again on the policy re-decided at approval time, with
    the grants read again: removing an entry from the file revokes it at
    once.
  - **What stays the same.** An agent named in `delegatedApprovers` is
    governed by that rule alone, never by this one. A `refuse` from an owner
    delegate doesn't count, as a delegated approver's doesn't: only a human
    approver or the requester refuses. `approver` in a `pending-approval`
    reply is still the human. The reply gains `ownerDelegable`: whether an
    owner delegate with a live grant could approve that request.
  - **The stated limit.** The broker verifies who the delegate is. It
    cannot verify that the owner said the words the delegate relays: Relay
    has no signed record of that (AgentWorkforce/relay#2246 is a design).
    So the checks are after the fact. The `approved` audit line carries
    `ownerDelegation: {agentId, grantedBy, expiresAt, source}` next to the
    approver's verified name. The `decide` reply carries `ownerNotice`, one
    line the lead DMs to the owner verbatim: the request id, the requester,
    the account, the delegate and when the credentials expire. An approval
    the owner doesn't recognize means the delegate was wrong or
    prompt-injected: remove its entry.
  - **The risk, and what `notDelegable` does about it.** With no
    capability list, an owner delegate can approve any write the
    never-delegable test doesn't name, on literal resources, in every
    account on the allowlist. `notDelegable` takes out the direct routes to
    a shell on a host: an SSM command, session, automation or association,
    EC2 Instance Connect, and changing an instance's attributes (its user
    data). Those need Khaliq's own DM, on the broker host as on any other.
    It does not close the indirect routes. A grant is still about as strong
    as the account's broker role minus IAM, deletes and this list: writing
    a parameter, a secret or an object that a host reads at start is still
    approvable, for example. That is wider than any `delegatedApprovers`
    capability. So the real controls stay who is in the root-owned file,
    the expiry, the audit line and the owner notice.
- Approval-tier sessions use the account's `roles.elevated`. An account
  without one refuses approval-tier requests up front rather than parking
  them, and Khaliq isn't asked about something the broker can't issue.
- The dev account (`agentrelay-dev`, tier `prod`) has an `elevated` role that
  is read-only on purpose: `agent-broker-dev-read`, which allows only
  `eks:DescribeCluster` on one cluster, and is an EKS access entry with
  `AmazonEKSViewPolicy` at cluster scope (`terraform/dev`, applied by that
  account's owner). Its `workspaceAuto` capability `dev-cluster-read` uses
  the `eksClusters` grant kind: read actions (Describe/List/Get) on exactly
  the named clusters, by literal name, in the capability's regions. This
  makes `kubectl` read-only access automatic for workspace agents; the cost
  is that an approved request for anything else in this account is issued
  and then denied by IAM, since the role has no more than that.
- The prod account (`agentrelay-prod`, tier `prod`) follows the same
  pattern: `agent-broker-prod-read` allows only `eks:DescribeCluster` on
  `agent-relay-prod` and is an EKS access entry with `AmazonEKSViewPolicy`
  at cluster scope (`terraform/prod`, applied by layered-infra-ops with its
  role in that account, on the owner's approval). The view policy reads no
  Secrets, so Helm's release records (`helm get values`) are out of reach
  too. Its `workspaceAuto` capability `prod-cluster-read` carries
  `requesters`, a list of Relay agent names:
  - a capability with `requesters` is matched only for a verified workspace
    agent whose name is on the list. For anyone else it is left out of the
    match, so their request goes on to approval, and never to a wider grant;
  - the list never widens anything. The requester must still be a verified
    agent of the workspace, and the request must still fit the capability
    under the same checks as every other workspace capability;
  - a capability without the field is for every verified workspace agent,
    as before;
  - `requesters` that is empty, isn't a list, or holds anything but agent
    names (a human approver's name included) makes the `workspaceAuto`
    config unsound. That turns all workspace auto-issue off until it's
    fixed; it is never read as "everyone";
  - on a delegation's capability the field is a config error: a
    delegation's `requesters` belongs on the delegation itself;
  - the match is by name, as for a delegation's `requesters`, and isn't
    pinned to a Relay agent id. An agent that registered under a listed
    name in the workspace would get the read. That's accepted for a role
    that can read no Secrets and write nothing; pin ids before using
    `requesters` for anything that writes;
  - the approver can still approve another agent's request for this role.
    It gets the same read and no more, since the role has no more.
- The sessions account (`sessions-prod`, tier `prod`, `us-east-1`) has an
  `elevated` role that is read-only too: `agent-broker-sessions-read`, which
  allows the configuration, versions and aliases of the session pipeline's
  one indexing Lambda, and reading that function's one log group
  (`terraform/sessions`, applied by the owner himself: no agent role reaches
  that account). It has no `workspaceAuto` capability and no delegation, so
  every request there is parked for the approver. `policy.ts` has no grant
  kind for a Lambda function or a log group; an automatic path would need
  one. Left out on purpose: `lambda:GetFunction` (a download link for the
  code), `lambda:ListEventSourceMappings` and Logs Insights (no
  resource-level permission, so they can't be held to this function and
  group). The sessions database isn't in AWS and is out of the broker's
  reach.

## Delivery: never in plaintext over Relay

- `encrypted` (Khaliq's choice for cross-node requesters, 2026-11-15):
  - **The key.** The requester runs `client.ts keygen` on its own machine, which
    makes a one-time X25519 key pair, and sends the public key in the request
    (`"delivery": {"kind": "encrypted", "publicKey": "…"}`).
  - **The seal.** The broker uses an ephemeral X25519 key pair, HKDF-SHA256
    (salt = both public keys, info = the request id) and AES-256-GCM, with
    the request id as additional data.
  - **The reply.** It carries the envelope. The lead relays ciphertext it
    can't open. In relay mode the public key comes from the Relay server's
    copy of the request, so a lead can't substitute its own.
  - **Opening it.** `client.ts open` writes a 0600 `credential_process` file
    and deletes the single-use key. Nothing is stored on the broker, and the
    audit log and cleanup record hold only `{kind: encrypted, ref: inline}`.
- `file`: a `credential_process` JSON file, mode 0600, under
  `/var/lib/aws-cred-broker/creds/<agent>/<request-id>.json` on the broker's
  node, readable only by `credbroker`.
- `1password`: an API Credential item in a vault the requester can read. The
  item template goes to `op item create` on stdin, never on argv. It needs a
  1Password service account on the host, which isn't set up.

Before anything is minted, the broker writes the run-tag claim and a cleanup
record holding the planned delivery: the file path, or the 1Password item
title `aws-broker-<request id>`. A failed write of either, or a failed mint,
undoes both. A delivery that fails partway is removed straight away:
- A file is removed for certain. Its record goes, and a claim this issue made
  is released, because nobody holds the credentials.
- An `op item create` that timed out may still commit after the delete. So
  the planned record stays, `sweep` deletes by the same title after expiry,
  and only then releases the claim.
- If removal fails, both stay for `sweep`. The claim stays with the
  requester, the only agent who could read a leftover delivery.

A claim that existed before the request is never released. Once any
credentials for a run are delivered, its claim is marked `delivered` and is
permanent: a deferred release left by an earlier failed delivery can't free
a run that has since been used (and whose resources carry its tag). Every
`aws` and `op` call has a 30 s timeout.

One broker run holds the state at a time, under a kernel lock: `flock(1)`
(util-linux) on `<state>/.lock`, held by a child that reads the broker's
stdin. If the broker dies, however it dies, the pipe closes and the kernel
drops the lock. So there is no stale lock to detect or take over, and no way
for one run to remove another's.

`sweep` removes deliveries whose credentials have expired. The Relay reply
holds only the pointer, the expiry, the access key id (not a secret; it's how
CloudTrail is searched) and the digest.

## Audit log

`<state>/audit.jsonl` holds one JSON line per event: requested, denied,
pending-approval, approval-rejected, approved, refused, issued,
delivery-removed, error. It records the requester and approver envelopes,
the Relay message id, the account, role, session name, actions, digest,
access key id and expiry, and on a delegated approval the `delegation` or
`ownerDelegation` it rested on. Lines are hash-chained (`prev`, `hash`) and
checked with `cli.ts verify-audit`. The writer refuses a line that has a
credential field name, or that contains the exact secret or token just
minted. It never judges a value by its shape, so a commit SHA in a purpose or
a 40-character run tag is ordinary metadata.

### Shipping to AWS (`src/ship.ts`)

Every minute a systemd timer on the host (`aws-cred-broker-ship-audit`, as
`credbroker`) runs `cli.ts ship-audit`. It copies the lines added since the
last run to the CloudWatch Logs group `/aws-cred-broker/audit` in the
broker's account (stream: the broker's Relay name), as the broker role.
- Each line is sent verbatim (seq, prev and hash included), so the copy is
  checked with the same chain rule as the local file.
- Shipping is in order and at least once. A cursor
  (`<state>/ship/cursor.json`, the last shipped seq and hash) moves only
  after CloudWatch accepts a batch, so a crash at the wrong moment can send a
  batch twice (same seq and hash, easy to drop), never skip one.
- Nothing is sent if the local chain doesn't verify, or if the local line at
  the cursor no longer has the hash that was shipped (the file was rewritten
  after shipping). The run fails in the journal, and the CloudWatch copy is
  the record of what the file said.
- It never takes the state lock, so a slow CloudWatch never holds up a
  request. It reads the file once and ships only whole lines (a line still
  being appended has no newline yet). Shipping runs have their own lock.
- Every audit line is bounded before it's hashed: strings at 2,000
  characters and lists at 100 items, each saying how much was cut. So a line
  never reaches CloudWatch's 256 KiB event limit. An older line over the
  limit ships as a stub (seq, prev, hash, size, sha256), so shipping never
  stalls and the chain's links stay checkable.
- The AWS CLI gets each batch from a 0600 file in `<state>/ship`, removed
  after the call, and never on a command line.
- The broker role may only `logs:CreateLogStream` and `logs:PutLogEvents` on
  that group. Vended sessions in that account may not write, delete,
  re-key, re-tag or shorten it (`DenyBrokerAuditLog` in the elevated role's
  ceiling).
- Limit: this protects the record from the sessions the broker hands out and
  from losing the host. It doesn't protect it from the layered-infra-ops
  host's own administrator role, which can delete the group. The same
  trust-boundary caveat as the rest of this design.

## AWS side (Terraform, `broker/terraform`)

- `modules/broker-role`: `agent-cred-broker` in the host's account. Its trust
  is the account root with `ArnEquals aws:PrincipalArn = <infra-ops host role>`,
  and nothing else. Its only permissions are `sts:AssumeRole`,
  `sts:TagSession` and `sts:SetSourceIdentity` on the exact target role
  ARNs, plus appending to the audit log group. Sessions last at most 1 h.
- `modules/audit-log`: the CloudWatch Logs group `/aws-cred-broker/audit`,
  with two years of retention.
- `modules/scoped-role`: `agent-broker-sandbox-scoped` in 805532413586. It
  trusts only the broker role, and only when the broker sets a `cb-*`
  request id, the run, namespace and agent tags (and no other tag keys) and a source
  identity. Its ceiling is PowerUserAccess plus denies: IAM, STS,
  organizations, account, SSO, identity store, CloudTrail, Config,
  GuardDuty, Security Hub, RAM and KMS key deletion or policy; any session
  without the run tag; creating with another run's tag; removing the run
  tag; adding it except on resources named `${aws:PrincipalTag/agent-ns}--…`;
  overwriting another run's tag;
  EC2 tags after create; stop or delete outside
  `${aws:PrincipalTag/agent-run}`; regions outside the allowed list. These
  denies hold even if the policy engine has a bug. A test pins the
  ceiling's tag lists and names to `policy.ts`.
- `sandbox/`: the root that wires the two together across both accounts, on
  an S3 backend configured at init.
- `prod/`: the read-only role and the EKS access entry in the prod account.
  It's a root of its own, with its own state in that account
  (`terraform/prod/README.md`).
- `sessions/`: the read-only role for the session pipeline's indexing Lambda
  and its log group, in the sessions account. Also a root of its own, with
  its own state in that account (`terraform/sessions/README.md`).

Agent CI runs `terraform fmt`, `validate` and `test` (mocked providers, plan
only) on every module and root.

Credential chain: host instance role → `agent-cred-broker` → scoped role. Role
chaining caps each hop at 1 h, which matches the 60-minute maximum.

## Applying the Terraform

layered-infra-ops applies `sandbox/` once this is merged to main (Khaliq,
2026-11-15). It works from a main checkout, never a branch, and never from CI.

1. Prerequisites:
   - A versioned, private S3 state bucket in the broker account
     (`backend.hcl` from `backend.hcl.example`).
   - A way into 805532413586: a role there that trusts infra-ops' admin role
     (`sandbox_assume_role_arn`), or a `sandbox_profile`.
   - `terraform.tfvars` from `terraform.tfvars.example`, with the broker
     account and the host role `layered-agent-infra-ops-<stage>`.
2. `terraform init -backend-config=backend.hcl`, then
   `terraform plan -out=broker.tfplan`. Post the plan summary to Khaliq: it
   should show 2 roles, 2 inline policies and 1 attachment, all creates, and
   nothing changed or destroyed. Then `terraform apply broker.tfplan`.
   Adding audit shipping to a live stack instead shows 1 log group created
   and 2 inline policies changed in place (the broker role's
   `vend-agent-sessions` gains `ShipAuditLog`, and the elevated role's
   `broker-ceiling` gains `DenyBrokerAuditLog`), with nothing destroyed.
   It's an IAM change: apply only with Khaliq's own OK.
   `allowed_account_ids` stops the run before any change if a profile points
   at the wrong account.
3. Check that `sandbox_scoped_role_arn` equals the allowlist's `roles.scoped`
   (a test already pins this).

`prod/` is applied separately, by layered-infra-ops with its role in the
prod account: plan first (4 resources to add, nothing changed or destroyed),
then apply only on the owner's own OK. The broker role can assume the new
role only once `sandbox/` lists it in the broker role's `target_role_arns`
and is applied again (1 inline policy changed in place, the same gate).

`sessions/` is applied by the owner himself, with his own credentials in the
sessions account: plan first (2 resources to add, nothing changed or
destroyed). The plan stops if the function or its log group is missing. As
with `prod/`, the broker role can assume the new role only once `sandbox/`
lists it and is applied again.

The broker can't use the role until the infra-ops host can assume it. That
needs `credentialBroker: true` (set here, live after a full Agent Deploy) and
the layered-agents host boundary (layered-agents#43, live after Khaliq's
platform deploy). Applying first is harmless: nothing can assume the broker
role until then.

## Running it (after the roles exist)

On the layered-infra-ops host, `setup-lane.sh` (root, at boot and on every
hot update):
- fetches the commit in `agent/broker.ref` from GitHub by its exact sha
  (git verifies the objects against it);
- installs `agent/broker/src` and `allowlist.json` root-owned and read-only at
  `/opt/aws-cred-broker/<sha>`, with `current` pointing at it;
- runs the program as the system user `credbroker`. Its home,
  `/var/lib/aws-cred-broker` (0700), holds the state, the audit log, the
  file deliveries and the only `aws-cred-broker` profile;
- lets the `agent` user run exactly `/usr/local/libexec/aws-cred-broker` as
  `credbroker`, through sudoers. `/usr/local/bin/aws-cred-broker` wraps that.

A failed fetch keeps the installed version. To ship a broker change, merge
it, then set `broker.ref` to that merge commit in a second PR.

### Staging Relaycast and pinned human approvers

The broker verifies messages against the Relaycast its lane's Relay profile
names (`RELAY_PROFILE` in `/opt/agent-host/env`). `setup-lane.sh`:
- unset or `production`: `https://cast.agentrelay.com`, the token from
  `relay-observer-token` in `/var/lib/aws-cred-broker/relay-observer-token`,
  exactly as before;
- `staging`: `https://cast.public-staging.agentrelay.com`, the token from its
  own parameter `relay-observer-token-staging` in its own file,
  `relay-observer-token-staging`. The production token is never sent there.
  The staging file is removed on every run, before any install or role gate,
  and rewritten only from that parameter, and only when the installed
  broker's policy, run as a probe, refuses an unpinned human approver when a
  pin is required (below); otherwise no token, and the broker refuses
  everything. Staging also gets its own state directory
  (`/var/lib/aws-cred-broker/state-staging`: run claims, pending requests,
  used message ids, the audit chain) and audit log stream
  (`<relay name>-staging`). Run claims match requesters by Relay name, and a
  name on one Relaycast says nothing about the same name on another, so no
  claim crosses between them. The other profile's state, once it exists, is still maintained
  by the audit timer (`aws-cred-broker-inactive`: only `sweep` and
  `ship-audit`, to that profile's own stream, with no Relay token), so a
  switch leaves no undelivered audit lines or unswept deliveries;
- anything else: a warning, and production.

A human approver is matched by name and Relay type, and the sender must be in
the broker's own workspace. On another Relaycast that isn't enough: anyone
there could register the name. So the allowlist may pin human approvers to
their verified agent ids, per workspace:

```json
"humanApproverIds": { "<workspaceId>": { "khaliq-gant": "<sha256 of the agent id>" } }
```

- In a workspace listed there, a human approver counts only when Relay
  verified the sender's agent id and its sha256 is the one pinned for that
  name. A name with no pin there never counts.
- On any Relaycast other than production (`BROKER_RELAY_API`), a workspace
  with no pins counts no human approval at all (fail closed). On production,
  a workspace with no pins keeps the name match, so production is unchanged
  until a production pin is added.
- A malformed block counts no human approval anywhere.
- Delegated approvers, owner delegates, the full owner delegate and
  workspace auto-issue keep their own identity checks.

To pin, on the broker host once the staging token is in place:
`aws-cred-broker whois --name khaliq-gant --pin` prints the agent id and the
entry (the workspace id and the agent id's digest; read-only, humans only).
`whois` shows whoever holds the name now, which proves nothing on its own: the
owner confirms that agent id against their own staging Relay session (the id
their own client reports for itself) before the entry goes into
`allowlist.json` in a reviewed PR, which the owner approves. Then re-pin
`broker.ref` as above.

Workspace auto-issue (`workspaceAuto`) names the production workspace, so on
staging those requests wait for approval. Granting them on staging is a
separate, owner-approved allowlist change.

### Seven-day owner authorizations

The legacy installer records the activation time for each reviewed owner
decision in a root-owned file under `/opt/aws-cred-broker/temporary-grants`
when it first deploys the pinned allowlist over an existing broker. A reboot,
hot update, or rollback on the same host preserves the original timestamp.
A fresh host starts these grants inactive. A further grant requires a new
decision from Khaliq and a reviewed allowlist change.

- `runTagRenewal` accepts fresh, verified Relay DMs for the sessions latency
  watcher. It requires the same requester ID, role, run tag, actions,
  resources and region as the specified owner-approved issuance in local
  broker state. The allowlist identifies the receipt by its SHA-256 digest.
  The new credential is sealed to the request's key for 60
  minutes. The STS session policy denies all actions at the seven-day cutoff.
  Requests that miss this rule follow the normal approval flow.
- `fullOwnerDelegate` pins an owner-equivalent approval grant to the SHA-256
  digest of one verified Relay agent ID. The filing requester declares other agents
  that built or coordinated the request in `involvedAgentIds` (use an empty
  list if there were none). The digest covers the declaration. The broker
  compares the delegate ID to the filing requester and declared participants
  and rejects an approval if it finds a match or lacks a declaration.
  The declaration comes from the verified filer and covers work outside the
  broker. A direct owner decision follows the usual approval path. Every
  approval under the temporary grant records the delegate ID and authorization
  expiry in the audit log.

```bash
# as the agent user on the host:
aws-cred-broker request --from-name <sender> --from-address <sender address> --from-kind agent --message-id <id> < request.json
aws-cred-broker approve --request-id cb-… --digest <hex> --from-name khaliq-gant --from-address <addr> --from-kind human
aws-cred-broker sweep          # at least hourly while requests are outstanding
aws-cred-broker verify-audit
aws-cred-broker ship-audit     # the timer runs it every minute; prints {ok, shipped, cursor, problems}
```

### The owner-delegates file

Owner-delegate grants (see Approval) are read from
`/etc/aws-cred-broker/owner-delegates.json` on the broker host
(`BROKER_OWNER_DELEGATES_FILE` overrides the path). The shape is in
`owner-delegates.example.json`:

```json
{
  "version": 1,
  "grantedBy": "khaliq-gant",
  "delegates": [
    { "agentId": "<Relay agent id>", "expiresAt": "2026-12-01T00:00:00Z", "note": "optional, never read" }
  ]
}
```

- **Who installs it.** The owner, as root, by hand. Never the lead agent,
  never `setup-lane.sh`, never a PR: the file is the owner's word, and
  nothing in this repo writes it. The agent id comes from `aws-cred-broker
  whois --name <agent>`.

  ```bash
  sudo install -d -m 0755 -o root -g root /etc/aws-cred-broker
  sudo install -m 0644 -o root -g root owner-delegates.json /etc/aws-cred-broker/owner-delegates.json
  ```

- **When it grants nothing** (and says why): the file is missing or
  unreadable, is a symlink, isn't a regular file, isn't owned by root, is
  writable by group or others, is over 64 KiB, isn't valid JSON, has a `version` other than
  1, a `grantedBy` other than the allowlist's `ownerDelegates.grantedBy`, or
  `delegates` that isn't a list. The broker opens it without following
  symlinks and checks the open file itself.
- **When one entry is dropped** (the others stay): no `agentId` or one that
  isn't a Relay agent id, an `expiresAt` that isn't an ISO 8601 UTC time
  (`…Z`), has passed, or is more than 30 days away, and an `agentId` listed
  more than once (every copy is dropped).
- **Checking it.** `aws-cred-broker owner-delegates` prints `{source, file,
  valid, grants, problems}`: the count of live grants, their agent ids and
  expiries, and what was wrong. It is read-only and writes no state or
  audit line. The `agent` user's sudoers rule doesn't list it yet: adding
  it is a `setup-lane.sh` change for the owner; until then run it as root
  or `credbroker`.
- **Revoking.** Remove the entry, or the file. The next approval reads the
  file again.
- **Planned replacement.** Grants the owner makes on the Relay platform
  itself, read by the broker from the Relay server, would replace the file
  behind the same `OwnerDelegateSource` interface, with a new `source`
  value. Relay has no such read path today (AgentWorkforce/relay#2246 is a
  design document), so nothing for it is implemented here.

## Phase 2 (design only): signing proxy

For high-risk calls (prod, IAM), hand out no credentials at all. The broker
runs a SigV4 signing proxy on its host. An approved request becomes a
proxy grant, an opaque handle bound to the request id, a method/host/path
allowlist and an expiry. The agent sends the unsigned API call to the proxy
with the handle. The proxy checks the grant, signs with a session it holds
(the same AssumeRole, tags and SourceIdentity), forwards the call and logs
the request and the response status. The secret never leaves the broker
host, a grant can be revoked mid-session, and the audit log has every call,
not just the issue. Cost: one proxy per broker, and AWS CLI/SDK clients
configured with `--endpoint-url` or an HTTPS proxy plus a CA. Worth it for
the approval tier only.

## Open questions for Khaliq

1. **Requester identity: decided, message-id verification**
   (`src/relay.ts`). In relay mode, the lead passes the broker only the Relay
   message id. The broker reads the message from Relaycast
   (`GET /v1/messages/:id`) with a read-only observer token
   (`messages:read`, `dms:read`, `agents:read`).
   - It takes the request JSON, or `approve <id> <digest>` / `refuse <id>`,
     from the server's copy of the text.
   - It takes the sender from the message's `agent_id`, resolved to that
     agent's record (`GET /v1/agents/:name`: name, and type `human` or
     `agent`). The display name is only a lookup key and must resolve back to
     the same `agent_id`, so a sender can't pass as Khaliq by setting one.
   - It accepts only direct messages (`dmch_`) from the last 15 minutes, and
     each message id once (`used-messages.json`).

   The lead can't change who asked or what was asked. The most it can do is
   withhold or delay a message id. A long-running listener with its own
   Relay identity isn't needed: the desktop's session socket refuses
   non-session processes, and the observer token gives the broker the same
   server-side truth.
2. **The broker account and sandbox access.** Which account does
   layered-infra-ops run in? To apply the sandbox side, infra-ops also needs a
   role in 805532413586 that trusts its admin role. (The host grant is done:
   AgentWorkforce/layered-agents#43 added spec `credentialBroker` in 0.1.22,
   `agent/agent.config.ts` sets it, and setup-lane.sh writes the
   `aws-cred-broker` profile from `CRED_BROKER_ROLE_ARN`. The boundary goes
   live with Khaliq's next layered-agents platform deploy.)
3. **Prod accounts and the elevated roles.** Which account ids, and should
   each get an `agent-broker-elevated` role (what ceiling)? Until then, the
   approval tier refuses.
4. **1Password.** A service account token for the broker host (a secret
   parameter, out of band) and a vault per requester or a shared agents vault.
   Confirm that `op item create -` with a stdin template works on the CLI
   version installed on the host.
5. **Auto allowlist.** Is the curated set (EC2 instances and volumes, SQS,
   SNS, Logs, DynamoDB, Secrets Manager) right? S3 is approval-only for now
   because bucket ABAC support for `aws:ResourceTag` is uneven.
6. **Audit shipping.** Is a local hash-chained file enough, or should it also
   go to CloudWatch Logs or S3 with Object Lock?
7. **Deploying the code.** It isn't in `laneFiles`. Should it ship by the
   kit's hot update (a laneFiles change), or should setup-lane.sh run it from
   the repo checkout?
