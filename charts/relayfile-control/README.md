# relayfile-control

Packaging for [relayfile-control](https://github.com/AgentWorkforce/relayfile-control),
the optional Relayfile webhook ingest service and Flows API. It is not part of the
`agent-relay` umbrella. It runs one replica and makes no HA claim. Flows and the
Ingress are off by default, and the chart creates no Secret.

## Install inputs

| Value | Renders | Notes |
| --- | --- | --- |
| `image.digest` | image reference | Required `sha256:<64 hex>`; tags are not accepted |
| `config.relayfileEnabled` | whether `RELAYFILE_BASE_URL` is rendered | On by default. Set `false`, with an empty `config.relayfileBaseUrl`, when there is no Relayfile server: webhooks are acknowledged without writing files. Needs an image with relayfile-control#27 |
| `config.relayfileBaseUrl` | `RELAYFILE_BASE_URL` | http(s) URL; required unless `config.relayfileEnabled` is `false` |
| `config.relaycontrolBaseUrl` | `RELAYCONTROL_BASE_URL` | Required bare http(s) origin |
| `config.publicOrigin` | `RELAYFILE_CONTROL_PUBLIC_ORIGIN` | Required with `flows.enabled`; list it in relay-control's `introspection.audiences` |
| `flows.enabled` | `FLOWS_ENABLED` | Off by default |
| `flows.encryptionKeyId` | `RELAYFILE_CONTROL_ENCRYPTION_KEY_ID` | Required with `flows.enabled` |
| `flows.workerRelaycastUrl` or `flows.relaycastPublicUrl` | `SELFHOST_FLOWS_WORKER_RELAYCAST_URL` or `RELAYCAST_PUBLIC_URL` | One is required with `flows.enabled` |
| `flows.dashboardUrl` | `SELFHOST_DASHBOARD_URL` | Optional; needed for cookie-authenticated browser writes under `/cloud` |
| `flows.storage` | `SELFHOST_FLOWS_STORAGE` | Only `postgres` is offered |
| `existingSecret` | all Secret env | Required; the chart takes no Secret values |

The chart always renders `MIGRATE_ON_START=1` and keeps the admin listener on
`127.0.0.1:3101`. Migrations run before the server listens, under an advisory lock.

`existingSecret` holds these data keys, renamed through `secretKeys.*`:

| Key | Requirement |
| --- | --- |
| `DATABASE_URL` | Required; its own database, for example `relayfile_control` |
| `RELAYFILE_INTERNAL_HMAC_SECRET` | Required; same value as the Relayfile server |
| `RELAYFILE_CONTROL_ADMIN_TOKEN` | Required; a comma list allows rotation |
| `RELAYCONTROL_SERVICE_TOKEN` | Turns on the licence check; leaving it unset disables the licence check. Set `secretKeys.relaycontrolServiceToken: ""` when relay-control does not serve `GET /api/v1/license` (self-hosted relay-control does not); otherwise webhooks get `403 feature_not_licensed` |
| `RELAYCONTROL_INTROSPECT_SECRET` | With Flows; at least 32 bytes |
| `RELAYFILE_CONTROL_BROKER_SECRET` | With Flows; at least 32 bytes, shared with relay-control, different from the introspection secret |
| `RELAYFILE_CONTROL_ENCRYPTION_KEY` | With Flows; 32 bytes as hex or base64 |
| set `secretKeys.previousEncryptionKey` | Optional, with `flows.previousEncryptionKeyId`, during a key rotation |
| set `secretKeys.telemetrySecret` or `secretKeys.runtimeVerifySecret` | Optional; at least 32 bytes; each enables its internal route |
| set `secretKeys.githubWebhookSecret` and the other provider keys | Optional; an unset provider answers `503 ingress_not_configured` |
| set `secretKeys.mcpProviderEventsToken` | Optional; at least 32 bytes, the same value as relay-control's `secretKeys.mcpProviderEventsToken` and different from the other secrets. Publishes verified GitHub and Slack events to relay-control's MCP Events endpoint; needs an image with the publisher |

A render cannot see Secret contents. A missing key stops the pod with
`CreateContainerConfigError`, and an invalid secret stops the server at startup.
The server refuses equal introspection, broker, telemetry and runtime-verify
secrets; the chart refuses two of them naming the same Secret key.

`postgresCa` mounts a private Postgres CA bundle for `sslmode=verify-full`, as in
the `relayhistory` chart.

## Ingress and NetworkPolicy

`ingress.enabled` is off and requires `flows.enabled`, `ingress.webhooks` or
both. With `flows.enabled` it routes `/api/v1/{flows,workers,workflows}` and the
`/cloud/api/v1/...` aliases to this Service. `ingress.webhooks` lists the provider
webhook endpoints to publish (`github`, `slack`, `linear`, `nango`, `hookdeck`):
each adds an Exact `/api/v1/webhooks/<provider>` path and its `/cloud` alias, and requires that
provider's secret key. Providers call these paths from the internet without
signing in, and the service checks each request's signature, so an ALB they must
reach cannot be internal or limited to office CIDRs.

On the shared EKS ALB, leave `ingress.enabled` off. Set `eksIngress.flows` in the
`agent-relay` chart, or `EKS_ALB_RELAYFILE_CONTROL=true` and
`EKS_ALB_RELAYFILE_CONTROL_WEBHOOKS=github,slack` for
`scripts/selfhost/eks-alb-ingress.sh`. Set
`alb.ingress.kubernetes.io/healthcheck-path: /healthz` in `service.annotations`.
When this chart's own Ingress creates the ALB, also set
`alb.ingress.kubernetes.io/ssl-policy` in `ingress.annotations` (as in
[`ci/flows-values.yaml`](https://github.com/AgentWorkforce/infra/blob/main/charts/relayfile-control/ci/flows-values.yaml)): without it the AWS Load
Balancer Controller gives the HTTPS listener `ELBSecurityPolicy-2016-08`, which
still accepts TLS 1.0 and 1.1. The shared-ALB script already sets a TLS 1.3 policy.

`networkPolicy.enabled` defaults to true with restricted egress, so
`networkPolicy.additionalEgress` must admit the database or the render fails.
`networkPolicy.ingressFrom` replaces the same-namespace default, so keep a
`podSelector` peer for relay-control and add the ALB subnets for IP targets.

```sh
helm lint --strict charts/relayfile-control \
  -f charts/relayfile-control/ci/default-values.yaml
```
