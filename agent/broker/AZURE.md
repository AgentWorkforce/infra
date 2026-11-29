# Azure credential broker

This adds a separate identity for the **AgentRelay** subscription
`a5f39ad9-0259-4d39-b758-d95fbbdd3939`. It does not replace the infra-ops
operator's existing Azure subscription or its four existing Azure parameters.

The persistent subscription Owner credential belongs to the root operator
only and is not readable by the broker user. Separately authorized agents receive
15–60 minute **Azure Blob user-delegation SAS tokens**, encrypted to their
one-time key, for a fixed storage account, container and permission set from
a root-owned profile through a separate least-privileged Blob identity. The
Owner identity is never used to generate SAS or delivered to a requester.
General Azure management-plane credential vending is not implemented by this
Blob flow; an OAuth resource/scope alone cannot narrow an Owner token.

## Custody and activation

1. Review `python3 agent/broker/azure-provision.py plan`. The separately
   authorized `apply --aws-profile sessions-dev` operation appends a one-year
   application client secret, verifies its Azure login and saves JSON only
   in SSM SecureString `/infra-ops/dev/azure-agentrelay-broker`, AWS account
   `500268966557`, `us-west-2`. It refuses to overwrite an existing parameter.
   Cloud output is captured, never echoed. A failed save removes the newly
   created application password. Record the printed non-secret credential key
   id and expiry for rotation and removal.
2. Review and install `azure-hydrate.py` root-owned, mode 0755 at
   `/usr/local/libexec/azure-broker-hydrate.py`. Install `azure-hydrate.service`
   and `.timer` root-owned, mode 0644 under `/etc/systemd/system/`.
   Enable the timer and run the service once. It assumes the host's existing
   admin role with an inline session policy restricted to this parameter and
   SSM-mediated decryption, avoiding an unrelated host boundary change.
   The credential is held only in memory and
   `/run/agent-host/azure-agentrelay-broker.json`, **root:root 0600**. The
   broker user cannot read this parent subscription Owner credential.
   After a successful ARM OAuth/subscription check, hydration writes a
   non-secret `/run/agent-host/azure-agentrelay-status.json`, root:credbroker
   0640, with identity, expiry, parameter version and check time only.
   Hydration runs on boot and every 30 minutes. A failed fetch, expired secret
   or failed ARM check removes both the parent runtime credential and status.
3. Merge/review broker code and deploy its pinned `broker.ref` through the
   existing rollout lane. Add `azure-request` to the existing broker wrapper's
   sudo command allowlist. The SAS CLI must load the **separate** credential
   `/run/agent-host/azure-blob-broker.json` and
   `/etc/azure-cred-broker/policy.json`, call `readAzurePolicy` and
   `readAzureCredential`, require matching `subscriptionId`, then call
   `requestAzure` with `azureBlobIssuer(credential)`. No caller-supplied
   credentials path, endpoint, body, profile permissions or sender identity
   reaches the cloud API. The Blob credential must have `purpose: "azure-blob"`
   and `blobScope: {"account": "…", "container": "…"}` matching the profile.
   The known subscription Owner client and principal IDs are refused even if
   mislabeled. Do not copy the parent secret to this new path. **No Blob
   child identity or credential is configured until named resources and its
   least-privilege IAM grants have been reviewed.**
   A broker status command uses `readAzureStatus` on the non-secret status
   path; it returns named metadata only and refuses snapshots older than
   35 minutes. Only the root loader performs the parent ARM login check.
   This proves the installed parent credential works; it does not claim a
   Blob profile is qualified.
4. Create `/etc/azure-cred-broker` root:credbroker 0750 and copy
   `azure-policy.example.json` to `policy.json`, root:credbroker 0640.
   Replace the workspace placeholder with the existing broker's actual
   `workspaceAuto.workspaceId`. The example intentionally has **no profiles**:
   there are no approved storage resources to invent or create here.
5. For an explicitly authorized account/container, add a fixed profile:

   ```json
   {
     "azure-blob-read": {
       "account": "approvedstorageaccount",
       "container": "approved-container",
       "permissions": "rl",
       "maxMinutes": 60,
       "requesterIds": []
     }
   }
   ```

   Only `r`, `rl`, `racw` and `racwl` are supported. Delete, ownership, ACL,
   cross-container and management-plane permissions cannot be requested.
   Each profile requires `requesterIds`, an explicit list of immutable numeric
   Relay agent IDs. An empty list denies everyone; missing/malformed IDs are
   refused. Authorize IDs from the broker's verified lookup, not display
   names: re-registering the same name must not inherit access. Workspace
   membership alone never grants a profile. Review exact requester IDs,
   resource and permissions before installation. The SAS signer pins Storage API version `2023-11-03`,
   requires HTTPS and never returns the delegation key or OAuth token.
6. Create a separate least-privileged Blob service principal for the named
   resources, with no subscription Owner or general management role. At the
   storage-account scope grant this child identity
   `Storage Blob Delegator`, and grant its necessary data role at the
   container scope (`Storage Blob Data Reader` for `rl`, or Contributor for
   a reviewed write profile). Subscription Owner does **not** itself grant
   Azure Blob data-plane access. Validate a real token against the exact
   container and verify that a forbidden permission/resource returns 403.
   The broker is not qualified for that profile until both tests pass.

Before any live Azure qualification, preserve the separate subscription,
budget, synthetic-data and hold decisions for that run. Installing the broker
identity is not permission to create a storage account or run the held A–D
qualification.

## Request and response

Make a fresh key with `node agent/broker/src/client.ts keygen --name my-azure-read`.
DM layered-infra-ops the JSON alone:

```json
{
  "provider": "azure",
  "profile": "azure-blob-read",
  "purpose": "Read approved synthetic session objects for investigation",
  "runTag": "my-azure-read",
  "durationMinutes": 30,
  "delivery": { "kind": "encrypted", "publicKey": "ONE_TIME_PUBLIC_KEY" }
}
```

The lead passes only the server message id to
`aws-cred-broker azure-request --message-id ID` and relays its JSON verbatim.
The module checks the same verified DM identity, freshness, recipient,
workspace and replay ledger as AWS. A message can issue through only one
provider. Issuance and delivery metadata, including the verified immutable
requester agent ID, join the same hash-chained audit log.
Only the encrypted envelope carries the SAS, never a plaintext Relay message.

## Rotation and removal

Alert the operator well before `expiresAt`. For rotation, append a new Azure
application credential, verify it, replace the SecureString atomically and
run hydration. Prove the new runtime credential works, then delete the old
application password by its recorded key id. Never clear other credentials or
overwrite the operator's other Azure parameter set. The initial provisioning
script deliberately refuses an existing parameter so it cannot accidentally
perform this rotation.

To stop new issuance, remove all Azure profiles and disable the hydration
timer. Delete both parent runtime/status files and SSM parameter, then remove the dedicated
application password. Remove the dedicated identity's RBAC assignments when
retiring it. Already issued SAS tokens may remain valid until their short
expiry; revoke user-delegation keys on the relevant storage account if an
immediate SAS invalidation is needed. That invalidates all user-delegation SAS
tokens signed with those keys and is a separately reviewed account operation.

Reference behavior follows Microsoft's
[user-delegation SAS format](https://learn.microsoft.com/en-us/rest/api/storageservices/create-user-delegation-sas)
and [delegation-key API](https://learn.microsoft.com/en-us/rest/api/storageservices/get-user-delegation-key).
