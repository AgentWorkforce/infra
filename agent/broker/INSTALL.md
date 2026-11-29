# Broker engine installation boundary

Infra owns provisioning, policy and credential hydration. The shared broker
implementation and provider tests live in `AgentWorkforce/layered-agents`.
`agent/broker-engine.ref` is intentionally blank: this change activates no
engine revision and does not advance the existing `agent/broker.ref`.

With a blank shared pin, lane setup keeps the legacy AWS installation from
`broker.ref`. A reviewed 40-character lowercase commit in `broker-engine.ref`
selects the shared engine from the fixed layered-agents repository. Setup
verifies the fetched commit, archives `src/broker` and the exact package
manifests, installs the locked runtime dependencies without package hooks,
and places root-owned code under `/opt/layered-credential-broker/<commit>`.
Source and dependencies contain no runtime secrets. Setup grants read and
traverse access without group/other write access, even under `umask 077`, and
repairs those permissions before reusing a cached installation.
Node 24 runs its TypeScript CLI directly. No branch, npm latest release or
ambient checkout selects executable code. A malformed pin, fetch mismatch,
missing source or failed dependency install disables the sudo entry and audit
shipping timer; setup never silently returns to the legacy engine.

The wrapper preserves `/var/lib/aws-cred-broker/state`, `creds`, the existing
observer token and broker AWS profile. It explicitly supplies the deployment's
Relay name, audit destination, and these shared-engine inputs:

| Input | Host path |
| --- | --- |
| AWS policy | `/etc/layered-credential-broker/aws-allowlist.json` |
| Provider policy directory | `/etc/layered-credential-broker` |
| Ephemeral credentials and caches | `/run/layered-credential-broker` |
| Sanitized Azure parent health only | `/run/agent-host/azure-agentrelay-status.json` |

The protected policy directory is root:credbroker 0750. Install reviewed policy
files root:credbroker 0640; preserve each provider's stricter custody checks.
The AWS runtime policy must include the separately reviewed private account
configuration. The engine bundles no account or workspace grants. Missing
configuration denies issuance. Azure's Blob-only credential is a separate
runtime input (`azure-blob-credential.json`); never copy the operator's Owner
credential into that directory or the broker account.

Before deploying the changed refresh script, provision
`gcp-workload-identity.expected.json` in the selected policy directory, with
root ownership and no group/world write permission. For the legacy installer
the directory is `/etc/gcp-cred-broker`; for the shared installer it is
`/etc/layered-credential-broker`. Example **fake** metadata:

```json
{
  "audience": "//iam.googleapis.com/projects/100000000001/locations/global/workloadIdentityPools/example/providers/example-aws",
  "service_account_impersonation_url": "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/example-operator@example-project.iam.gserviceaccount.com:generateAccessToken"
}
```

Use the approved WIF audience and exact source impersonation URL locally.
Refresh removes previous broker credential copies first. It copies only an
external-account config matching both protected expected fields. An absent,
symlinked, non-root-owned, writable or mismatching expectation leaves the
broker copy absent. The agent's existing operator CLI login is independent;
service-account private keys are never copied into broker custody.

Changing a source pin is an installation choice, not approval of an IAM
grant, policy scope, runtime credential or live rollout. Review the exact pin
and configuration under the existing owner rollout gates, keep the retained
state, and qualify encrypted issuance, denied writes, expiry and audit before
reporting a provider operational. No host update or cloud mutation is part of
this adapter change.


Azure operator hydration remains an explicit infrastructure installation from
`agent/broker/azure-hydrate.py`, `.service` and `.timer`, as described in
[AZURE.md](AZURE.md). Neither broker pin fetches, installs or upgrades those
root-only assets. They are deliberately omitted from EC2 bootstrap to retain
its 16 KiB size limit. Broker setup leaves an existing operator helper, timer
and runtime credential unchanged.

A replacement host needs the separately installed helper and units, the
protected `/etc/azure-operator/profile.json`, and the explicitly authorized
hydration procedure before Azure operator readiness can be established.
Do not substitute the broker's Blob-only credential for that operator profile,
or copy the Owner secret into broker custody. Missing private configuration or
health proof remains fail closed. A source checkout or engine pin alone does
not establish Azure readiness or perform operator credential onboarding.
