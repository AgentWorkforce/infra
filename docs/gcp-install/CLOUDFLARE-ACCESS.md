# Cloudflare Access in front of a GCP install

Use this when the customer gates staff with **Cloudflare Access** (single sign-on,
for example Google Workspace) instead of, or as well as, a VPN egress address. It
covers the staff gate, the vendor exceptions, the Desktop app, the origin secret
header and the check that proves the setup holds. Read
[3-EDGE-HARDENING.md](3-EDGE-HARDENING.md) first: this page changes only who the
Cloud Armor client rules admit.

Requires infra#747 (`client_ip_rules[].request_headers` in the edge-security
module).

## The model

| Caller | How it gets in |
|---|---|
| Staff in a browser | Access (SSO), which adds `cf-access-jwt-assertion`; Cloud Armor admits the header |
| Staff Desktop app and CLI | Cloudflare **WARP** on the laptop, enrolled with the same identity, so Access admits the device without a browser login and adds the header |
| Claude, ChatGPT and Grok servers | An Access **Bypass limited to the vendors' source address ranges** on the vendor routes only; Cloud Armor's vendor rule admits those ranges; the app checks their OAuth tokens |
| Anyone else, with or without a forged header | Stopped by Access before the origin; a direct connection to the load balancer is refused by Cloud Armor |

**The invariant.** Cloud Armor can check only that `cf-access-jwt-assertion` is
present, not that it is valid. So Access must enforce on every path where the
header opens a rule, and any Bypass must be scoped to vendor source ranges, never
to a path for everyone. A path-wide Bypass lets anyone send a forged header there.
Validating the token at the origin removes this dependency (infra#748).

## Routes

One list, [`self-hosted/edge-routes.json`](../../self-hosted/edge-routes.json),
is the source for the Cloud Armor vendor rule, the Access Bypass list, this table
and the probe. `ci/edge-routes/test_edge_routes.py` fails when it disagrees with
the chart's gated History routes or relay-control's MCP and OAuth paths. Do not
edit a copy; edit the registry and regenerate
(`python3 scripts/selfhost/edge-routes.py markdown`).

<!-- edge-routes:table:begin -->
| Host | Path | Match | Service | Who gets in | Callers |
|---|---|---|---|---|---|
| api | `/mcp` | exact | relay-control | vendor IPs, or staff through Access | MCP connectors (hosted MCP) |
| api | `/cloud/mcp` | exact | relay-control | vendor IPs, or staff through Access | MCP connectors (legacy path) |
| api | `/cloud/api/v1/mcp` | prefix | relay-control | vendor IPs, or staff through Access | MCP facades: shared-sessions (Claude, Grok), relay-events (ChatGPT) |
| api | `/.well-known/oauth-protected-resource` | prefix | relay-control | vendor IPs, or staff through Access | OAuth protected-resource metadata |
| api | `/.well-known/oauth-authorization-server` | prefix | relay-control | vendor IPs, or staff through Access | OAuth authorization-server metadata |
| api | `/.well-known/openid-configuration` | prefix | relay-control | vendor IPs, or staff through Access | OpenID configuration |
| api | `/cloud/.well-known` | prefix | relay-control | vendor IPs, or staff through Access | OAuth discovery and JWKS under the issuer |
| api | `/cloud/api/oauth` | prefix | relay-control | vendor IPs, or staff through Access | OAuth token, register and revoke |
| history | `/v1/ingest` | exact | relaygate | vendor IPs, or staff through Access (gate_only History only) | Session uploads (gate-only History; native uses /v1/turns) |
| history | `/v1/events` | exact | relaygate | vendor IPs, or staff through Access | Session events |
| history | `/v1/delivery` | prefix | relaygate | vendor IPs, or staff through Access | Delivery batches and limits |
| history | `/v1/auth/token/refresh` | exact | relaygate | vendor IPs, or staff through Access | Upload token refresh |
| history | `/v1/sessions` | prefix | relaygate | vendor IPs, or staff through Access | Session reads (MCP history tools) |
| history | `/v1/turns` | prefix | native ingest | vendor IPs, or staff through Access (native History only) | Turn uploads (native History only; gate-only ingress denies it) |
| api | `/cloud/oauth` | prefix | relay-control | staff through Access only | OAuth authorize page, opened in the signing-in user's browser |
| history | `/v1/auth/token/revoke` | exact | relaygate | staff through Access only | CLI logout |
| history | `/v1/onboarding/heartbeat` | exact | relaygate | staff through Access only | Desktop app |
| history | `/v1/upload-consent` | exact | relaygate | staff through Access only | Desktop app |
| history | `/v1/session-intel/work-groups` | exact | relaygate | staff through Access only | Workspace-bound aggregate reads (relaygate#59 required) |
| history | `/v1/digest` | prefix | relaygate | staff through Access only | Desktop app and dashboard |
| history | `/v1/relayfacts` | prefix | relaygate | staff through Access only | Desktop app and agents |
| history | `/v1/coordination` | prefix | relaygate | staff through Access only | Desktop app and dashboard (overlaps) |
<!-- edge-routes:table:end -->

Everything not listed (the dashboard, the rest of the API, Relaycast) is staff
through Access only, through the `staff` rule below.

## 1. Cloud Armor (Terraform, `platform.tfvars`)

Replace the address on the sign-in and staff rules with the Access header, and
let the vendor rules (one per host, so a route is never admitted on the other
host) admit the vendor ranges **or** the header, so staff Desktop traffic
reaches the upload and MCP routes too. Add `--native` for native-ingest History
(uploads go to `/v1/turns` instead of `/v1/ingest`):

```sh
python3 scripts/selfhost/edge-routes.py tfvars --api-host api.<domain> --history-host history.<domain> \
  --cidr <vendor range> --request-header cf-access-jwt-assertion
```

```hcl
client_ip_rules = [
  <the two vendors-* rules printed above>,
  { name = "sign-in", hosts = ["<domain>", "api.<domain>", "cast.<domain>", "history.<domain>"], path_prefixes = ["/login", "/api/v1/auth", "/cloud/api/v1/auth"], request_headers = ["cf-access-jwt-assertion"], rate_limit = { count = 60, interval_sec = 60 } },
  { name = "staff", hosts = ["<domain>", "api.<domain>", "cast.<domain>", "history.<domain>"], path_prefixes = ["/"], request_headers = ["cf-access-jwt-assertion"], unthrottled = true },
]
```

Set `hosts` on both header rules to the same literal list: exactly the hostnames
that have a Cloudflare Access application (a `.tfvars` file cannot refer to a
local or a variable). Cloud Armor checks only that the header is present, so
without `hosts` a hostname added to the load balancer later, with no Access
application in front of it, would admit a forged header on every path.

On these header-only rules `hosts` scopes the admit, not the deny: the header is
accepted only on the listed hostnames, and each rule still denies its paths on
every hostname. The `staff` rule covers `/`, so a hostname missing from the list
gets 403 on every path, with or without the header, until it is added here and
to Access (the vendor rules are scoped to the API and History hostnames, which
are on the list). It never reaches the Cloudflare allowlist further down, which
would admit it with no header at all. This needs
the edge-security module from infra#764 or later; with an older module, leave
`hosts` off both rules.

Keep `connecting_asns = [13335]` and the origin secret header: they make a direct
connection to the load balancer fail before any client rule (3-EDGE-HARDENING
item 3). Leave any VPN egress address off the sign-in and staff rules so there is
no second way in. A rule description longer than 256 characters is cut by the
module (Cloud Armor's limit; infra#747); the match expression is not.

Cloud Armor treats every `path_prefixes` entry as a segment-bounded prefix, so
an exact route such as `/v1/ingest` is also admitted for its child paths there.
The gate-only ingress sends unrouted children to its deny backend, and the probe
checks a child of every route.

The vendor rules are one per host, so each listed range appears in both and
costs twice: inline ranges fit about half the module's budget of roughly 100
client ranges (its README). Prefer an address group (one subexpression however
long, Cloud Armor Enterprise), or keep the list short.

Vendor ranges, pinned and dated in the tfvars:

| Vendor | Source | Notes |
|---|---|---|
| Anthropic | <https://docs.anthropic.com/en/api/ip-addresses> (outbound; read 2026-11-19: `160.79.104.0/21`, `153.61.208.0/20`) | Re-read before each change |
| OpenAI (ChatGPT connectors) | OpenAI's published egress list | Inline ranges exceed the 20-rule policy limit; use a Cloudflare IP list in the Bypass and a Cloud Armor Enterprise address group, or keep ChatGPT off until chosen |

## 2. Cloudflare Access (customer's Zero Trust account)

The customer makes these changes; Agent Relay does not change their Cloudflare
account.

1. One self-hosted Access application per hostname (`<domain>`, `api.<domain>`,
   `cast.<domain>`, `history.<domain>`) with an **Allow** policy for staff
   identities.
2. On the vendor routes only, a **Bypass** policy whose *Include* is the vendor
   source ranges (an IP list), on applications covering exactly these
   destinations. Nothing else gets a Bypass:

<!-- edge-routes:bypass:begin -->
```text
api.<domain>/mcp
api.<domain>/cloud/mcp
api.<domain>/cloud/api/v1/mcp
api.<domain>/cloud/api/v1/mcp/*
api.<domain>/.well-known/oauth-protected-resource
api.<domain>/.well-known/oauth-protected-resource/*
api.<domain>/.well-known/oauth-authorization-server
api.<domain>/.well-known/oauth-authorization-server/*
api.<domain>/.well-known/openid-configuration
api.<domain>/.well-known/openid-configuration/*
api.<domain>/cloud/.well-known
api.<domain>/cloud/.well-known/*
api.<domain>/cloud/api/oauth
api.<domain>/cloud/api/oauth/*
history.<domain>/v1/ingest
history.<domain>/v1/events
history.<domain>/v1/delivery
history.<domain>/v1/delivery/*
history.<domain>/v1/auth/token/refresh
history.<domain>/v1/sessions
history.<domain>/v1/sessions/*
```
<!-- edge-routes:bypass:end -->

   Print it with real names: `python3 scripts/selfhost/edge-routes.py access-bypass
   --api-host api.<domain> --history-host history.<domain>`, adding `--native`
   for native-ingest History (it lists `/v1/turns` instead of `/v1/ingest`, to
   match the Cloud Armor rules). Those applications
   keep the staff **Allow** policy too, so the Desktop app passes there through
   WARP.
3. **WARP for the Desktop app.** The Desktop app calls the api, cast and history
   hosts directly and cannot complete a browser sign-in. Enrol staff laptops in
   the WARP (Cloudflare One) client under the customer's Zero Trust
   organisation, with the same identity provider, then turn on the WARP
   authentication identity setting on **each** Access application (named
   "Authenticate with Cloudflare One Client" in newer dashboards) and allow it
   in the staff policy. Enrolment alone is not enough. Access then admits the
   device's requests and adds the header.
   Test one laptop end to end (sign-in, a long Relaycast connection, a session
   upload) before rolling out.

## 3. Origin secret header and rotation

Cloudflare adds the secret header with a Transform Rule (request header
modification) on the four hostnames; Cloud Armor rule 100 refuses requests
without it. Rotation without downtime:

1. Add a new Secret Manager version with a random value
   (`openssl rand -hex 32 | gcloud secrets versions add <secret> --data-file=-`);
   never print it.
2. Apply Terraform with both values, `{"name":"x-origin-auth","values":["<old>","<new>"]}`.
   Traffic with either value is admitted.
3. The customer switches the Transform Rule to the new value.
4. Apply Terraform with only the new value and disable the old version.

Rotate after any exposure of the value. A leaked value alone does not open the
load balancer (rule 150 refuses connections from outside Cloudflare's network);
the residual is another Cloudflare customer who holds it.

## 4. Prove it

Run from a machine that is not in a vendor range and not enrolled in WARP, after
every edge or Access change:

```sh
scripts/selfhost/probe-access-invariant.sh --app-host <domain> --api-host api.<domain> \
  --cast-host cast.<domain> --history-host history.<domain> --lb-ip <LB IP> \
  --secret-cmd 'gcloud secrets versions access latest --secret <secret> --project <project>' \
  --origin-ca origin_ca_rsa_root.pem
```

`--origin-ca` is Cloudflare's Origin CA root certificate (from Cloudflare's
Origin CA documentation): the secret is sent only to an origin certificate that
verifies against it, through curl's standard input, never its arguments. If the
load balancer serves a certificate not issued by Cloudflare's Origin CA, give
that certificate's CA instead; otherwise the with-secret checks fail (safely). Add
`--native` for native-ingest History.

Every line must say `ok`: a forged header is stopped by Access on every staff and
vendor route (each route and a child of it), and direct connections to every
host are refused with and without the secret.
Then check the positive paths: a Claude connector completes OAuth and lists tools,
and a WARP-enrolled laptop signs in to the Desktop app and uploads a session.
