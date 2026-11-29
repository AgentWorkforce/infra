# GCP deployment

The reusable issuer, client, Relay admission and tests live in
[the layered broker engine](https://github.com/AgentWorkforce/layered-agents/blob/main/docs/credential-broker.md).
This directory owns IAM provisioning and protected runtime configuration.
The prepared integration uses the host's AWS workload identity and a dedicated
project Viewer service account; no service-account private key is created.
A cloud-side read probe alone does not establish broker delivery readiness.

Before running `gcp-setup.sh plan`, set `GCP_BROKER_PROJECT`,
`GCP_BROKER_OPERATOR_SERVICE_ACCOUNT` and optionally `GCP_BROKER_READER_ID`
from the private deployment inventory. Review the plan before `apply`.
The script grants Token Creator to the existing operator on this target only,
and Viewer to the target on this project. Review inherited grants too: an
access token has all the target identity's effective permissions.

Activate only through the reviewed immutable `broker-engine.ref` rollout.
Keep `broker.ref` and its existing AWS lane unchanged until that rollout.
Copy the synthetic `gcp-policy.example.json` to protected configuration as
`gcp-policy.json`, selecting the real workspace and exact immutable
`requesterIds`. An empty list denies every requester. Workspace membership
and a familiar display name do not grant a profile.

Provide the reviewed external-account WIF document as
`gcp-workload-identity.json` in the configured broker directory, root-owned
and non-writable by the broker. The lane's protected WIF expectation pins
its audience and impersonation URL; no production identities ship in an
example. The GCP SDK cache must stay on tmpfs and is removed after each mint.

Before reporting operational, prove a verified request, encrypted delivery,
actual Google token identity and expiry, one allowed read and a forbidden
permission. Verify shared replay and audit state. Disable new issuance by
removing the profile; revoke target IAM grants to disable its permissions.
Already issued tokens otherwise last until their provider expiry.
