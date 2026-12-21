# Self-hosted Relayflows

Status: shipped. `components.relayflows` adds the `relayflows` chart to the
`agent-relay` suite as an opt-in component (off by default). Standalone mode
runs a flow entirely in-cluster. `cloudWorker` mode enrolls against the
suite's own control plane (`relay-control`), which serves the Relayflows worker
protocol once the `flows` feature is selected.

## Wiring

`charts/agent-relay/Chart.yaml` depends on `relayflows` 0.2.5 under the
`components.relayflows` condition. `relayflows.*` values pass through to the
subchart unchanged; `charts/agent-relay/values-gcp.yaml` carries a commented
reference block. Relayfile remains outside the suite.

## What works today: standalone mode

`mode: standalone` (the default) renders a Kubernetes Job — or a CronJob under
`standalone.cron.enabled` — that runs `flows run` (or `flows resume`) entirely
in-cluster. It never contacts a control plane: the Job spec forces
`FLOWS_CLOUD_MIRROR` and `AGENT_RELAY_TELEMETRY_DISABLED` off and the extraEnv
guard reserves those names
(`charts/relayflows/templates/standalone/_jobspec.tpl`).

The operator supplies:

- Exactly one flow source: `standalone.flow.path` inside the image,
  `standalone.flow.content` (chart-managed ConfigMap), or
  `standalone.flow.existingConfigMap` — unless `standalone.resumeRunId` is set.
- An image containing the flow and every harness CLI the flow invokes. The
  stock `node` image only works with `runtimeInstaller.enabled`, which
  npm-installs the pinned `relayflows` runtime at pod start — a bootstrap
  convenience, not a production shape.
- A `ReadWriteOncePod` PVC for the run journal so `flows resume` can take over
  after a node drain or restart.
- Model/provider credentials via `extraEnv`/`extraEnvFrom` (for example an
  ESO-created Secret holding `ANTHROPIC_API_KEY`).

The flow can reach the suite's in-cluster services (`relaycast`,
`relay-control`, `agent-relay-read-api`) over plain ClusterIP service DNS; nothing
in the chart hard-codes those URLs, so credentials and endpoints are passed
explicitly as env. These are fresh-layout examples: existing releases retain
their observed Service names (for example `relaycontrol` or `relay-cloud-api`).
Use those names in endpoint values; see the
[Control/Webapp rename guide](control-webapp-chart-rename.md).

## cloudWorker mode against relay-control

`mode: cloudWorker` renders a long-running Deployment that runs
`agent-relay cloud worker register` (once, persisting registration to the PVC)
then `agent-relay cloud worker start` against `worker.cloudUrl`
(`charts/relayflows/templates/_helpers.tpl` `relayflows.workerScript`). The CLI
speaks the worker assignment protocol, appending every path to `cloudUrl`
(`relay` repo, `packages/cloud/src/worker.ts`):

- `POST {cloudUrl}/api/v1/workers/register` — body `{enrollmentToken, name,
  hostInfo?}`; returns `{workerId, workerToken, heartbeatIntervalMs}`.
- `POST {cloudUrl}/api/v1/workers/{workerId}/heartbeat`.
- `GET {cloudUrl}/api/v1/workers/{workerId}/queue` — SSE stream of `ping`,
  `assignment`, `timeout`, `revoke` events.
- `POST {cloudUrl}/api/v1/workers/{workerId}/assignments/{runId}/ack` and
  `.../status`.
- `GET|HEAD {cloudUrl}/api/v1/workers/{workerId}/assignments/{runId}/storage/
  {objectKey}` — assignment artifacts.

Every post-registration call authenticates with `Authorization: Bearer
{workerToken}`.

`relay-control` serves this family (`relay-control` repo,
`src/flows/routes.ts`), plus `.../assignments/{runId}/cli-credentials`,
`PUT` on assignment storage, `GET /api/v1/workers`, enrollment-token minting
and revocation, and the `/api/v1/flows*` and `/api/v1/workflows/*` run routes.
The same paths answer under `/cloud/api/v1/...`. The routes serve only when
`flows` is selected; otherwise they answer `403 feature_not_enabled`
(relay-control `docs/features.md`).

To run a worker against the suite:

1. Select `flows` in `relay-control.selectedFeatures`. A list is exact: the
   `null` default (with no `SELFHOST_FEATURES` in extraEnv) selects only
   `usage` and `usage_people`, so list those too to keep them (for example
   `[usage, usage_people, flows]`).
   Run artifacts are stored by `relay-control.flows.storage`: `postgres`
   (default, inline) or `gcs` with `relay-control.flows.gcsBucket` through the
   pod's Workload Identity.
2. Set `relay-control.secretKeys.internalToken`. Without it relay-control
   cannot read the workspace runtime environment, and assignments carry no
   workspace env vars or integration tokens (relay-control
   `src/flows/config.ts`).
3. Mint an enrollment token. As an operator with cluster access, no user
   session is needed: run relay-control's operator command (relay-control
   0.5.61 or later; release 2026.12.12 and earlier pin 0.5.49, which lacks
   it). The token goes to a private temporary file and becomes the Secret only
   if minting succeeded, so it is never printed and a failure leaves no empty
   Secret behind. Do not pass `-t` to `kubectl exec`: a terminal mixes its
   output into the token.

   ```sh
   umask 077; tok=$(mktemp)
   kubectl -n <ns> exec deploy/relay-control -- \
     agent-relay-selfhost-worker-enrollment create --workspace <ws> --name <worker> > "$tok" \
     && grep -q '^sh_wrk_enr_' "$tok" \
     && kubectl -n <ns> create secret generic relayflows-enrollment \
          --from-file=AGENT_RELAY_WORKER_ENROLLMENT_TOKEN="$tok"
   rm -f "$tok"
   ```

   `deploy/relay-control` is the Deployment on a fresh layout (the GCP and EKS
   profiles set `relay-control.fullnameOverride: relay-control`); an existing
   release may keep another name (`kubectl -n <ns> get deploy`, and the
   [rename guide](control-webapp-chart-rename.md)).

   `agent-relay-selfhost-worker-enrollment workspaces` lists workspace ids and
   names; `list` and `revoke` manage unused tokens. A signed-in workspace
   owner or admin can instead call `POST /api/v1/workers/enrollment-tokens`
   (body `{name?, tags?, expiresInMinutes?}`). Either way the token is
   single-use and expires after 60 minutes by default (1–10080 minutes); the
   HTTP response also carries ready-made `register` and `start` commands, and
   `DELETE /api/v1/workers/enrollment-tokens/{id}` revokes an unused token.
4. Put the token in the Secret named by `relayflows.credentials.existingSecret`
   (key `AGENT_RELAY_WORKER_ENROLLMENT_TOKEN`) and set `relayflows.mode:
   cloudWorker`.
5. Point `relayflows.worker.cloudUrl` at the control plane over HTTPS, such
   as the suite's public API URL; the chart default is the hosted Agent Relay
   Cloud URL. The worker's bearer token and every assignment payload
   (workspace env vars and integration tokens) travel on this link.
   The in-cluster HTTP Service (`relay-control` on a fresh layout, or the
   retained Service name on an existing release; see the
   [rename guide](control-webapp-chart-rename.md)) is allowed only when the
   whole worker-to-relay-control path is encrypted below HTTP, for example
   node-to-node encryption or a service mesh enforcing mTLS between the two
   pods. A network that is only trusted is not enough.
   Egress: with `relayflows.networkPolicy.enabled`, setting
   `relayflows.networkPolicy.egress` replaces the default port-443 rule; only
   DNS stays allowed. The custom list must allow the relay-control pods and
   every HTTPS destination the worker still needs: model and provider APIs,
   and the npm registry when `runtimeInstaller.enabled`. Otherwise the
   worker cannot reach registration.

To check a worker end to end without a user session, start a run from the
relay-control pod (relay-control 0.5.62 or later):

```sh
kubectl -n <ns> exec -i deploy/relay-control -- \
  agent-relay-selfhost-flows run --workspace <ws> --file - --wait < hello.yaml
```

`--file -` reads the flow from stdin, so pass `-i`, never `-t`. The same
command's `workspaces`, `workers`, `flows`, `runs`, `status [--logs]` and
`cancel` inspect workspaces, workers and runs. The run is queued through the
same path as `POST /api/v1/workflows/run`, so it gets the workspace's saved
variables (model keys) and integrations, as a dashboard run does.

Through the GKE ingress, the long-lived queue stream relies on the api
BackendConfig timeout (`gkeIngress.backends.api.timeoutSec`, default 3600);
keep `relay-control.flows.queuePingMs` below every proxy idle timeout in front
of the API.

Integrations: hosted Agent Relay brokers provider OAuth through Nango;
relay-control replaces that with bring-your-own OAuth apps. Configure each
provider under `relay-control.integrations.<provider>.existingSecret` (client
ID and secret from an existing Secret) and register
`<publicUrl>/api/v1/integrations/oauth/callback` in each provider app. A
provider without an entry tells users their administrator must configure it.
Newer relay-control builds add a GitLab provider; it is in the relay-control
build pinned by release `agent-relay-2026.12.11` and later, not 2026.12.10.

## Security model

- No credentials in values. The worker enrollment token comes from
  `credentials.existingSecret` (key `credentials.existingSecretKey`, default
  `AGENT_RELAY_WORKER_ENROLLMENT_TOKEN`). Setting
  `credentials.enrollmentToken` instead renders a chart-managed Secret — the
  only Secret material this suite renders, and the proof render asserts none
  (`ci/agent-relay/render.sh`), which stays true while
  `components.relayflows` is off or `existingSecret` is used.
- The enrollment token is one-time: the env ref is `optional: true` so the
  spent Secret may be deleted after first registration; registration state
  (`cloud-workers.json` with the durable `workerToken`) lives on the PVC under
  `AGENT_RELAY_HOME`.
- Worker identity is pinned: `worker.name` plus `worker.cloudUrl` must stay
  stable while reusing a PVC, and the Deployment uses `Recreate` so one worker
  identity is never consumed concurrently.
- Standalone pods run unprivileged (`runAsNonRoot`, read-only rootfs, dropped
  capabilities), automount no service-account token, and keep hosted
  publication and telemetry disabled by default.
- The `workerToken` is a bearer credential scoped to one worker identity; the
  queue stream and assignment status/storage calls authorize nothing broader.

## Enabling

```yaml
components:
  relayflows: true
relayflows:
  mode: standalone
  image:
    repository: <registry>/<project>/relayflows-flows
    tag: "<immutable tag>"
  runtimeInstaller:
    enabled: false
  standalone:
    flow:
      path: /opt/flows/example.flow.ts
```

See the cloudWorker section above for the worker values and
`self-hosted/requirements.yaml` (`opt.agent-relay.relayflows`,
`opt.relayflows.*`, `req.relayflows.*`) for the full requirement model.
