# Neon CLI and read-only credential status

Neon management credential issuance is **unsupported**. The broker must not
return a Neon API key to an agent, regardless of a request's `readOnly` flag,
delivery encryption, a project scope, or an operator's more powerful parent
key. `src/neon.ts` exposes this availability decision without reading any
credential. Installing a CLI does not authenticate it or enable issuance.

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

## Before activating any future issuance

Verify both the effective provider permissions and hard expiry using a
dedicated identity on exact projects. Keep parent credentials in the broker's
protected runtime custody, never in a request body, log, argv or Relay
message. Preserve Relay identity verification, replay checks, encrypted
delivery and auditing. Until a provider contract satisfies both requirements,
report Neon as CLI installed/authentication unconfigured/issuance unsupported.
