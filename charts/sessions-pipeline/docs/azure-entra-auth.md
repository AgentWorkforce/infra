# Azure Blob authentication: Shared Key, SAS socket and Microsoft Entra

This covers the `sessions-pipeline` chart's Azure Blob Locker readers and
writers: the ingest edge (`ingestEdge`, SERVICE=session-ingest), the search
indexer (`searchIndexer`, SERVICE=session-pipeline-consumer and its bootstrap
Jobs) and the bundled worker (`worker.*`, see the
[sessions-pipeline-worker README](https://github.com/AgentWorkforce/infra/blob/main/charts/sessions-pipeline-worker/README.md)).
Every component picks its own mode; they do not have to match.

## Modes

`<component>.locker.azure.auth` renders `LOCKER_AZURE_AUTH`:

| Value | Credential | Key (`locker.existingSecret` / `worker.secretKeys.lockerAzureAccountKey`) |
|---|---|---|
| `""` (default) | Shared Key; no mode rendered, output unchanged | required |
| `shared-key` | Shared Key, mode pinned | required |
| `workload-identity` | Entra, AKS workload identity | **refused**: remove it |
| `managed-identity` | Entra, the node's or pod's managed identity (IMDS) | **refused**: remove it |
| `default` | the services choose: a configured key, then a SAS socket, then workload identity env, then managed identity | optional |
| `sas-socket` | operator-delivered SAS lease socket | refused (unchanged) |

An explicit Entra mode with a key is refused by the services
(`azure_auth_conflict`), so the chart fails at render time. Switching an
existing install from Shared Key to Entra means removing the key setting
(`ingestEdge.locker.existingSecret: ""`, `searchIndexer.locker.existingSecret`
unset, `worker.secretKeys.lockerAzureAccountKey: ""`, no
`worker.sessionAnalysis.azure.accountKeySecret`). Do not keep the key "just in
case" next to an Entra mode.

With `workload-identity`, `managed-identity` or keyless `default` the
component's `locker.credentials.mode` may be `secret` or `podIdentity`; no
storage Secret is read either way. A `managed-identity` ingest edge in
`podIdentity` mode needs no named ServiceAccount (IMDS uses the node identity).

Optional passthrough, rendered only when set: `locker.azure.tokenScope`
(`AZURE_STORAGE_TOKEN_SCOPE`, an https resource ending `/.default`),
`locker.azure.authorityHost` (`AZURE_AUTHORITY_HOST`, sovereign clouds only, when
the webhook does not set it) and `locker.azure.selfCheck: "off"`
(`AZURE_STORAGE_SELF_CHECK`). `locker.endpoint` still selects a private endpoint.

## Workload identity on AKS

1. Enable the OIDC issuer and workload identity on the cluster
   (`az aks update --enable-oidc-issuer --enable-workload-identity`).
2. Create a user-assigned managed identity per workload (or share one), grant it
   the role below on the storage account (or container), and add a federated
   credential for each ServiceAccount:
   `az identity federated-credential create --identity-name <mi> --resource-group <rg> --name <name> --issuer <oidc issuer url> --subject system:serviceaccount:<namespace>:<serviceaccount> --audience api://AzureADTokenExchange`.
3. Set the values:

   ```yaml
   ingestEdge:
     createServiceAccount: true
     serviceAccountName: session-ingest-edge
     locker:
       existingSecret: ""
       azure:
         auth: workload-identity
         workloadIdentity:
           clientId: <managed identity client id>
   searchIndexer:
     serviceAccount: { create: true, name: agent-relay-search-indexer }
     locker:
       azure:
         auth: workload-identity
         workloadIdentity: { clientId: <client id> }
   ```

The chart then annotates each ServiceAccount it creates with
`azure.workload.identity/client-id`, labels the pods
`azure.workload.identity/use: "true"` (turn the label off with
`workloadIdentity.podLabel: false` if you add it yourself) and renders the
client id as the pod annotation
`agentworkforce.dev/azure-workload-identity-client-id`, so a client id change
rolls the pods (the webhook injects `AZURE_CLIENT_ID` only at admission). The
same applies to `default` with a client id (`workloadIdentity.clientId`, or for
the search indexer a manual `azure.workload.identity/client-id` in
`serviceAccount.annotations`): the pod is opted into the webhook. In `default`
the services still try a configured key first (key, then SAS socket, then
workload identity, then managed identity), so with a key configured the webhook
wiring is inert; the chart does not refuse that combination. `default` without a
client id gets no label and resolves to a key, a SAS socket or managed identity
only. The rollout annotation always carries the effective client id (the value,
else the manual ServiceAccount annotation), and the output-facts Job name hashes
it. Setting both the value and a manual annotation is refused in every mode, so
the chart never overwrites a manual annotation. The AKS webhook
injects `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_FEDERATED_TOKEN_FILE` and
`AZURE_AUTHORITY_HOST`; the chart never renders the first three, renders
`AZURE_AUTHORITY_HOST` only when you set `authorityHost` (sovereign clouds), and
refuses all four in the search indexer's `extraEnv`. The pod label never enters a Deployment selector.

When the chart does not create the ServiceAccount
(`ingestEdge.createServiceAccount: false`, `searchIndexer.serviceAccount.create: false`),
annotate the existing one yourself:
`kubectl annotate serviceaccount <name> azure.workload.identity/client-id=<client id>`.
`workload-identity` always needs a named ServiceAccount.

The read API (`sessionReadApi`, the session-read-api chart) takes its Locker
settings through `sessionReadApi.extraEnv` and is checked against its own
`LOCKER_AZURE_AUTH`: `managed-identity` without `LOCKER_AZURE_ACCOUNT_KEY` (a key
next to it is refused), `sas-socket` with the lease socket, `default` (key optional),
or a key from a secretKeyRef. With a `sas-socket` ingest edge the reader must stay
keyless (`sas-socket` or `managed-identity`). **`workload-identity` is refused for the
read API** (`ingest-edge.yaml` fails the render), because the session-read-api chart
cannot yet render the `azure.workload.identity/use` pod label or the ServiceAccount
client-id annotation; adding them outside the chart does not change that. Use
`managed-identity`, `sas-socket`, or `shared-key` with the account key from a
`secretKeyRef` (`LOCKER_AZURE_ACCOUNT_KEY`; `shared-key` without it fails the
render) for the read API until that chart gains the wiring.

## RBAC

The chart creates no Azure role assignments.

| Workload | Role on the storage account / container |
|---|---|
| ingest edge, search indexer, coordination-advisor (Locker-only services) | Storage Blob Data Contributor |
| read API | Storage Blob Data Reader |
| session-analysis runner, operator erase (`SESSION_ERASE_AZURE_*`), publication GC | Storage Blob Data Owner, or Storage Blob Data Contributor plus a custom role with the data action `Microsoft.Storage/storageAccounts/blobServices/containers/blobs/deleteBlobVersion/action` |

Contributor alone returns 403 `OperationNotAllowedOnAutomaticSnapshot` on blob
version deletes (verified 2026-12-06).

## Startup self-check and escape hatch

The services run a storage self-check at startup. `locker.azure.selfCheck: "off"`
(`AZURE_STORAGE_SELF_CHECK=off`) skips it on that component; use it only as an
escape hatch, for example while a private endpoint or role assignment is still
propagating, and remove it once access works. To roll back from Entra, set
`locker.azure.auth` back to `""` (or `shared-key`) and restore the key Secret
settings in the same change. Also remove `workloadIdentity.clientId` (and any
`azure.workload.identity/client-id` ServiceAccount annotation you added): the
chart refuses `workloadIdentity.clientId` unless the mode is `workload-identity`
or `default`, so a rollback to `""`/`shared-key` that keeps it fails to render.

## NetworkPolicy

The worker chart's NetworkPolicy requires `networkPolicy.workloadIdentity.to`
in an Entra mode: allow the Entra authority (workload identity, HTTPS 443) or
IMDS `169.254.169.254/32:80` (managed identity).

## Not wired by this chart

The operator session erase (`SESSION_ERASE_AZURE_*`), publication
(`INGEST_PUBLISH_AZURE_*`), the native consumer and alleyoop still refuse
`ingestEdge.locker.provider=azure`.
