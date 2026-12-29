# relaygate (optional governance gate)

[relaygate](https://github.com/AgentWorkforce/relaygate) sits between agents and
Relaycast/Sessions. Agents register into a **group** with an enrollment key;
every request is checked against owner/group/other **mode bits**; writes that
cross a group boundary or leave through an external stream (a Slack thread, a
knowledge base) go through a **classifier** (rules, plus an optional Claude
model). Denials never reach upstream. It is part of the agent-relay umbrella
(`components.relaygate`), off by default; the install guides for GKE, EKS and
AKS turn it on in [sessions-only](#built-in-sessions-only) mode. It can also
run as its own release.

> **Status: build 2.** Registration, mode checks and ACLs, the classifier,
> `/v1/check` and the audit log, plus proxies in front of Relaycast (REST
> allowlist and `/v1/node/ws`) and Sessions (`/sessions`). Isolation holds only
> when agents can reach Relaycast and Sessions **through relaygate alone**:
> turn the proxies on (`proxy.relaycastUrl`, `proxy.sessionsUrl`) and
> enforce it by narrowing Relaycast's and Sessions' own NetworkPolicies to the
> gate (below, or with one switch: [Gate-only](#gate-only-one-switch)), or keep
> regulated agents in their own install.

![Slack app and relaygate](diagrams/slack-relay-relaygate.png)

([SVG](diagrams/slack-relay-relaygate.svg) · source [slack-relay-relaygate.mmd](diagrams/slack-relay-relaygate.mmd) · one message end to end: [slack-relay-flow.png](diagrams/slack-relay-flow.png))

| Who | Group | May | May not |
| --- | --- | --- | --- |
| Pit agents (Slack thread agents, pit workers) | 22 | read and write pit streams and Slack threads; read local sessions | write into local inboxes or sessions |
| Local agents (laptops, editors) | 11 | write into pit inboxes; read and write local streams | read anything in the pit; post to Slack |
| The Slack bridge (router) | 22 | post to `slack:` streams after `/v1/check` | post anything the classifier denies |

Mode bits follow the filesystem: owner/group/other × read/write. Every
default stream is `660` (owner and group only) plus an explicit **ACL** for
each cross-group grant; there is no catch-all, so a stream no default matches
is private to its owner's group:

| Streams | Owner group | ACL |
| --- | --- | --- |
| `relaycast:channel/`, `relaycast:inbox/local-` | 11 | pit (22) may read |
| `relaycast:channel/pit-`, `relaycast:inbox/pit-`, `relaycast:inbox/slack-` | 22 | local (11) may write |
| `slack:`, `kb:` | 22 | none; classified |
| `relaycast:agent/` (the agent directory) | 22 | none; mode `040`: the pit sees every agent, and seeing grants no write |

Enrollment keys decide an agent's group at registration; give each a name
prefix matching its streams (`local-`, `pit-`, `slack-`) so a key can't take
another group's names. Guests (another company's agents) get their own group,
`guest: true`, an `expiresAt`, and a ceiling (`ceilings: [{gid: 44, never:
[22]}]`) that no ACL can override. A 403 can change after an ACL change
(`PUT /v1/streams/{id}`).

```yaml
# relaygate-values.yaml (Anthropic: use a zero-data-retention key where regulated data may be classified)
image:
  digest: sha256:<published digest>
policy:
  enrollmentKeys:
    # sha256 of each key only; the keys go to the clients that register
    - { id: local, gid: 11, sha256: "<sha256 of the local key>", namePrefix: "local-" }
    - { id: pit, gid: 22, sha256: "<sha256 of the pit key>", namePrefix: "pit-" }
    - { id: slack-bridge, gid: 22, sha256: "<sha256 of the bridge key>", namePrefix: "slack-" }
  classifier:
    model: { enabled: true, model: claude-opus-5-5, effort: low, timeoutMs: 8000 }
secrets:
  anthropicApiKey: { name: relaygate-anthropic, key: api-key }   # only with the model classifier
```

```sh
openssl rand -hex 32 | tee bridge.key | tr -d '\n' | shasum -a 256   # the sha256 goes in the policy
helm upgrade --install relaygate charts/relaygate -n agent-relay -f relaygate-values.yaml
```

The default policy groups agents as **11 local** and **22 pit**, gives `slack:`
and `kb:` streams to the pit (mode 660, classified), and ships two rules (US
SSNs, prompt injection). One replica: the audit log and registrations are
SQLite on the gate's PVC.

Clients: [slack-relay](self-hosted-slack-relay.md#governance-with-relaygate-optional)
takes `relaygate.url` and the bridge key. With the proxy below, agents reach
Relaycast and Sessions only through the gate and need no Relaycast credential
of their own (Relaycast should then accept traffic only from the gate, by
NetworkPolicy).

## Private adoption during direct reads

Set `relaygate.privateAdoption: true` in the umbrella or `privateAdoption: true`
in the standalone chart. The default is false. This adds an ingress-only
NetworkPolicy selecting this release’s Relaygate pods. It grants no ingress
on any port and leaves outbound access unchanged. Gate-only mode is incompatible.
Use this only while clients and uploads bypass Relaygate and no other client
needs its main listener.

1. Install isolation first with admin disabled. Verify NetworkPolicy enforcement,
   including during pod startup. Check that no other policy grants access to
   the selected pods. Node traffic and authorized Kubernetes port forwarding
   need separate controls. Stop if enforcement or access controls are uncertain.
2. Confirm a previously reachable untrusted client can no longer reach port 8080
   through either the Service or the pod IP. Verify readiness and operator-only
   access via a localhost-bound pod port-forward. Keep the endpoint off public routes.
3. Only after these checks, supply the approved admin Secret reference in a
   separate change. Keep isolation enabled throughout adoption.
4. Pause uploads on every direct path and freeze membership changes. Drain
   in-flight writes and wait until accepted uploads appear in the reader.
   Run the final adoption pass during this freeze. Reconcile all pages against
   the accepted inventory and verify that every session is already owned on
   a repeat pass. Stop on any gap, error, or ambiguous uploader.
5. Keep the freeze in place. Remove the admin reference and verify the
   replacement pod has no admin token or active admin endpoint before
   removing isolation. Never roll back directly to a revision with admin
   enabled and isolation disabled.
6. Switch traffic to the gate, confirm direct uploads are blocked, and verify
   existing sessions are visible to the intended readers before resuming
   uploads and membership changes. If direct writes resume before cutover,
   repeat the freeze, drain, and adoption checks under isolation.

### First-claim verification

For relaygate v0.1.6 or later, set `relaygate.secrets.claimCheckToken`
to a Secret reference with `name` and `key` if the reader rejects upload
credentials. Store one read service token per workspace in the referenced
key, separated by commas. The gate uses these only when checking first
claims. Keep them separate from the upload fallback and the admin Secret.
Verify each workspace before switching traffic. Roll the pod when rotating
the tokens. The default chart image (v0.1.8) runs this check, so an install
whose reader rejects upload credentials must set the token before it takes
that image: without one, a first upload of a new session answers
`503 relaygate_unavailable` (`claim_check_unavailable`). With
`global.relaygate.gateOnly.enabled`, the agent-relay chart refuses to render
until the token's Secret is named. `relaygate.claimCheck: "off"` renders
`SESSIONS_CLAIM_CHECK=off` instead, lifts that requirement and stops mounting
the token Secret even where an overlay names it; a session
already in Sessions with no owner in relaygate then goes to whoever uploads
to it first, so use it only where every session was adopted or none exist.

### Internal HTTPS for Control introspection

The listener and additional trust mounts default to off. The following
umbrella example assumes the Control Service is named `relay-control`, the
namespace is `agent-relay` and the cluster domain is `cluster.local`.
Replace the service and namespace in both URLs to match the release.
Keep the existing Control credentials, public audience, policy URL and
public ingress settings. Pin an image that supports Control's internal
TLS listener before applying the first step.

1. Provision a dedicated, versioned Kubernetes TLS Secret with `tls.crt`
   (server certificate and intermediate chain) and `tls.key`. Its DNS SAN
   must cover `relay-control.agent-relay.svc.cluster.local`. Only the
   Control API mounts these files. Enable the listener first and wait for
   all API replicas to roll out.

   ```yaml
   relay-control:
     introspection:
       tlsSecret: control-introspection-v1
     networkPolicy:
       enabled: true
   ```

   The ClusterIP Service gains TCP 8443. No new public route is created.
   The ingress rule selects same-namespace pods with the standard
   relaygate or ingest-edge labels and defaults to the current Helm
   release. For separate installs, set `introspection.gateRelease` and
   `introspection.ingestRelease` on Control to the client Helm release
   names (for example `relaygate` and `sessions-pipeline`). Keep the
   relaygate workload name unchanged. Never share the server Secret
   with ingress, OAuth integrations or client credentials. Verify
   that the cluster enforces NetworkPolicy, no additional policy allows
   other callers, and caller egress permits this connection. From an
   authorized pod verify the chain and DNS name on port 8443 before
   switching clients. The existing HTTP probes do not test TLS.

2. Provision a versioned ConfigMap containing only the public trust bundle
   in `ca.crt`. Keep the listener values and add each client independently.

   ```yaml
   relaygate:
     control:
       caConfigMap: control-public-ca-v1
       introspectUrl: https://relay-control.agent-relay.svc.cluster.local:8443/internal/v1/auth/introspect
   sessions-pipeline:
     ingestEdge:
       relaycontrol:
         caConfigMap: control-public-ca-v1
         url: https://relay-control.agent-relay.svc.cluster.local:8443
   ```

   Gate needs the full introspection path. Ingest appends it to the bare
   origin. Both derive the sibling shepherd endpoint from that path.
   Gate also derives the membership endpoint. Verify ordinary and shepherd
   calls on the new URLs without logging credentials or caller tokens.
   The listener does not disable existing HTTP callers.

   Node and Bun load `NODE_EXTRA_CA_CERTS` at process startup. Trust applies
   to the entire client process, so restrict write access to these ConfigMaps.
   When ingest analytics uses a custom CA, combine both public CA chains
   in one `ca.crt` and point `ingestEdge.analytics.caConfigMap` and
   `ingestEdge.relaycontrol.caConfigMap` at the same bundle with
   `ingestEdge.analytics.caKey: ca.crt`. The PostgreSQL CA remains on its
   separate mount. Keep private keys out of ConfigMaps and Helm values.

For CA rotation, first deploy a versioned bundle trusting both chains,
then switch the versioned server Secret and verify all replicas before
removing the old CA from a new bundle. To roll back, restore the clients'
previous protected transport and trust settings before removing the
listener. If no protected transport remains, disable History first.

### Optional shepherd history delivery

Both switches default to false. The chart upgrade keeps the existing images.
Before enabling either switch, pin compatible Control, relaygate and
sessions-pipeline services images. Verify first-claim checks with the existing
`relaygate.secrets.claimCheckToken` Secret reference. Set
`relaygate.control.introspectUrl` to the Control endpoint ending in
`/internal/v1/auth/introspect`. The gate uses the sibling
`/internal/v1/auth/shepherd-history-introspect` endpoint. Keep the ingest
edge's Control setting as a bare origin. Keep the usual introspection
credential for ordinary requests.

Before enabling History, verify transport protection for the gate credential
and caller token on the internal gate-to-Control hop. Use HTTPS with
certificate verification or an authenticated, encrypted transport such as
a service mesh enforcing mutual TLS. Permit an HTTP introspection URL only
inside that protected transport. Public Sessions TLS ends at the public edge.
Protect the ingest-to-Control redemption hop as well. See
[internal HTTPS for Control introspection](#internal-https-for-control-introspection)
for the built-in TLS option.

Provision two dedicated, independently generated credentials through the
approved Secret provisioning process. Each must be at least 32 printable
non-space ASCII characters and different from the general introspection
credential. Never put credential values in Helm or Git. Use distinct,
versioned Secret names. The gate credential authorizes only the gate check.
The ingest credential authorizes only redemption. Control needs both on
its API container. Do not use `extraEnv`, which also reaches migrations.

First follow the [Control shepherd setup](../charts/relay-control/README.md#repository-shepherds-and-github-read-access).
Configure hosted MCP OAuth with a public HTTPS URL and set
`relay-control.mcpEvents.enabled=true` and `relay-control.mcpEvents.pump.enabled=true`.
Merge these references into the existing Control settings, preserving
approved bindings, GitHub settings and MCP events configuration. Keep
capture off until all compatible services have rolled.

```yaml
relay-control:
  shepherds:
    bindings: { name: repo-shepherds-v1, key: bindings.json }
    history:
      gateSecret: { name: shepherd-history-gate-v1, key: secret }
      ingestSecret: { name: shepherd-history-ingest-v1, key: secret }
```

After the compatible images are running, keep both switches off while
updating the active gate policy. Append the rule below in the source the
gate actually uses. Preserve the other entries and substitute the verified
pilot user, workspace and authorized session group.

- For an inline policy, edit `relaygate.policy.controlPrincipals`. Helm
  replaces the entire list.
- With `relaygate.existingConfigMap`, update the policy in the referenced
  ConfigMap through its owning deployment process and verify the reload.
- With `global.relaygate.controlPolicy.pull=true`, publish the policy through
  Control and verify that the gate applies the signed version. Keep capture
  disabled if that version of Control cannot represent the new kind.

Use the same source when removing the rule during rollback.

```yaml
- match:
    kinds: [shepherd]
    as: [person]
    userIds: ["11111111-1111-4111-8111-111111111111"]
    workspaceIds: ["22222222-2222-4222-8222-222222222222"]
  gid: 11
```

A rule without an explicit `shepherd` kind never admits a shepherd batch,
even when the user and workspace match. Verify the rule with Explain using
`kind: shepherd` before setting these umbrella values.

```yaml
relaygate:
  shepherdHistory: true
  secrets:
    shepherdHistorySecret: { name: shepherd-history-gate-v1, key: secret }
sessions-pipeline:
  ingestEdge:
    shepherdBatch: true
    shepherdSecret: { name: shepherd-history-ingest-v1, key: secret }
```

Only relaygate gets `RELAYGATE_SHEPHERD_HISTORY=1`. Only the ingest-edge
server gets `RELAYHISTORY_SELFHOST_SHEPHERD_BATCH=true`. Check that
`RELAYGATE_SHEPHERD_HISTORY_SECRET` is a required Secret key reference on
the gate and Control API only. Check `RELAYHISTORY_SELFHOST_SHEPHERD_SECRET`
on the ingest edge and Control API only. The umbrella checks reference
agreement when both sides are configured. Standalone installs must check
this explicitly. Helm cannot inspect the credential bytes.

The existing public
`POST /v1/delivery/batches` route goes through relaygate. Its HTTPS origin
must equal both `relaygate.control.sessionIngestAudience` and the ingest
edge's history origin, and the host must be in `relaygate.proxy.sessionsHosts`.
Verify a pinned chat receives a durable HTTP 200 receipt for one history
record. HTTP 202 means queued. A 422 is permanent and must never trigger
automatic replay. To roll back, disable the chat's history sync in Control,
then set both switches to false. Remove `relay-control.shepherds.history`
once capture is off. For rotation, disable capture, roll all three services
onto fresh versioned references, verify the rollout and re-enable capture.
On rollback remove the shepherd rule and
verify the remaining policy loads before downgrading relaygate. Older
images reject the new kind.

## Built in: sessions-only

The umbrella deploys relaygate and routes `history.*` through it on every
edge it renders: GKE (`gkeIngress`), EKS (`eksIngress`, the ALB) and AKS
(`traefikIngress`, Traefik). One switch, one model for all three:

```yaml
global:
  relaygate:
    gateOnly:
      enabled: true
      scope: sessions   # all: Relaycast (cast.*) through relaygate as well
components:
  relaygate: true
```

**Sessions-only** (`scope: sessions`) means:

- the history host sends only relaygate's Sessions routes to relaygate and
  denies everything else at the edge (`/internal` and `/admin` explicitly);
- the Sessions reader and the ingest edge admit only relaygate
  (NetworkPolicy), so uploads and reads are checked against the policy;
- relay-control reads Sessions through relaygate's internal listener
  (`SESSION_READ_API_URL=http://<relaygate>-sessions.<ns>.svc.cluster.local:8081`),
  so dashboard and MCP reads are mapped to groups by `policy.controlPrincipals`;
- Relaycast is untouched: the cast host, Relaycast's NetworkPolicy and its
  ingress render as without the gate, Control does not set
  `SELFHOST_RELAYGATE_PUBLIC_URL`, `relaygate.proxy.relaycastUrl` is optional
  and `slack-relay.relaygate.url` is not required. CLI, desktop, Chief and
  other direct Relaycast clients keep working.

`scope: all` is the [gate-only](#gate-only-one-switch) mode below: the cast
host goes through relaygate too. Every gate-only check below applies to both
scopes except the Relaycast ones.

It needs agent-relay chart **0.7.77 or later**. The install guides keep their
pinned releases and describe it as the recommended next step once the release
carries that chart. On EKS the attested pull-based upgrade also needs a release
whose signed image inventory pins relaygate (agent-relay-2026.11.19 and earlier do not; a later release lists it once relaygate is approved in `self-hosted/customer-images.yaml`).

The example values per platform (release name `agent-relay`):

| Platform | Edge | Example values |
| --- | --- | --- |
| GKE | `gkeIngress`: the history host goes to a `<gkeIngress.name>-gate` NEG Service on the relaygate pods (BackendConfig health check `/healthz`) | [`charts/agent-relay/values-gcp-relaygate.yaml`](../charts/agent-relay/values-gcp-relaygate.yaml), a profile after `values-gcp-native.yaml`; site values in the GCP guide, step 11 |
| EKS | `eksIngress` (render the ALB from the release; `scripts/selfhost/eks-alb-ingress.sh` has no gate mode): the history host goes to the relaygate Service, ALB health check `/healthz` | [`charts/agent-relay/values-eks-relaygate.yaml`](../charts/agent-relay/values-eks-relaygate.yaml) |
| AKS | `traefikIngress` (the release-rendered form of `docs/azure-install/ingress.yaml`): the history host goes to the relaygate Service; denials go to the endpoint-less `edge-deny` Service (Traefik 503) | [`docs/azure-install/relaygate-values.yaml`](azure-install/relaygate-values.yaml), after the guide's `values.yaml`; AKS guide step 8b |

helm refuses to render until each file's REQUIRED values are set (the history
host, the dashboard origin and your `controlPrincipals`), and names what is
missing. The relaygate chart pins the published relaygate image by digest
(recorded in `self-hosted/customer-images.yaml`); override `relaygate.image`
only with your mirror of it. `charts/agent-relay/ci/gate-sessions-{gke,eks,aks}-values.yaml`
are complete render examples.

History routes relaygate serves on the history host: `/v1/sessions`,
`/v1/delivery` (batches, limits, admission, sessions/selection, records) and
`/v1/digest` (Prefix; plus `/v1/relayfacts` and `/v1/coordination` unless
`relayfactsRoutes` is `false`), and `/v1/events`, `/v1/ingest`, `/v1/auth/token/refresh`,
`/v1/auth/token/revoke`, `/v1/onboarding/heartbeat`, `/v1/upload-consent` and `/v1/session-intel/work-groups`
(Exact). relaygate refuses any child it does not proxy with
`404 relaygate_route_not_proxied`; `/v1/delivery/records` and `/v1/digest/*`
are aggregate reads, allowed only to `policy.sessionAggregates` groups.
Everything else on that host is denied at the edge, `/internal` and `/admin`
included. Revoke, admission, upload consent, sessions/selection and records
need relaygate #23 or later; digest needs #21 or later. On an older image those
paths answer `relaygate_route_not_proxied`, no worse than the edge deny.

Limits, until the images named here ship:

- **`readerKinds` in `controlPrincipals` with scope sessions needs
  `relay-control.services.sessionReadMintIncludeReaderKind: true` and
  relay-control 0.5.38 or later.** By default relay-control puts the reader
  kind on read-token mints only when `SELFHOST_RELAYGATE_PUBLIC_URL` is set,
  which scope sessions leaves unset (it belongs to the Relaycast gate), and
  relaygate fails closed, so a rule with `readerKinds` matches no dashboard
  read. The key renders `SESSION_READ_MINT_INCLUDE_READER_KIND` (read in
  relay-control `src/config.ts`, `loadSessionReadMintIncludeReaderKind`, since
  0.5.38 / main 707fe5cd):
  - unset (default): nothing renders; Control sends `reader_kind` exactly when
    `SELFHOST_RELAYGATE_PUBLIC_URL` is set (gate-only scope all);
  - `true`: always sent. The chart refuses it without gate-only, because only
    relaygate's Sessions listener (the `SESSION_READ_API_URL` gate-only renders)
    accepts it: relaygate reads and strips the field, and the read API's strict
    mint schema refuses it;
  - `false`: never sent, even with scope all (then no rule may use `readerKinds`).

  **The chart's pinned relay-control image is older than 0.5.38, so the key does
  nothing until that pin moves** (older images ignore the variable). Until
  then, keep `readerKinds` out of the policy.
- **Rules on `roles` need the role on read tokens:** set
  `relay-control.services.sessionReadMintIncludeRole: true` (renders
  `SESSION_READ_MINT_INCLUDE_ROLE=true`; off by default). Without it, list
  admins by `emails` or `userIds`, as the examples do.
- **`global.relaygate.controlPolicy` stays off:** no relay-control image reads
  its settings yet.
- **`/v1/relayfacts` and `/v1/coordination`** are routed (Prefix) to relaygate
  on every edge unless `global.relaygate.gateOnly.relayfactsRoutes: false`
  (on by default; with `false` they are denied at the edge). The relaygate
  image the chart pins (relaygate #49, 8d0e6897, or later) proxies them; an
  external relaygate on an older image answers
  `404 relaygate_route_not_proxied` after authentication, so set `false`
  there. relaygate serves `GET /v1/relayfacts`, `GET /v1/relayfacts/<topic>`,
  `GET /v1/coordination/overlaps`, `GET /v1/coordination/advisories` and
  `POST /v1/coordination/advisories/<id>/ack`, each only for a caller who can
  read every session (otherwise `403 relaygate_denied`). The read API still
  answers `501 relayfacts_disabled` until it enables the feature.
- relay-control's health check calls `GET /healthz` on its
  `SESSION_READ_API_URL`, so relaygate's internal listener must answer it
  without credentials.
- The isolation holds only on a cluster that enforces NetworkPolicy (GKE
  Dataplane V2 or the NetworkPolicy add-on, the EKS VPC CNI with network policy
  on, AKS with the Cilium dataplane as in the AKS guide). Elsewhere public
  clients still go through relaygate, but a pod in the cluster can reach the
  reader directly.

Turn it on for an existing install in this order: deploy a relaygate image with
Control-principal mapping, prepare the policy, then upgrade with the example
values and [adopt the existing sessions](#existing-sessions-adopt-them-once)
(dry run first). Sessions uploaded before the switch are invisible through the
gate until they are adopted.

## Upstream verification (off by default)

NetworkPolicy keeps other pods away from the Sessions reader and ingest edge
only on a cluster that enforces it. Upstream verification makes the services
themselves accept only requests relaygate signed: relaygate adds a short-lived
Ed25519 assertion (header `X-Relaygate-Assertion`, token
`v1.<base64url-json>.<base64url-signature>`) to every request it proxies, and
the reader and ingest edge verify it. relaygate alone holds the private key;
the verifiers get only public keys.

```yaml
global:
  relaygate:
    upstreamAuth:
      enabled: true                                       # relaygate signs
      privateKey: { name: relaygate-upstream, key: private-key-1 } # base64 PKCS#8 DER
      kid: k1
      ttlSeconds: 30                                      # 5 to 60
      verify:
        mode: "log"                                       # off | log | enforce
        publicKeys:                                       # base64 SPKI DER, one Secret or ConfigMap
          configMapName: relaygate-upstream-public
          currentKey: public-key-1
          currentKid: k1
          # previousKey: public-key-0                     # during a rotation only
          # previousKid: k0
```

Make a key pair in the formats the services expect (standard base64 of the
PKCS#8 DER private key, 48 bytes, and of the SPKI DER public key, 44 bytes;
checked with OpenSSL 3), then store the private key in a Secret and the public
key in a ConfigMap (or a separate Secret, never the private key's):

```sh
umask 077; mkdir -p keys && cd keys
openssl genpkey -algorithm ed25519 -outform DER -out priv.der
openssl pkey -in priv.der -inform DER -pubout -outform DER -out pub.der
base64 < priv.der | tr -d '\n' > private-key-1   # one line, no trailing newline
base64 < pub.der | tr -d '\n' > public-key-1
kubectl -n agent-relay create secret generic relaygate-upstream --from-file=private-key-1
kubectl -n agent-relay create configmap relaygate-upstream-public --from-file=public-key-1
shred -u priv.der private-key-1   # macOS: rm -P (or rm); the private key now lives only in the Secret
```

Use `privateKey.key: private-key-1`, `currentKey: public-key-1` and a kid such
as `k1`. The key never goes on a command line, and the commands work the same
with GNU and BSD (macOS) `base64`. For a rotation, make a new pair the same way as
`private-key-2`/`public-key-2` and add it next to the old one, leaving the
existing keys in place:

```sh
printf '{"stringData":{"private-key-2":"%s"}}' "$(cat private-key-2)" > patch.json
kubectl -n agent-relay patch secret relaygate-upstream --type merge --patch-file patch.json
kubectl -n agent-relay patch configmap relaygate-upstream-public --type merge \
  -p "{\"data\":{\"public-key-2\":\"$(cat public-key-2)\"}}"
shred -u priv.der private-key-2 patch.json   # macOS: rm -P (or rm)
```

| Workload | Env | Gets |
| --- | --- | --- |
| relaygate | `RELAYGATE_UPSTREAM_ASSERTION_KEY`, `_KID`, `_TTL_SECONDS` | the private key only |
| read API | `READ_API_UPSTREAM_ASSERTION_MODE`, `_PUBLIC_KEY`, `_KID`, `_PUBLIC_KEY_PREVIOUS`, `_KID_PREVIOUS` | public keys only |
| ingest edge | the same under `INGEST_UPSTREAM_ASSERTION_` | public keys only |

`verify.mode: off` (the default; quote it, a bare `off` is a YAML boolean,
which the chart reads as off) renders nothing on the verifiers. `log` accepts
and logs what `enforce` would refuse: run a period on `log` with relaygate in
front first, count the refusal reasons by route, and switch to `enforce` only
when they are explained. Both `log` and `enforce`
need `global.relaygate.gateOnly.enabled` (either scope): without it the history
host routes straight to the reader and ingest edge, so every public History
request would arrive unsigned, flooding the log (`log`) or being refused
(`enforce`). The chart refuses that combination. Quote kids; an unquoted
whole number also works (the chart renders it as an integer, exact up to 2^53). Each verifier carries a
`checksum/upstream-assertion` annotation over `verify`, so a change there (a
new kid, key or source) rolls its pods.

helm refuses to render when: `enabled` has no private key or kid, the kid or
TTL is invalid, or relaygate has no Sessions proxy; `verify.mode` is not off,
log or enforce; verification is on without `enabled` or without gate-only; relaygate's `kid` is
neither `currentKid` nor `previousKid`; there is not exactly one public-key
source; the public keys are in the private key's Secret; or `previousKey` and
`previousKid` are not set together or repeat the current kid. The chart does
not check key length or format; relaygate and the services parse them at
startup.

The verifiers let health endpoints and CORS preflight through; exempt the
ingest edge's `POST /v1/auth/token/refresh` stub and the reader's exact
`POST /v1/auth/token/revoke` (a presented assertion is still validated there;
relaygate proxies revoke without an assertion);
and skip the assertion on `/internal/v1/session-read/*` (the reader's mints)
and `/internal/v1/session-erase/*` (relay-control's per-session erase, sent
directly, not through relaygate) only after their own internal authentication
succeeds. In log or enforce a service refuses to start on a non-canonical or
non-Ed25519 key, an empty kid, a half-set previous pair or equal kids. `/internal` stays denied at every edge. No path rewrite
may sit between relaygate and the services (relaygate's upstreams are their
Services, directly).

**Rotation.** relaygate and the verifiers read their keys at startup, and
changing a Secret's or ConfigMap's contents under the same name and key rolls
nothing (the chart cannot see values). Rotate by key name and kid, which
changes the pod templates, one upgrade per step. If you must replace a value in
place, follow it with `kubectl rollout restart` of relaygate, the read API and
the ingest edge (or a reloader), and keep the same step order:

1. Add the new public key to the public-key object under a new key. Make it
   `currentKey`/`currentKid` and the old one `previousKey`/`previousKid`.
   Upgrade: every verifier replica rolls and accepts both keys, and relaygate
   still signs with the old kid (now the previous one). Wait until both
   verifier Deployments have finished rolling out before step 2 (a pod still
   on the old key would refuse new-kid assertions under `enforce`):
   `kubectl -n agent-relay rollout status deployment/agent-relay-read-api` and
   `kubectl -n agent-relay rollout status deployment/agent-relay-ingest-edge`
   (`<release>-read-api`, `<release>-ingest-edge`). Run both checks even when
   the upgrade used `--wait`: Helm 3 treats a Deployment as ready once
   replicas minus maxUnavailable are, so it can return while an old-key pod
   still serves.
2. Add the new private key to its Secret under a new key, and point
   `privateKey.key` and `kid` at it. Upgrade: relaygate rolls and signs with
   the new kid.
3. Once every relaygate pod signs with the new kid, wait at least `ttlSeconds`
   plus 5 s (65 s at TTL 60). Then clear `previous*` and upgrade. Remove the
   old keys.

## Proxying Relaycast and Sessions (build 2)

```yaml
# relaygate-values.yaml, in addition to the policy above
proxy:
  relaycastUrl: http://relaycast:8787
  sessionsUrl: https://history.example.com   # sessions-pipeline nativeRouting.origin (reads and uploads)
secrets:
  relaycastWorkspaceKey: { name: relaygate-relaycast, key: workspace-key }  # rk_live_ key relaygate registers agents with upstream
  relaygateSecret: { name: relaygate-seal, key: secret }                   # >= 32 chars; keep it for the life of the PVC (seals upstream tokens)
  # sessionsToken: optional; the gate forwards each caller's own Sessions credential
  adminToken: { name: relaygate-admin, key: token }                        # optional: admin explain, audit, sessions/adopt
```

Then close the direct path. NetworkPolicies are additive, so a policy that
admits only the gate does nothing while Relaycast's own policy admits the whole
namespace (its default). Narrow Relaycast's policy instead, in the relaycast
values (or `relaycast:` in the umbrella):

```yaml
networkPolicy:
  enabled: true
  ingressFrom:
    - podSelector: { matchLabels: { app.kubernetes.io/name: relaygate } }
    # plus every caller that must stay direct (relay-control, the ingress
    # controller if Relaycast is exposed, ...); anything not listed is cut off
```

Sessions needs the same on both of its Services: the reader
(`sessions-pipeline.sessionReadApi.networkPolicy.publicFrom`) and the ingest
edge (`sessions-pipeline.ingestEdge.networkPolicy.ingressFrom`). An ingest
policy that admits the install namespace lets any agent holding a Sessions
upload credential upload around relaygate. [Gate-only](#gate-only-one-switch)
sets all three from one switch.

`proxy.sessionsUrl` must be one origin that routes both session reads and
uploads. In the sessions-pipeline chart those are separate Services (the reader
and the ingest edge); `nativeRouting` joins them under one HTTPS origin
([self-hosted-native-routing.md](self-hosted-native-routing.md)), and that
origin is the value to use. If it is served with a private CA, give relaygate
that CA too.

Then point clients at the gate: the Slack app sets `relaygate.url` (it registers
through the gate and uses it as its Relaycast base URL), and session uploads use
`https://<gate>/sessions`. Agents get a relaygate `rg_` token, never the
workspace key.

The default policy gives the Slack app's routing channel (`relaycast:channel/slack`)
to the pit with no local access; if you change the Slack app's
`relaycast.channel`, add a matching stream default. Verified against relaygate
build 2: Slack-app agents register into the pit, create and join their channel,
receive events over the proxied node WebSocket, and reply in threads with their
`data` intact.

## Control principals: desktop and dashboard

Some Sessions callers hold only relay-control credentials: the desktop app
uploads with its device token and the dashboard reads with Control-issued read
tokens. With `control.introspectUrl` (relaygate `sha256:c66696c5` or later) the
gate accepts them on Sessions routes and maps each user to a group by policy:

```yaml
# relaygate-values.yaml, with the Sessions proxy on
control:
  introspectUrl: http://relay-control:8080/internal/v1/auth/introspect
  sessionIngestAudience: https://history.example.com   # the ingest origin relay-control accepts
proxy:
  sessionsCorsOrigins: [https://app.example.com]       # match the read API's list
secrets:
  relaycontrolIntrospectSecret: { name: relaygate-control, key: introspect-secret }
  sessionsInternalSecret: { name: relaygate-sessions-internal, key: secret }   # optional: checks mint calls
policy:
  controlPrincipals:            # first matching rule wins; no match is refused
    - { match: { orgIds: ["<org>"], roles: [owner, admin] }, gid: 33 }
    - { match: { orgIds: ["<org>"] }, gid: 11 }
  sessionAggregates: { gids: [33] }   # who may read cross-session aggregates
```

Device tokens are introspected with relay-control (answers reused for up to
15 s). Read tokens can't be introspected, so point relay-control's
`SESSION_READ_API_URL` at relaygate. It must be an origin with no path (Control
refuses `.../sessions` and crash-loops), so use a relaygate origin that serves Sessions
on a listener where the internal mint is allowed; with gate-only the chart
renders relaygate's internal Sessions listener (`SESSIONS_PORT`, relaygate #28
or later) and points Control at
`http://<relaygate>-sessions.<ns>.svc.cluster.local:8081`. relaygate
forwards the mint calls unchanged and remembers which user each token belongs
to. Each Control user acts as `ctl:<userId>` (the `ctl:` prefix is reserved) and
their own credential still reaches Sessions. Uploads need `rth:sync`, reads
`rth:read`. See relaygate `docs/contract.md`.

### Group badges in the dashboard

To show a group's label on its sessions in the dashboard (a small badge on
session rows and the session header, and a Group filter), give the group a
label in the policy. With relaygate#39, relay-control#204 and relay-web#148 or
later:

```yaml
# relaygate-values.yaml (or the Control-owned policy under Settings, Gate)
policy:
  groupLabels:
    "22": { label: pit }   # key: gid in decimal; label: 1-24 letters, digits, space, . _ -
```

No group has a label by default. A label is display only: it grants nothing.
relaygate adds `relaygate: {gid, label}` only to sessions the reader may already
read, never names the owner, and drops any such key that comes from Sessions
itself. The chart renders `policy` verbatim, so there is no other knob. See
relaygate `docs/contract.md`, "Group labels".

### Desktop enrolment

With relaygate `sha256:b2fcef80` or later and `control.introspectUrl` set (the
Sessions proxy is not needed for this), a person's desktop app enrols its
agents at the gate with their relay-control device token instead of an
enrollment key: `POST /v1/register` with `Authorization: Bearer sh_at_...`.
The person is mapped through `policy.controlPrincipals` (a rule may set
`namePrefix` to limit the names their desktop may enrol); the agent gets a
`rg_` token that expires with the device token and at most 24 hours later, so a
revoked device or a person removed from the org loses their agents within a
day. Enrollment key ids `control` and `device:*` are reserved. relay-control
tells the desktop where the gate is when `SELFHOST_RELAYGATE_PUBLIC_URL` is set
(gate-only installs). The same image adds a delivery queue
(`GET /v1/deliveries`, ack, fail, defer) filtered by what the agent may read.

## Gate-only (one switch)

The steps above narrow each policy by hand. In the agent-relay umbrella,
`global.relaygate.gateOnly.enabled` does it from one switch (`scope: all`, the
default, gates Relaycast and Sessions; `scope: sessions` is
[sessions-only](#built-in-sessions-only)), and helm refuses to
render while any part of it is missing, rather than leaving a door open. It is
off by default; with it off every render is unchanged.

Relaygate does not proxy `GET /v1/sessions/{id}/share-transcript`. The umbrella
and read API charts refuse Share enablement with gate-only in either scope:
`relay-control.sessionShares.enabled` and
`sessions-pipeline.sessionReadApi.sessionShareTranscript.enabled` must stay off.

Why it exists: a workspace member can mint their own Sessions read token
(`rth_at_read_`, from Control's `POST /api/v1/workspaces/<ws>/session-read/session`)
and read a pit session directly at `https://history.<domain>/v1/sessions/<id>/events`.
Through relaygate the same read is refused. Relaycast has the same direct path
at `cast.<domain>`. Gate-only closes both.

### Prerequisites

- **A cluster that enforces NetworkPolicy.** On GKE that is Dataplane V2 or the
  NetworkPolicy add-on (checked on the nodes, see the GCP install guide). On a
  cluster that ignores NetworkPolicy the routing changes but nothing stops a pod
  calling Relaycast or Sessions directly.
- **relaygate with Control-principal mapping ("PR B", relaygate#21, main
  be42c916 or later, image `sha256:c66696c5`).** Once
  gate-only is on, people using the dashboard and the desktop app reach
  Sessions through relaygate too, with Control-issued tokens (`sh_at_` upload
  tokens, `rth_` read tokens), not `rg_` tokens, and Control's own mint,
  refresh, service-token and server-side read calls go through it. relaygate
  introspects those tokens at Control and maps each person to a group. **Until
  a relaygate image with that mapping is deployed, turning gate-only on breaks
  dashboard session reads, desktop uploads and Control's session reads (MCP
  included).** The chart renders the settings; it cannot tell whether the
  image supports them.
- **Policy rules for Control callers** ([Control principals](#control-principals-desktop-and-dashboard-on-sessions)).
  relaygate refuses every Control-authenticated caller that no rule maps
  (render fails with gate-only and no rules), so the policy needs:
  - `controlPrincipals`: rules matching on `orgIds`, `roles`, `emails` or
    `userIds`, each with a `gid`; the first match wins. The dashboard's read
    mint may not carry a role yet, so until it does, list admins by `emails`
    or `userIds` rather than `roles`;
  - `sessionAggregates` naming an admin gid (the workspace-wide aggregate
    reads);
  - an admins group with `r` on every entry in `policy.sessionDefaults` (an
    ACL `{gid: <admin>, perm: r}` on each), or the admin per-person view in
    the dashboard comes back empty.

  - a hosted rule (relay-control 0.5.36 or later, the chart default from
    agent-relay 0.7.126): see [Hosted MCP participants](#hosted-mcp-participants).

  The `ctl:` principal namespace is reserved for these Control callers: don't
  start an enrollment key id, agent name prefix or other policy name with it.
- Sessions that never came through relaygate have no owner there and are
  invisible through it, so history from before the switch disappears from
  reads.

### Hosted MCP participants

On a gate-only install, relay-control 0.5.36 and later (the chart default is
0.5.45 from agent-relay 0.7.126) enrols every hosted MCP participant at
relaygate: chats in ChatGPT, Grok Bot, Muse, Cursor cloud agents and any other
MCP client that joins through relay-control's hosted MCP endpoint. Each one
registers with a one-time hosted credential that relaygate maps only through
`controlPrincipals` rules whose `kinds` lists `hosted`. The usual catch-all
`{ match: { orgIds: [...] }, gid: 11 }` never matches one, so with no hosted
rule `join_relay` fails with `403 relaygate_denied` (audit reason
`no_hosted_rule:<client>`). OAuth connections also can't launch agents on a
gate-only install.

Add the rule before upgrading relay-control past 0.5.35. List only the clients
you allow (`chatgpt`, `grok-bot`, `muse`, `cursor-cloud`, `mcp`), and give them
a group of their own with a ceiling against the inside group, because they run
outside your network:

```yaml
relaygate:
  policy:
    groups:                         # Helm replaces the whole list: keep your groups
      - { gid: 11, name: local }
      - { gid: 22, name: pit }
      - { gid: 55, name: hosted }
    controlPrincipals:
      - { match: { kinds: [hosted], orgIds: ["<org id>"], clients: [chatgpt, cursor-cloud] }, gid: 55 }
      # ... your existing rules
    ceilings:
      - { gid: 55, never: [22] }    # never the pit
    sessionDefaults:                # keep your entries; add one for 55 so admins still read
      - { gid: 55, mode: "640", acl: [{ gid: 33, perm: r }] }  # 640: hosted participants never write each other's sessions
```

A rule with `clients` must list `hosted` in `kinds` (relaygate refuses the
policy otherwise). The relaygate image the chart pins (v0.1.8) supports hosted
rules. `values-eks-relaygate.yaml` and `values-gcp-relaygate.yaml` carry this
rule. See relaygate `docs/contract.md`, "Hosted participants".

### Values

```yaml
global:
  relaygate:
    gateOnly:
      enabled: true
      # serviceName: ""   # set it when relaygate.fullnameOverride is set
      # servicePort: 8080 # relaygate.service.port
      # sessionsPort: 8081 # relaygate's internal Sessions listener (SESSIONS_PORT, relaygate #28 or later); relay-control's SESSION_READ_API_URL
components:
  relaygate: true
relaygate:
  proxy:
    relaycastUrl: http://relaycast:8787               # the relaycast Service
    sessionsUrl: https://history.example.com          # the history origin
    sessionsUploadUrl: http://<ingest edge Service>   # sessions-pipeline ingestEdge (port 80)
    sessionsReadUrl: http://<read API Service>        # sessions-pipeline sessionReadApi (port 80)
    sessionsHosts: [history.example.com]              # the history host, served at the root
    sessionsCorsOrigins: [https://app.example.com]    # = sessions-pipeline.sessionReadApi.cors.allowedOrigins (the dashboard origin)
  control:
    introspectUrl: http://relay-control.<ns>.svc.cluster.local/internal/v1/auth/introspect
    sessionIngestAudience: https://history.example.com  # the public history origin (= ingestEdge.origin); Control already accepts it
  policy:
    controlPrincipals: [...]          # required with gate-only; see above
    sessionAggregates: { gids: [<admin gid>] }
  secrets:
    relaycastWorkspaceKey: { name: relaygate-relaycast, key: workspace-key }
    relaygateSecret: { name: relaygate-seal, key: secret }
    # The ingest edge's introspection secret: sessions-pipeline
    # ingestEdge.config.existingSecret and introspectSecretKey.
    relaycontrolIntrospectSecret: { name: <ingestEdge.config.existingSecret>, key: <ingestEdge.config.introspectSecretKey> }  # e.g. key relaycontrol-introspect-secret
    # Recommended: the read API's READ_API_INTERNAL_SECRET (sessions-pipeline
    # sessionReadApi.auth.selfIssued.internalSecret), as SESSIONS_INTERNAL_SECRET.
    sessionsInternalSecret: { name: <internalSecret.existingSecret>, key: <internalSecret.key> }
# With components.slackRelay: slack-relay.relaygate.url (the Slack app must register through the gate).
```

`charts/agent-relay/ci/gate-only-values.yaml` is a complete example on the GKE
proof shape. Rendering fails when gate-only is on and: relaygate, Relaycast or
the Sessions reader and ingest edge are off; a proxy is unset; an upstream is
not the in-cluster Service (a public host would loop back through the gate);
`sessionsHosts` misses the history host; `policy.controlPrincipals` is empty;
`control` is unset, does not point at the Control Service, uses another audience than the ingest origin, or
another Secret than the ingest edge's; `sessionsInternalSecret` is set to
another Secret than the reader's; `sessionsCorsOrigins` differs from the
reader's `cors.allowedOrigins` (the dashboard reads Sessions through relaygate,
and relaygate's own 403s need the same CORS headers to reach it); Relaycast's, the reader's or the ingest
edge's NetworkPolicy is disabled; the reader's own Ingress is enabled; the
Slack app has no `relaygate.url`; or the relaygate Service name doesn't match.

### What the switch changes

| Where | Gate-only |
| --- | --- |
| `gkeIngress` cast host | relaygate's routes (below) go to a `<gkeIngress.name>-gate` edge Service on the relaygate pods (NEG, BackendConfig with the cast timeout and `/healthz`); everything else is denied at the edge |
| `gkeIngress` history host | relaygate's Sessions routes go to the same edge Service; everything else is denied |
| sessions-pipeline `nativeRouting` | relaygate's Sessions routes go to the relaygate Service; nothing else is routed |
| relaycast `ingress` | relaygate's Relaycast routes go to the relaygate Service; everything else is denied |
| relaycast NetworkPolicy | `ingressFrom` is ignored: relaygate, the chart's migration Job and `networkPolicy.gateOnlyFrom` (default: relay-control and relayauth) |
| session-read-api NetworkPolicy | `controlFrom` and `publicFrom` are ignored: relaygate only, for `/v1` and `/internal` |
| ingest edge NetworkPolicy | `ingressFrom` is ignored: relaygate only, plus `ingestEdge.networkPolicy.gateOnlyFrom` (default empty). Without gate-only, a policy that admits the install namespace (or any pod an agent runs in) lets an agent holding a Sessions upload credential upload around relaygate; narrowing Relaycast and the reader alone is not enough |
| relay-control | `SESSION_READ_API_URL` becomes `http://<relaygate>-sessions.<ns>.svc.cluster.local:8081` (an origin; Control refuses a path), so Control's mint, refresh and service-token calls and its server-side reads go through relaygate, which passes them to the read API; `services.sessionReadApiUrl` stays the read API Service. Its NetworkPolicy (when it lists `ingressFrom`) also admits relaygate for introspection |
| relay-control (discovery) | `SELFHOST_RELAYGATE_PUBLIC_URL` is set from `relay-control.services.relaycastPublicUrl`, the cast host (`https://cast.<domain>`), which gate-only routes to relaygate, so it always equals `RELAYCAST_PUBLIC_URL` (render fails if that isn't `https://<gkeIngress.hosts.cast>`). `/resolve` then returns `urls.relaygateUrl` and withholds the shared Relaycast key, and events-shim temp workspaces are refused. **Needs a relay-control image at cc361ed or later**; older images ignore it and keep handing out the shared key. Unset when gate-only is off |
| relaygate internal Sessions listener | `SESSIONS_PORT` (`global.relaygate.gateOnly.sessionsPort`, default 8081; **needs relaygate #28 or later**) serves Sessions at its root with relay-control's internal mint allowed. A ClusterIP Service `<relaygate>-sessions` exposes it; it is never on an Ingress, HTTPRoute or NEG. A relaygate NetworkPolicy keeps the main port 8080 open and admits only relay-control (`relaygate.sessionsListener.controlFrom`) to the listener. The history host stays on port 8080 with `SESSIONS_HOSTS` |
| relaygate | renders `RELAYCONTROL_INTROSPECT_URL`, `RELAYCONTROL_INTROSPECT_SECRET`, `SESSION_INGEST_AUDIENCE`, `SESSIONS_CORS_ORIGINS` and, when named, `SESSIONS_INTERNAL_SECRET`; `SESSIONS_UPLOAD_URL`, `SESSIONS_READ_URL` and `SESSIONS_HOSTS` (the history host) come from `proxy` as before |

relaygate introspects upload tokens for the public history origin, which
Control already accepts (`relay-control.introspection.audiences`; render fails
if a set list misses it), so Control needs no new audience. relaygate has no NetworkPolicy of its own, so
its egress to Control is open; Control's policy admits it.

Escape hatches, each of which reopens a direct path for that caller only:
`relaycast.networkPolicy.gateOnlyFrom` (callers that must stay direct),
`sessions-pipeline.sessionReadApi.networkPolicy.gateOnlyControlDirect: true`
(keeps Control's direct rule on the reader; NetworkPolicy can't limit it to
`/internal`, so Control can then read `/v1` without the gate), and
`sessions-pipeline.ingestEdge.networkPolicy.gateOnlyFrom` (e.g. Control for the
operator session erase API, which the ingest edge otherwise no longer admits).

### Control-owned policy (opt-in)

By default relaygate reads its policy from a file (the `relaygate.policy` values, rendered to a ConfigMap). With `global.relaygate.controlPolicy` the policy lives in relay-control instead: owners and admins edit it under Settings, Gate, every change is a new signed version, and relaygate pulls it (relaygate `docs/contract.md`, "Who decides, who enforces" and "Admin API for relay-control"; design in relaygate `docs/design/control-owned-policy.md`). It needs gate-only, **relaygate main at R1/R2 or later** (#33, #34) and **a relay-control image with C1** (the Control-owned policy storage and routes). The chart can't check either image.

It is two steps, because relaygate with no policy applied or cached answers `503` everywhere:

1. `enabled: true`. relay-control gets `SELFHOST_RELAYGATE_ADMIN_URL` (relaygate's in-cluster origin, `http://<relaygate>.<ns>.svc.cluster.local:8080`; the admin API is on the main port), `SELFHOST_RELAYGATE_ADMIN_TOKEN` and `SELFHOST_RELAYGATE_POLICY_SECRET`. relaygate's `RELAYGATE_ADMIN_TOKEN` comes from the same `adminToken` Secret. relaygate still reads its ConfigMap: import it into Control once (`POST /api/v1/relaygate/policy/import`, owner only; the key sha256s become key rows with no key material).
2. `pull: true`. relaygate gets `RELAYCONTROL_POLICY_URL` (`http://<relay-control>.<ns>.svc.cluster.local:<port>/internal/v1/relaygate/policy`) and `RELAYCONTROL_POLICY_SECRET`, and the chart stops rendering `RELAYGATE_POLICY`, the policy ConfigMap and its volume. relaygate caches each applied version, so it keeps enforcing through a relay-control restart.

```yaml
global:
  relaygate:
    controlPolicy:
      enabled: true
      pull: false                                       # true after the import
      adminToken: { name: relaygate-admin, key: token }  # >= 24 characters
      policySecret: { name: relaygate-policy, key: secret }  # >= 32 characters, not the introspection secret
      controlServiceName: relay-control                 # the relay-control Service (fullnameOverride); checked
      controlServicePort: 80                            # relay-control.service.port; checked
```

Both Secrets are read by relaygate and relay-control from this one place, so they can't drift. Network paths: relaygate reaches relay-control on its Service port (relay-control's NetworkPolicy admits relaygate under gate-only when it lists `ingressFrom`, and the default admits the namespace), and relay-control reaches the admin API on relaygate's main port, which relaygate's policy leaves open; relaygate's internal Sessions listener stays relay-control-only. Rendering fails without gate-only or components.control, without either Secret, with `pull` but not `enabled`, with a Control Service name or port that doesn't match relay-control's, with the policy secret equal to the introspection secret, with a second `relaygate.secrets.adminToken`, and with `pull` plus `relaygate.existingConfigMap`. Every relay-control URL env, `SELFHOST_RELAYGATE_ADMIN_URL` included, is checked in CI to be a bare origin.

### Session access writers (opt-in)

relaygate main 4913a75 and later has two service principals that write session access for relay-control when no person's credential is involved (relaygate `docs/contract.md`, "Runtime session access"): the deny-only recovery writer (`svc:session-recovery`, `RELAYGATE_SESSION_RECOVERY_SECRET`) and the defaults writer (`svc:session-defaults`, `RELAYGATE_SESSION_DEFAULTS_SECRET`). Each has its own secret, and a `_PREVIOUS` secret is accepted during a rotation. They're served only on relaygate's internal Sessions listener (`SESSIONS_PORT`), so they need gate-only. With a secret unset, its routes answer 404. Nothing renders by default. The chart's pinned v0.1.8 image reads them (v0.1.3 and earlier don't), and relay-control needs an image that does. The chart can't check either image.

Create each Secret first. Every value must be at least 32 characters and differ from each other and from every other relaygate secret, or relaygate refuses to start. Then set:

```yaml
relaygate:
  secrets:
    sessionRecoverySecret: { name: relaygate-session-recovery, key: current }
    # sessionRecoverySecretPrevious: { name: relaygate-session-recovery, key: previous }  # rotation only
    sessionDefaultsSecret: { name: relaygate-session-defaults, key: current }
    # sessionDefaultsSecretPrevious: { name: relaygate-session-defaults, key: previous }  # rotation only
relay-control:
  relaygateSessionAccess:
    recoverySecret: { name: relaygate-session-recovery, key: current }  # relaygate's current (or *Previous mid-rotation); checked
    defaultsSecret: { name: relaygate-session-defaults, key: current }  # relaygate's current (or *Previous mid-rotation); checked
```

relay-control gets `RELAYGATE_SESSION_RECOVERY_SECRET` and `RELAYGATE_SESSION_DEFAULTS_SECRET` for each writer it holds. Both names, and their `_FILE` forms, are reserved from `extraEnv`. relay-control calls the writers at its `SESSION_READ_API_URL`, which gate-only already points at relaygate's internal Sessions listener (`http://<relaygate>-sessions.<ns>.svc.cluster.local:<sessionsPort>`), so it needs `relay-control.services.sessionReadApiUrl`. In relay-control, the writers are also behind off-by-default flags: `SESSION_AUDIENCE_FENCES_ENABLED=true`, plus `SESSION_CREATED_INTAKE_ENABLED=true` and `SESSION_CREATED_INTAKE_SECRET` for the defaults writer. Set these through `relay-control.extraEnv`, the secret with `valueFrom.secretKeyRef`. Each writer secret must also differ from `SESSION_READ_API_SECRET`. relaygate may hold a secret before relay-control does. To roll out, set relaygate's secret, then relay-control's. To rotate, put the new value in a new Secret key, then upgrade three times:

1. relaygate takes the new key as current and the old key as `*Previous`. relay-control stays on the old key, which relaygate still accepts.
2. relay-control switches to the new key.
3. relaygate clears `*Previous`.

Rendering fails when a `*Previous` is set without its current secret, when the writer secrets are set without gate-only or `proxy.sessionsUrl`, when two relaygate secrets share one Secret key, when relay-control's reference is neither relaygate's current nor its `*Previous` for that writer, when relay-control's reference is its `secretKeys.sessionReadApiSecret`, and when relay-control has no `SESSION_READ_API_URL`.

### Session starts (opt-in)

relaygate v0.1.9 and later can tell relay-control that a session just started, so relay-control can share it by its workspace's default audience (relaygate `docs/session-starts.md`, relay-control `docs/team-scoped-sessions.md`). It needs the defaults writer above and `claimCheck: "on"`:

```yaml
relaygate:
  control:
    sessionCreatedOrganizations: [<organization UUID>]
  secrets:
    sessionCreatedSecret: { name: relaygate-session-created, key: current }  # relay-control's SESSION_CREATED_INTAKE_SECRET
```

The event goes to `/internal/v1/events/session-created` on the origin of `control.introspectUrl`, which must have no path prefix. With `control.clientTLSSecret` that is relay-control's private HTTPS listener, which must serve the path (relay-control #757). An older relay-control answers it 404: relaygate retries for 24 hours, drops it, and the session stays private.

### Beside a direct reader (one organization)

relay-control can send named organizations through relaygate while everyone else
keeps the direct reader (relay-control `docs/gated-organizations.md`). Run the gate
as its own release, with its own reader and ingest edge:

- **relaygate** (`charts/relaygate`): gate-only, `scope: sessions`. `albIngress`
  gives it a public host on EKS. It serves only the History paths; `/internal`,
  `/admin` and everything else are a fixed 404.
  `control.sessionIngestAudience` must be `https://<albIngress.host>`.
- **Reader and ingest edge** (a second `charts/sessions-pipeline` release on the
  same bucket and database): `origin` is the gate's origin, and
  `networkPolicy` admits only the relaygate pods. Keep `admission.mode: sync` and
  `uploadDirect.mode: "off"` on this edge, so only the direct edge consumes the
  shared inboxes. Both must use `ledger: s3`, which is safe with several writers.

### Existing sessions: adopt them once

Sessions uploaded before relaygate was in front of Sessions have no relaygate
owner, so they are invisible through the gate. At the switch, adopt them with
the admin token (relaygate `sha256:c64d6d9b` or later, `relaygate.secrets.adminToken`),
dry run first. `/admin` is never routed publicly (every edge denies it), so
reach relaygate through a port-forward:

```sh
kubectl -n agent-relay port-forward svc/agent-relay-relaygate 18080:8080 &
ADMIN_TOKEN=$(kubectl -n agent-relay get secret relaygate-admin -o jsonpath='{.data.token}' | base64 -d)
# 1. Dry run: reports what would be adopted, changes nothing.
curl -fsS -X POST 'http://127.0.0.1:18080/admin/v1/sessions/adopt?dryRun=1' \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H 'Content-Type: application/json' \
  -d '{"readToken": "rth_st_read_...", "orgId": "<org>", "workspaceId": "<ws>"}'
# 2. Check the report (every session maps to the principal you expect), then
#    run the same request without dryRun.
curl -fsS -X POST 'http://127.0.0.1:18080/admin/v1/sessions/adopt' \
  -H "Authorization: Bearer $ADMIN_TOKEN" -H 'Content-Type: application/json' \
  -d '{"readToken": "rth_st_read_...", "orgId": "<org>", "workspaceId": "<ws>"}'
```

relaygate pages the read API's session list with that read service token and
gives each unowned session to its uploader's Control principal
(`ctl:<userId>`, mapped by `policy.controlPrincipals`). Check the report, then
run it without `dryRun`. See relaygate `docs/gate-only.md`.

### Routes relaygate serves, and what gate-only therefore cuts off

Cast host, to relaygate: `/v1/register`, `/v1/check`, `/v1/whoami`,
`/v1/agent`, `/v1/agent/node-token`, `/v1/node/ws`, `/v1/search`, `/v1/inbox`,
`/v1/token/refresh`
(exact) and `/v1/agents`, `/v1/channels`, `/v1/messages`, `/v1/dm`,
`/v1/streams`, `/v1/deliveries` (prefix; relaygate refuses methods and sub-paths it doesn't
proxy with `404 relaygate_route_not_proxied`). Every proxied route needs an
`rg_` token.

History host, to relaygate: `/v1/sessions` (prefix: list, `turns` uploads and
the per-session views), `/v1/delivery` and `/v1/digest` (prefix),
`/v1/relayfacts` and `/v1/coordination` (prefix, unless
`global.relaygate.gateOnly.relayfactsRoutes` is `false`), and `/v1/events`, `/v1/ingest`,
`/v1/auth/token/refresh`, `/v1/auth/token/revoke`, `/v1/onboarding/heartbeat`,
`/v1/upload-consent` and `/v1/session-intel/work-groups` (exact).

Not proxied, so gate-only breaks them for public clients:

- Relaycast: direct registration `POST /v1/agents` (use `/v1/register`),
  `/v1/agents/spawn`, `/release`, `/presence`; the human/dashboard WebSocket
  `/v1/ws`; group DMs (`/v1/dm/group`, `/v1/dm/conversations/all`); files
  (`/v1/files`, `/v1/files/upload`); webhooks, subscriptions, triggers and
  actions; `/v1/workspace*`, `/v1/nodes`, `/v1/routing/*`, `/v1/directory/*`,
  `/v1/console/*`, `/v1/a2a/*`, `/v1/observer-tokens`, `/v1/skills/*`,
  `/v1/certify*`, `/v1/route*`, `/v1/deliveries`, `/v1/activity`,
  `/v1/agent/recovery-credential`; and anything outside `/v1` (health, MCP).
  Clients holding a workspace key or Relaycast agent token (the CLI, Relay
  Chief, relayflows workers, the desktop app's Relaycast connection) stop
  working until they register through relaygate.
- Sessions: `/v1/turns/batches`, `/v1/cli/login` and the public `/healthz`.
  relaygate also answers `404 relaygate_route_not_proxied` to two read routes
  under the `/v1/sessions` prefix the history host sends it:
  `GET /v1/sessions/summaries/search` and `GET /v1/sessions/:id/sources`. Their
  read-API flags (`READ_API_SUMMARY_SEARCH_ENABLED`,
  `READ_API_SESSION_SOURCES_ENABLED`) therefore have no effect for public
  clients behind gate-only.
  Aggregate reads (`/v1/delivery/records`, `/v1/digest/*`, `/v1/sessions/users`,
  `/activity`) work only for `policy.sessionAggregates` groups.
- relaycast `runtime.backend: durable-actors`: actors fetch Relaycast's public
  URL from their sandbox, which now reaches relaygate; gate-only is not verified
  with that backend.


### Work-group reads

`GET /v1/session-intel/work-groups` is admitted as an **Exact** History
path to relaygate with gate-only scope `sessions` or `all`, including EKS ALB,
GKE, Traefik and sessions-pipeline `nativeRouting`. Ingress selects paths;
relaygate enforces GET-only, Control read-token/reader_kind authentication,
workspace binding and aggregate/session ACL visibility. Subpaths and unknown
session-intel paths remain denied. No direct Reader bypass is added, and both
reader and ingest NetworkPolicies remain gated. The private Sessions listener
remains reachable only by Control, never a public edge backend.

The chart now pins `ghcr.io/agentworkforce/relaygate@sha256:b259a279579213143a7fca3677203cad6c64143e73bf44088f97724d31f9e568`
(v0.1.8), built from main `930e36d2d476de9bb5ed320ecb2144115f31cce2`, which carries the corrected
[relaygate#61](https://github.com/AgentWorkforce/relaygate/pull/61) (implementing
[relaygate#59](https://github.com/AgentWorkforce/relaygate/issues/59)).
[Release run 52099952847](https://github.com/AgentWorkforce/relaygate/actions/runs/52099952847)
verified multi-arch SBOM/provenance and GitHub build attestation;
`gh attestation verify` binds the digest to that commit and to `release.yml`
on main. It has not had the independent source review v0.1.3 had.
**b67e552 lacks the handler, and #60/5813c63 alone lacks the source-qualified
ownership correction.** External image overrides must include #61 or a reviewed
equivalent. The image uses BUSL-1.1; previous v0.1.1/FSL customer-distribution
approval does not transfer. Pinning this build does not authorize a customer
release, deployment or live adoption. Legacy sessions without trusted ownership
evidence fail closed and need separately authorized scoped adoption.
EO must retain its staging single-workspace
allowlist `c6f63f49-89fa-4364-8345-5abb6811f006`, then pin the reviewed infra SHA
and verified gate digest and rerun final/preparation/rollback renders while
retaining bootstrap, roster and approval gates.

With gate-only disabled, the umbrella History edges deliberately keep their
existing read allowlists: work-groups remains denied. The standalone
`scripts/selfhost/eks-alb-ingress.sh` has no gate-only mode and keeps the same
denial; use the chart's gated EKS edge for this feature. Ungated nativeRouting
retains its existing `/v1` Reader prefix and delegates route/method/auth checks
to the Reader. Neither behavior changes the gated boundary.

### Mutual TLS on the private Control listener

Use compatible images for all three services. Set
`relay-control.introspection.requireClientCert=true` and add the dedicated
client issuer certificate as `client-ca.crt` in the existing server TLS Secret.
Only the issuer's public certificate belongs in this Secret. Issue two short-lived
clientAuth leaves, one with subject CN=relaygate and one with CN=ingest-edge.
Use separate, versioned Secrets containing tls.crt and tls.key, mounted only
on the intended client. Set `relaygate.control.clientTLSSecret` and
`sessions-pipeline.ingestEdge.relaycontrol.clientTLSSecret` when switching
each URL to HTTPS with the public server CA. Keep existing service
authentication in place. Confirm negative handshakes and both authorized
clients before enabling History. Roll back clients before the listener and
rotate all credentials before expiration. Client authentication does not
prevent TCP connections when cluster policy enforcement is off.
