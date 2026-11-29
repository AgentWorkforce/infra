# Azure operator credential deployment

This directory owns deployment and custody of an additional Azure operator
identity. It preserves the host's existing Azure subscription, login and
parameter set. The persistent parent credential is root-only; it is never
readable by the credential broker user or delivered to another agent.

Shared provider issuance, request verification, policy, replay protection,
encryption and audit belong to the forthcoming
[layered-agent credential-broker API](https://github.com/AgentWorkforce/layered-agents/blob/main/docs/credential-broker.md).
Use that reviewed engine after its package and rollout are approved. This
deployment does not qualify a Blob profile or implement general Azure
management-plane token vending. An OAuth resource or scope cannot narrow an
Owner token's permissions.

## Private operator profile

Keep all real tenant, application, principal, subscription and AWS identifiers
outside source control. `azure-operator.example.json` contains intentionally
fake values. An operator fills in the real metadata in a separate private
file, then installs it at `/etc/azure-operator/profile.json`. Do not put a
client secret or access token in this profile: it holds only identity metadata
and the name of an SSM parameter.

Create `/etc/azure-operator` root:root 0755 and install `profile.json`
root:root 0600. The service's config path is fixed. Both scripts reject a
symlink, a non-regular file, a non-root-owned file, group/world write access,
unknown fields, malformed UUIDs, an invalid AWS account or region, and an
admin-role ARN whose account differs from `awsAccountId`. SSM parameter names
must be absolute segment paths; reserved `/aws/` and `/ssm/` prefixes are
refused. The account/region/parameter tuple determines the exact SSM resource
and KMS encryption context used for hydration.

For a provisioning session authenticated as a non-root operator, `--config`
can name another root-owned metadata file readable by that operator, with no
group/world write access. It changes only the provisioning input; the systemd
service continues to use `/etc/azure-operator/profile.json`. Select the AWS CLI
profile explicitly with `--aws-profile` when needed; otherwise the operator's
normal AWS CLI credential chain applies. Never put credential values in
command arguments or logs.

## Initial provisioning

1. Review the non-secret plan:

   ```sh
   python3 agent/broker/azure-provision.py plan --config /path/to/private-profile.json
   ```

2. In the explicitly authorized operator session, run the same script with
   `apply`, the same `--config`, and the intended `--aws-profile` if required.
   It verifies the selected AWS destination and Azure tenant/subscription,
   then checks that the configured application object and principal both
   belong to the configured client ID. It refuses an existing SSM parameter
   before appending any new credential.
3. The script appends one application password with a one-year expiry,
   verifies OAuth login and subscription access, and saves the JSON directly
   to the configured SSM SecureString. It never clears existing credentials,
   overwrites the destination or prints a secret. A failed verification or
   save removes only the newly appended password. Record the printed
   non-secret key ID and expiry for rotation/removal.

The SSM save uses a private temporary input file rather than a secret in argv.
Cloud command output is captured. Error messages are sanitized even when the
provider response or authentication error contains a credential.

## Runtime hydration

1. Install `azure-hydrate.py` root-owned 0755 at
   `/usr/local/libexec/azure-broker-hydrate.py`. Install the existing
   `azure-hydrate.service` and `.timer` root-owned 0644 under
   `/etc/systemd/system/`. Install the private operator profile first.
2. Enable the timer and run the service once. It runs at boot and every
   30 minutes. Root uses instance metadata to assume the configured admin
   role for 15 minutes, intersected with an inline policy granting only this
   SSM parameter and SSM-mediated KMS decrypt for its exact encryption context.
   It never loads an interactive user's AWS profile.
3. Before reading config or fetching a secret, hydration removes the previous
   runtime credential and health snapshot. Invalid config, a failed fetch,
   mismatched identity, an expired credential or a failed ARM check leaves
   both absent. A process killed during the fetch cannot leave an old ready
   snapshot behind.
4. After OAuth and the exact subscription's Enabled-state check pass, it
   atomically writes `/run/agent-host/azure-agentrelay-broker.json`,
   **root:root 0600**. The broker user never receives this parent secret.
   It separately writes `/run/agent-host/azure-agentrelay-status.json`,
   root:credbroker 0640, containing only named identity metadata, expiry,
   parameter version and check time. A shared-engine status reader must
   enforce freshness rather than treating a snapshot as permanent proof.

The runtime directory must be root-owned and not group/world writable.
Temporary output files use exclusive, no-symlink creation and are removed
alongside final files on failure. A successful parent check establishes only
operator credential health; it does not authorize a live storage test.

## Rotation and removal

Alert the operator before the recorded expiry. Rotation is a separately
authorized operation: append a replacement application password, verify it,
replace the SecureString atomically, hydrate and prove health, then remove
the old password by its recorded key ID. The initial provisioning script
deliberately refuses an existing parameter, so it cannot silently rotate it.

To retire this identity, disable the timer, remove its runtime credential and
status, delete the configured parameter, remove the dedicated application
password, and remove its separately reviewed RBAC assignments. Preserve the
host's other Azure operator profile. Credential installation or rotation does
not authorize resource creation, deployment or a held qualification run.
