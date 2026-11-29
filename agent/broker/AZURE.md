# Azure credential broker

This adds a separate identity for the **AgentRelay** subscription
`a5f39ad9-0259-4d39-b758-d95fbbdd3939`. It does not replace the infra-ops
operator's existing Azure subscription or its four existing Azure parameters.

The persistent credential belongs to the broker only. Agents receive
15–60 minute **Azure Blob user-delegation SAS tokens**, encrypted to their
one-time key, for a fixed storage account, container and permission set from
a root-owned profile. The Owner identity's OAuth token is never delivered.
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
   `/run/agent-host/azure-agentrelay-broker.json`, root:credbroker 0640.
   Hydration runs on boot and every 30 minutes. Any failed or expired fetch
   removes the runtime credential, so issuance fails closed.
3. Merge/review broker code and deploy its pinned `broker.ref` through the
   existing rollout lane. Add `azure-request` to the existing broker wrapper's
   sudo command allowlist. The CLI must load the fixed paths above and
   `/etc/azure-cred-broker/policy.json`, call `readAzurePolicy` and
   `readAzureCredential`, require matching `subscriptionId`, then call
   `requestAzure` with `azureBlobIssuer(credential)`. No caller-supplied
   credentials path, endpoint, body, profile permissions or sender identity
   reaches the cloud API.
   A read-only status command can call `azureCredentialHealth(credential)`:
   it verifies an enabled ARM subscription with an in-memory OAuth token and
   returns only non-secret identity and expiry metadata. This proves the
   installed credential works; it does not claim a Blob profile is qualified.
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
       "maxMinutes": 60
     }
   }
   ```

   Only `r`, `rl`, `racw` and `racwl` are supported. Delete, ownership, ACL,
   cross-container and management-plane permissions cannot be requested.
   Profiles are standing grants to all verified agents in the configured
   Relay workspace, so review the exact resource and permissions before
   installation. The SAS signer pins Storage API version `2023-11-03`,
   requires HTTPS and never returns the delegation key or OAuth token.
6. At the storage-account scope grant the broker identity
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
provider. Issuance and delivery metadata join the same hash-chained audit log.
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
timer. Delete the runtime file and SSM parameter, then remove the dedicated
application password. Remove the dedicated identity's RBAC assignments when
retiring it. Already issued SAS tokens may remain valid until their short
expiry; revoke user-delegation keys on the relevant storage account if an
immediate SAS invalidation is needed. That invalidates all user-delegation SAS
tokens signed with those keys and is a separately reviewed account operation.

Reference behavior follows Microsoft's
[user-delegation SAS format](https://learn.microsoft.com/en-us/rest/api/storageservices/create-user-delegation-sas)
and [delegation-key API](https://learn.microsoft.com/en-us/rest/api/storageservices/get-user-delegation-key).
