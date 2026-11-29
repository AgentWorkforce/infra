# GCP credential broker

The broker's `gcp-request` command issues 15–60 minute OAuth access tokens for
fixed service-account profiles. It uses the host's existing AWS workload
identity to impersonate a dedicated target service account. It never vends
the infrastructure operator's Owner token or a service-account private key.
Permissions come from the target's IAM grants, not from request prose or OAuth
scopes. General GCP operations need separately provisioned, least-privileged
profiles; this initial profile grants Viewer on `agent-relay-internal`.

The same Relay DM verification, message-id replay ledger, kernel lock,
encrypted envelope and hash-chained audit log are used as for AWS. GCP does
not accept local identity flags, plaintext/file delivery, caller-selected
service accounts, arbitrary permission fields or implicit profile fallbacks.
Every verified agent in the configured Relay workspace can request a configured
profile. Review this standing grant before activating a profile.

## Activate on layered-infra-ops

1. Review `bash agent/broker/gcp-setup.sh plan`, then run `apply` from an
   authorized operator session. This creates only `agent-cred-reader`, grants
   it project Viewer and lets the existing `infra-ops-agent` impersonate it.
   No long-lived GCP key is created.
2. Verify the target's project and service-account IAM policies. It must have
   only the intended roles, including inherited roles: a token has **all** of
   its target's permissions. Token Creator must apply to this target only.
3. Merge the reviewed broker code and advance `agent/broker.ref` on the
   existing rollout lane. Run the lane setup so `gcp-request` is allowed by
   the broker's sudo wrapper. Do not replace an in-flight pin such as #602.
4. As root on the host, create `/etc/gcp-cred-broker` owned root:credbroker,
   mode 0750. Copy the existing `/run/agent-host/gcp-service-account.json`
   external-account config to `workload-identity.json`, root:credbroker 0640.
   Confirm it is the AWS WIF config for project 950829123328, pool
   `layered-agents`, provider `aws-500268966557`, impersonating
   `infra-ops-agent@agent-relay-internal.iam.gserviceaccount.com`. This is
   identity configuration, not a private key or access token.
5. Copy `gcp-policy.example.json` to `policy.json` in that directory, fill in
   the actual broker workspace id (the existing AWS allowlist's
   `workspaceAuto.workspaceId`), root:credbroker 0640. Missing, symlinked,
   non-root-owned or group/world-writable policy files are refused.
6. Test through a real request from another verified agent. Check its
   decrypted token's identity, expiry and ability to read this project, and
   verify that a write is refused. Check `aws-cred-broker verify-audit` and
   audit shipping. Until these pass, report GCP as prepared, not operational.

The WIF config is refreshed by the operator when its provider changes. There
is no persistent token on the broker: gcloud's output is captured in memory
and encrypted before delivery. Each invocation also uses a temporary gcloud
configuration under `/run/gcp-cred-broker` (tmpfs), including its source-token
cache, removed on success or failure. Consumer token files expire in at most an hour
and should be deleted when the task ends. To disable new issuance, remove the
profile from the root-owned policy; remove Token Creator from the target and
the target's Viewer grant to dismantle the integration. Already minted access
tokens remain usable until expiry unless their IAM permissions are removed.

## Request

Make a one-time key using the existing client:

```sh
node agent/broker/src/client.ts keygen --name my-gcp-read
```

DM layered-infra-ops this JSON alone:

```json
{
  "provider": "gcp",
  "profile": "internal-readonly",
  "purpose": "Inspect project resources for my assigned investigation",
  "runTag": "my-gcp-read",
  "durationMinutes": 30,
  "delivery": { "kind": "encrypted", "publicKey": "ONE_TIME_PUBLIC_KEY" }
}
```

The lead runs `aws-cred-broker gcp-request --message-id ID` and returns its JSON
verbatim. Open the reply on the requester's own machine:

```sh
node agent/broker/src/gcp-client.ts --name my-gcp-read --max-minutes 30 \
  --project agent-relay-internal \
  --service-account agent-cred-reader@agent-relay-internal.iam.gserviceaccount.com \
  < reply.json
```

The client verifies token identity with Google (token in a POST body), writes
a new 0600 access-token file, deletes the one-time private key and prints only
the file path and expiry. Use the printed `gcloud --access-token-file=…`
command. Neither the token nor the operator credential belongs in Relay,
argv, logs or source control. Google Cloud Audit Logs records the target
service account and impersonation chain; the broker audit records requester,
profile, run tag and message id. GCP does not support AWS SourceIdentity.
