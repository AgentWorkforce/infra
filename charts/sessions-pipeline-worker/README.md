# sessions-pipeline-worker

The sessions-pipeline background workers (session summary, status and metadata
workers, session-brief, coordination-advisor), the optional session-analysis
runner and the HoopDb migrate Job. Values are documented inline in
[values.yaml](https://github.com/AgentWorkforce/infra/blob/main/charts/sessions-pipeline-worker/values.yaml).
This README covers Azure Blob authentication.

## Azure Blob authentication

With `locker.provider: azure`, `locker.azure.auth` renders `LOCKER_AZURE_AUTH`
for every worker and the migrate Job, and the session-analysis runner gets
`SESSION_ANALYSIS_AZURE_AUTH` (from `sessionAnalysis.azure.auth`, empty =
follow `locker.azure.auth`).

| Mode | Credential | Key |
|---|---|---|
| `""` (default) | Shared Key from `existingSecret[secretKeys.lockerAzureAccountKey]`; no mode rendered, output unchanged | required |
| `shared-key` | the same key, mode pinned | required |
| `workload-identity` | Microsoft Entra through AKS workload identity | **refused**: set `secretKeys.lockerAzureAccountKey: ""` |
| `managed-identity` | Entra through the node's or pod's managed identity (IMDS) | **refused**: set `secretKeys.lockerAzureAccountKey: ""` |
| `default` | the services choose: a configured key, then a SAS socket, then workload identity env, then managed identity | optional |
| `sas-socket` | operator-delivered SAS lease (stage workers only) | refused |

The runner takes the same modes except `sas-socket` (refused:
`azure_auth_invalid`). It mounts the key file
(`SESSION_ANALYSIS_AZURE_ACCOUNT_KEY_FILE` from `sessionAnalysis.azure.accountKeySecret`,
defaulting to `existingSecret`/`secretKeys.lockerAzureAccountKey`) only in
`""`, `shared-key`, or `default` with a key configured. In `workload-identity`
or `managed-identity` it mounts nothing and an explicit `accountKeySecret` is
refused.

An explicit Entra mode next to a configured key is refused by the services
(`azure_auth_conflict`) and by this chart at render time. Moving an install
from Shared Key to Entra means removing the key settings in the same change;
never pin Entra while the key remains.

Entra modes accept `locker.credentials.mode` `secret` (existingSecret then only
carries `HOOPDB_URL`) or `podIdentity` (with `hoopdb.existingSecret`). With
`externalSecrets.enabled`, the account key mapping is required only when a key
is actually read (`""`, `shared-key`, or `default` with a key). Every worker
component reads Azure Blob in every auth mode (chart 0.7.25 and later, services
from relayhistory-pipeline `64d79341` and later): the stage workers (bob-costas,
referee, hoopdb-indexer) get `PIPELINE_KEY_PREFIX` from `locker.azure.keyPrefix`
(the writer's bare key root) and are refused on the chart's default image, which
predates that support; session-brief also needs `nativeBrief`.

Optional passthrough, rendered only when set: `locker.azure.tokenScope`
(`AZURE_STORAGE_TOKEN_SCOPE`, an https resource ending `/.default`),
`locker.azure.authorityHost` (`AZURE_AUTHORITY_HOST`, sovereign clouds only,
when the webhook does not set it) and `locker.azure.selfCheck: "off"`
(`AZURE_STORAGE_SELF_CHECK`).

### Workload identity

1. Enable the OIDC issuer and workload identity on the AKS cluster.
2. Create a user-assigned managed identity, grant it the role below, and add a
   federated credential for the ServiceAccount:
   `az identity federated-credential create --identity-name <mi> --resource-group <rg> --name <name> --issuer <oidc issuer url> --subject system:serviceaccount:<namespace>:<serviceaccount> --audience api://AzureADTokenExchange`.
   The session-analysis runner has its own ServiceAccount
   (`sessionAnalysis.serviceAccount.name`, default `<release>-...-session-analysis`)
   and needs its own federated credential.
3. Values:

   ```yaml
   secretKeys:
     lockerAzureAccountKey: ""
   locker:
     provider: azure
     azure:
       account: <storage account>
       auth: workload-identity
       workloadIdentity:
         clientId: <client id>     # annotation on the chart's ServiceAccount
   sessionAnalysis:
     azure:
       workloadIdentity:
         clientId: <runner client id>  # optional; defaults to the one above
   ```

In `workload-identity` mode (or `default` with a client id, which opts the pod
into the webhook; in `default` the services still try a configured key first:
key, then SAS socket, then workload identity, then managed identity, so with a
key the webhook wiring is inert, and the chart does not refuse it) the chart adds
`azure.workload.identity/client-id` to the ServiceAccounts it creates
(`serviceAccount.create`, and the session-analysis ServiceAccount) and the label
`azure.workload.identity/use: "true"` to those pod templates
(`locker.azure.workloadIdentity.podLabel: false` to manage it yourself; it never
enters a selector, and a `podLabels` value other than `"true"` is refused). In
`default` without a client id no label is added, so `default` then resolves to a
key or managed identity only. The client id is also rendered as the pod
annotation `agentworkforce.dev/azure-workload-identity-client-id` (the effective
client id: the value, else a manual `azure.workload.identity/client-id` in
`serviceAccount.annotations` / `sessionAnalysis.serviceAccount.annotations`), so
changing it rolls the Deployments and renames the content-addressed Jobs (the
webhook injects `AZURE_CLIENT_ID` only at pod admission). Setting both the value
and a manual annotation on a chart-created ServiceAccount is refused in every
mode, so the chart never overwrites a manual annotation. With `serviceAccount.create: false`, annotate the existing
ServiceAccount yourself. The AKS webhook injects `AZURE_CLIENT_ID`,
`AZURE_TENANT_ID`, `AZURE_FEDERATED_TOKEN_FILE` and `AZURE_AUTHORITY_HOST`; the
chart never renders the first three, renders `AZURE_AUTHORITY_HOST` only when you
set `locker.azure.authorityHost`, and refuses all four in `extraEnv` and
`components.*.env` under workload identity.

With `networkPolicy.enabled`, an Entra mode requires
`networkPolicy.workloadIdentity.to`: the Entra authority (workload identity,
443) or IMDS `169.254.169.254/32:80` (managed identity).

### RBAC

The chart creates no role assignments.

| Workload | Role |
|---|---|
| coordination-advisor, migrate (Locker-only) | Storage Blob Data Contributor |
| session-analysis runner (deletes blob versions) | Storage Blob Data Owner, or Contributor plus a custom role with `Microsoft.Storage/storageAccounts/blobServices/containers/blobs/deleteBlobVersion/action` |

Contributor alone gets 403 `OperationNotAllowedOnAutomaticSnapshot` on version
deletes (verified 2026-12-06). The operator erase and publication GC need the
same role once they are wired for Azure; the sessions-pipeline chart does not
wire them yet.

### Self-check and escape hatch

The services run a storage self-check at startup. `locker.azure.selfCheck: "off"`
skips it; use it only while access is still propagating and remove it once it
works. To roll back, set `locker.azure.auth` back to `""` and restore
`secretKeys.lockerAzureAccountKey` in the same change.

The full guide for the umbrella (ingest edge, search indexer):
[charts/sessions-pipeline/docs/azure-entra-auth.md](https://github.com/AgentWorkforce/infra/blob/main/charts/sessions-pipeline/docs/azure-entra-auth.md).

### Linear plugin runner

`pluginRunner.enabled=false` renders no runner or network policy. An enabled
runner requires a pinned services image containing `SERVICE=plugin-runner`, a
tenant, an HTTPS Control origin, a dedicated Secret, and explicit DNS, HoopDb
and Control egress destinations. The Secret contains only `databaseUrl` for the
`bulls96_plugin_runner` login and `controlBearer` for the same tenant. Control
holds the provider credential.

`pluginRunner.enqueueCompleted` enables the completion outbox in this chart's
session analysis pod. `pluginRunner.liveWrites` defaults to false. Keep the
runner deployed while draining pending external erasure receipts even if
completion enqueueing or live posting has been disabled.
