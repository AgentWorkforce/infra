# Supabase read-only credential support

The reusable protocol and tests live in [layered-agents](https://github.com/AgentWorkforce/layered-agents/blob/main/docs/credential-broker.md). This directory owns deployment configuration.

Status: issuer adapter and CLI installer prepared; **not activated**. No
Supabase project, OAuth app or credential is configured on layered-infra-ops,
and this change does not create or issue a live credential.

The broker may hand out Supabase credentials only when the provider enforces
read-only access. An environment variable, CLI confirmation prompt, command
wrapper or `read_only=true` client option does not constrain a stolen token.
Never substitute a classic personal access token, a database password,
`service_role`, an anonymous project key or an API key with unknown grants.

## Supported credential boundary

Supabase supports scoped personal access tokens for selected resources and
permissions. Its CLI's browser login creates a token with full account access;
use an explicitly scoped token instead. A database-password connection is
outside the Management token's permissions. See [Personal access
tokens](https://supabase.com/docs/guides/platform/personal-access-tokens).

For automated short-lived issuance, the shared engine’s `supabaseReadonlyIssuer` uses the Management
OAuth refresh grant. Its initial profile accepts **only `projects:read`**,
and the provider's response must name exactly one configured project in
`project_refs`. It refuses null/all-project grants, extra scopes, secret-read
scopes, write scopes, missing scope evidence and lifetimes beyond the request
or profile cap (at most one hour). This gives project metadata access; it does
not enable database queries. The [token endpoint
contract](https://supabase.com/docs/reference/api/v1-exchange-oauth-token)
returns the granted scope, project references and actual expiry.

OAuth scopes are selected on the Supabase OAuth app, and changing them requires
reauthorization. `secrets:read` can retrieve project API keys; it is excluded.
See [OAuth app scopes](https://supabase.com/docs/guides/integrations/build-a-supabase-oauth-integration/oauth-scopes).

## Activation requirements

1. Pick the exact Supabase project and create a dedicated Management OAuth app
   with only Projects Read. Complete a reviewed authorization flow selecting
   that project only. Do not use Supabase Auth's application OAuth server:
   its OIDC scopes do not make database access read-only.
2. Store the OAuth client secret and refresh token in broker-only custody,
   using secret parameter names in code. Never place their values in Relay,
   argv, logs, a PR or source control. Keep the fixed project/profile policy
   root-owned and non-writable by the agent user.
3. Wire `supabaseReadonlyIssuer` into the existing verified-DM broker entry
   point. Do not expose it as an arbitrary local identity command. Verify the
   requester and direct-message recipient, consume each message id once,
   serialize issuance with the broker lock, audit before delivery, and seal
   only the returned access-token payload to the requester's one-time key.
   Include minted access tokens in the audit logger's forbidden-value list.
4. Supply a `SupabaseOAuthStore` whose `load()` reads credentials privately and
   whose `rotate()` atomically persists a replacement refresh token before
   delivery. Refresh credentials stay at the broker; only the access token,
   exact project, read-only scope and actual expiry leave in the envelope.
5. Test a live metadata read, confirm the exact provider grant, and prove an
   unrelated permission is denied without performing a production mutation.
   Until that proof and custody verification pass, report unavailable.

The adapter captures credential errors without returning their details. It
does not control the provider's token duration: a one-hour token is refused
for a fifteen-minute request, rather than labelled with a false expiry.
The integration must handle audit failure without delivering the token.

## CLI installation and use

`agent/supabase-install.sh` installs official Supabase CLI **3.4.0**, checking
the pinned SHA-256 for Linux amd64 or arm64 before installation. It neither
logs in nor loads credentials. The lane must ship and invoke this script to
make installation persistent across host replacement. The [official CLI
installation guide](https://supabase.com/docs/guides/local-development/cli/getting-started)
describes standalone Linux packages; global npm installation is not used.

For a consumer CLI session, load only its issued access token into
`SUPABASE_ACCESS_TOKEN` within a child process's environment, directly from a
0600 credential file. Do not run `supabase login --token TOKEN` or pass tokens
through `sudo env` command arguments. Never attach a database password to the
same supposedly read-only workflow. Delete the consumer's token file after
the task; token expiry remains enforced by Supabase.

To disable new issuance, disable the broker profile or revoke the OAuth
authorization and remove its secret parameters. Revoke the app authorization
for already issued access when required; merely deleting a local token file
does not revoke it remotely.
