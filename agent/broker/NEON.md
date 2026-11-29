# Neon read-only metadata gateway

The reusable protocol and tests live in [layered-agents](https://github.com/AgentWorkforce/layered-agents/blob/main/docs/credential-broker.md). This directory owns deployment configuration.

The gateway is implemented and tested with fake upstream adapters; it is
**not activated**. It keeps the real Neon API key on the broker host and issues
15–60 minute broker capability tokens for one project and profile, tied to the
verified requester's immutable Relay agent id. These are not Neon API keys.
The gateway enforces reads itself, so a broad parent key is never handed out.

Native Neon management credential issuance remains **unsupported**. Do not
return a Neon API key to an agent, regardless of a request's `readOnly` flag,
delivery encryption, a project scope, or an operator's more powerful parent
key. the shared engine’s Neon support descriptor exposes this availability decision without reading any
credential. Installing a CLI does not authenticate it or enable issuance.

## Exact gateway access

The server binds only `127.0.0.1:8981`. It permits these GET requests under
`/api/v2/projects/<exact-capability-project>`:

- Project details (no suffix)
- `/branches`
- `/endpoints`
- `/operations`
- `/branches/<branch-id>/databases`

Every other endpoint and method is refused. This includes role/password,
connection-string/URI, credentials, organization and API-key endpoints.
Queries, bodies, method-override headers, encoded paths, dot segments,
backslashes and alternate hosts are refused before any upstream request.
The upstream host is fixed to `https://console.neon.tech`, redirects are
refused, calls time out, and responses are capped at 1 MiB and 100 list items.
When a list exceeds that item cap, or Neon's branch/operation pagination reports
a continuation, the response adds `truncated: true`. It never forwards the
provider's cursor. Complete list responses keep their existing shape.

Responses contain only explicitly selected metadata fields: ids, names,
state, timestamps and selected compute limits. SQL, connection strings,
passwords, role details, nested settings, upstream errors and upstream
headers are never forwarded. Returned objects must belong to the selected
project or branch. Exact credential values are scrubbed even if echoed into
a metadata field. Successful reads are audited before delivery. Refused tokens,
methods, paths and project scopes also produce bounded audit events; identity
comes only from verified claims, otherwise literal `unverified`. No supplied
token, raw request path, headers or body is written into those refusal events.
The signing
key and native Neon API key never appear in capabilities or audit records.

No HTTP route mints capabilities. the shared engine’s `requestNeon` accepts only a verified
Relay DM to layered-infra-ops, checks the configured workspace and profile,
consumes the broker's shared replay receipt, and returns an encrypted envelope.
It needs the signing key but never reads the native Neon key.

## Provider constraints

The current [API-key documentation](https://neon.com/docs/manage/api-keys)
states that management keys remain valid until revoked. Organization keys
have administrator access; project-scoped keys have Editor access and can
modify resources. The [create-organization-key API](https://neon.com/docs/reference/api/organizations/create-org-api-key)
accepts a key name and optional project, with no read-only permission or
expiry argument. A broker-side deletion timer is not a provider-enforced
token expiry.

The [permissions model](https://neon.com/docs/manage/user-permissions) has an
additional trap: an organization Viewer may create projects and becomes an
Admin on projects it creates. For read-only metadata access, use a dedicated
Collaborator identity with explicit Viewer grants on the intended projects,
no higher grants and no broader memberships. Permissions are additive.
That can restrict a user-backed personal key's access, but does not give it
a hard expiry. A read-only Postgres role or replica also does not make a
management API key read-only. Metadata Viewer does not provide connection
strings or SQL access; data reads require a separate database-only profile.

These facts were checked against the official documentation on 2026-11-29.
There are no Neon project identifiers or credentials configured by this change.

## Install without authenticating

The [Neon CLI](https://neon.com/docs/cli/install) accepts `NEON_API_KEY`; never
use an admin token as a fallback. This helper pins the npm `neonctl` package
at 9.10.0, which provides both `neon` and `neonctl` commands:

```sh
bash agent/broker/install-neon-cli.sh plan
bash agent/broker/install-neon-cli.sh install
```

The helper installs CLI code only and runs version checks. It does not read
`NEON_API_KEY`, start browser authentication, create projects or mint keys.
Invoke it from the host's reviewed lane rollout; don't modify the broker's
immutable installed code or its pinned revision in place.

The pinned CLI's official source exposes a hidden `--api-host` option
([CLI implementation](https://github.com/neondatabase/neon-pkgs/blob/main/packages/cli/src/index.ts)).
Stock CLI compatibility with this intentionally narrow gateway is unqualified;
commands can make extra requests that are refused. Use the dedicated
`layered-neon-read` client below. It accepts named resources, never arbitrary API
paths, URLs, methods, bodies or headers.

## Activate only after review

1. Choose exact Neon project ids and a dedicated upstream identity. Prefer
   Collaborator with only per-project Viewer grants for defense in depth;
   the gateway still enforces the same read boundary even if the parent key
   has broader permissions. Do not create or distribute a project Editor key
   as a purported read-only token.
2. Install the shared layered broker at a reviewed immutable
   `broker-engine.ref`. Its `neon-request` route accepts only a verified Relay
   message id through the deployment wrapper.
3. Create `/etc/layered-credential-broker`, root:credbroker 0750, and install
   `neon-policy.example.json` as `neon-policy.json`, root:credbroker 0640. Fill in
   the actual broker Relay workspace id and exact project ids. Each profile
   also requires `requesterIds`, an explicit list of immutable Relay agent ids
   allowed to use it. A profile's name is a selector, not an entitlement;
   workspace membership alone grants no profile. The examples use empty lists,
   which validly deny everyone until an operator pins verified requester ids.
   Missing or malformed requester lists make the policy invalid. Resolve each
   id through the broker's verified `whois` lookup before adding it; never pin
   a display name. Re-registering the same name with a new id grants no access.
   Removing a requester, profile or project and restarting the gateway stops
   its existing tokens as well as new issuance.
4. Load `/run/layered-credential-broker/neon-api-key` and
   `/run/layered-credential-broker/neon-signing-key` through a reviewed runtime secret
   loader, both root:credbroker 0640. The latter is exactly 32 cryptographically
   random bytes encoded as canonical base64. Do not put a key in argv, Relay
   or this repository. Both files are runtime-only; boot must reload them.
   The issuer reads only the signing key, using `readNeonSigningKey`; the
   gateway reads both using `readNeonProtectedFile`. Missing, symlinked,
   non-root-owned, group-writable or world-readable files are refused.
5. Create `the configured broker state directory`, credbroker:credbroker 0700. Start
   `layered-neon-gateway` as the credbroker user.
   Keep its separate `gateway-audit.jsonl` single-writer; ship it using the
   existing reviewed audit mechanism before production use.
6. Prove an authorized read and rejected mutation against a synthetic or
   approved target project, along with key custody, requester identity,
   project scope, expiry and audit shipping. The tests use fake upstream
   responses; they do not establish actual Neon authentication.

No secret, project id, host service or remote ingress was installed by this
change. Parent-key rotation replaces the runtime file atomically and restarts
the gateway; revoke the previous key through Neon when no caller uses it.
Signing-key rotation requires stopping issuance, replacing the runtime file,
restarting the gateway, then resuming issuance. It invalidates all old tokens.
Capabilities are stateless and have no individual revocation endpoint.

Loopback is deliberate. Remote agents need a separately authorized secure
tunnel to this listener; do not expose it on `0.0.0.0` or through public ingress
without a reviewed deployment. `layered-neon-read --port` selects a local tunnel's
port (default 8981) and cannot choose a remote host.

## Request and read

Make a one-time recipient key with the existing broker client:

```sh
layered-broker-client keygen --name my-neon-read
```

DM layered-infra-ops the following JSON alone:

```json
{
  "provider": "neon",
  "profile": "metadata-read",
  "project": "exact-neon-project-id",
  "purpose": "Read metadata for my assigned investigation",
  "runTag": "my-neon-read",
  "durationMinutes": 30,
  "delivery": { "kind": "encrypted", "publicKey": "ONE_TIME_PUBLIC_KEY" }
}
```

The lead runs `aws-cred-broker neon-request --message-id ID` after activation
and returns its JSON verbatim. Open that reply on the requesting machine:

```sh
layered-broker-neon-client --name my-neon-read \
  --project exact-neon-project-id --profile metadata-read < reply.json
```

The client writes a new 0600 capability file, deletes the one-time private key
and prints only metadata and the path. Use that path with the dedicated client:

```sh
layered-neon-read --capability-file /private/path/to/capability.json \
  --project exact-neon-project-id --resource branches
```

Other resources are `project`, `endpoints`, `operations` and `databases`
(`--branch br-…` is required for databases). The capability is checked by the
gateway on every call. Delete it when the task ends; it stops working at its
signed expiry even if the file remains.

## Native credential requirement remains

Verify both the effective provider permissions and hard expiry using a
dedicated identity on exact projects. Keep parent credentials in the broker's
protected runtime custody, never in a request body, log, argv or Relay
message. Preserve Relay identity verification, replay checks, encrypted
delivery and auditing. Until a provider contract satisfies both requirements,
report native Neon key issuance as unsupported. The broker gateway is a
separate credential system and must be reported as such.
