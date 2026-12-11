# Agent Relay self-host safety checks

## Installing on EKS + RDS: configure-rds.sh

For an existing EKS cluster with RDS, OpenSearch FGAC, Pod Identity, an ALB
and Okta, the step-by-step recipe in
[`recipes/eks-rds-okta/`](recipes/eks-rds-okta/README.md) wraps this script
with preflight, triage, OpenSearch roles, ingress, Okta and verification.

`configure-rds.sh` is the primary install path for EKS with RDS. From the folder
that holds your filled-in `values.yaml`, with the RDS master password at hand:

```sh
RDS_HOST=<endpoint> HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay \
  HELM_EXTRA_VALUES="values-eks.yaml values-eks-native.yaml" \
  bash configure-rds.sh
```

The published chart is pulled at the release's chart version (see "Installing
from the published chart" below), so no checkout is needed. From an infra
checkout of the release tag, `HELM_CHART=charts/agent-relay` works too.

It uses the master login only for setup. It creates one owner and one runtime
login per service, writes the five install Secrets in the shapes the chart
checks (`examples/aws/secrets/01-05`), and generates the application keys.
Keys that already exist are never replaced. It also pins the RDS CA and image
digests in `values.yaml`, runs `helm upgrade`, waits for the migrations,
activates the search logins (`rds-setup.sh post`) and re-runs a search
bootstrap that ran too early. It finishes with `helm test`, mints the first
sign-in key, and ends with a plain HEALTHY, UNHEALTHY or INCOMPLETE line and
what to do next. It writes the HoopDb layout and first-admin settings into
`values.yaml`, so a later plain `helm upgrade` with the same `-f` files keeps
them. `--help` lists every setting.
`RELEASE_VERSION=checkout` runs this checkout's scripts and chart as they are
(the default pins a release).

Before it changes anything (even with `--reset-databases`) it checks that every
ServiceAccount the release uses for S3 or OpenSearch has an EKS Pod Identity
association, and stops with the exact `aws eks create-pod-identity-association`
line for each one missing. `POD_IDENTITY_ROLES="agent-relay-worker=arn:aws:iam::<account>:role/<role>,..."`
creates them instead and restarts their pods. Without AWS credentials (or off
EKS) it reports that and goes on; `POD_IDENTITY_STRICT=1` stops it. At the end it
runs the full diagnostic, including the search bootstrap and one signed
OpenSearch request from inside the cluster as the search indexer, and prints one
table: migrations, Secrets, database logins and CA, Pod Identity, S3, search
bootstrap, OpenSearch auth, every Deployment, and helm test. It exits 0 only
when every row passes. Two UNKNOWNs a healthy new install often has are, when
present, counted as passes and noted under the table: an installer login that
may not call `iam:SimulatePrincipalPolicy` (the associations themselves were
read), and no sessions ingested yet.

Before anything changes on an existing install it writes a private backup of
the five install Secrets, every key and value (the encryption keys included),
to `$STATE_DIR/backups/<time>-before-<pid>/secrets.json` (0600), proves it
against the cluster byte for byte, and stops if it cannot. Only helm's own
`release: not found`, with no install Secret, counts as a fresh install; an
unreachable cluster or a missing context stops. A second backup is taken after
the Secrets are written. An application key the cluster holds is never
rewritten, and a local copy of it is never deleted.

It then checks, read-only and as the master, what the master login owns in
`relaycontrol`, `relaycast` and `hoopdb` and the rows in their key tables, and
prints one decision: `in place OK`, `reset needed` (only the install seed: one
bootstrap admin, one organization, no workspace), `data present: STOP`, or
`UNKNOWN` when not every database could be checked (the run stops then).
`--check-databases` runs only that check (exit 0 for in place OK, 2 for another
decision, 1 when it could not check). Tables the
master owns in `relaycontrol` or `relaycast` (an install whose migrations ran
as the master) stop the run unless you choose:

- `--reown-master-objects`: hands them (schemas, tables, views, sequences,
  types, routines; not extension members) to `control_owner` /
  `relaycast_owner` in one transaction per database, nothing dropped, every row
  kept; anything else the master still owns there rolls it back;
- `--reset-databases`: only when nothing is stored (refused whenever a key
  table holds rows beyond the install seed, or a count cannot be read).

If the dedicated logins exist but this machine has none of their saved
passwords (the install ran from another machine), it stops before writing any
Secret. Run it on that machine, copy its `$STATE_DIR/passwords`, or rerun with
`--rekey-missing-logins`: new passwords for exactly those dedicated logins
(never the master), generated once into a private journal before any SQL, set
in one transaction, each proven by signing in, then saved and read back before
the journal is removed. A failed or interrupted re-key keeps the journal and
blocks a plain rerun; rerunning with the flag reuses the same passwords.

The setup key is minted through a port-forward on a local port kubectl picks
and binds itself, never a fixed port another program could already hold, and
the bootstrap token never appears on a command line.

Hand-written Secrets are the bring-your-own option (SOPS, SSM, a DBA who
creates the logins: docs/self-hosted-rds-manual-setup.md). They must pass the
chart's `databaseGuard`, which refuses an install whose URLs log in as the RDS
master, share a login between roles, or have the wrong shape (§1.13 there).

`prepare-gcp-edge.py` prepares non-secret external-GKE edge and Desktop feed
configuration locally. See [the configuration guide](../../docs/gcp-install/EDGE-DESKTOP-CONFIG.md).

For first-admin recovery and device-code inventory, lookup and approve/deny,
use the [operator login runbook](../../docs/operator-device-login.md). Its
standalone in-pod helper is separate from the read-only safety checks below;
only its explicit approve/deny actions change a device request.

`verify-agent-relay.sh` performs a read-only, non-secret smoke check of an
installed agent-relay Helm suite. It exits nonzero if it cannot prove the
required release, migration, workload, ingress, health, or certificate state.

`pre-upgrade-check.sh` is a separate read-only gate for upgrades. It requires
evidence of a current backup, a successful isolated restore drill, and an
explicit migration-compatibility review that matches the deployed Helm
revision. It also refuses to pass while a selected migration or backup Job is
active or failed.

## Installing from the published chart

Each release's chart is published to
`oci://ghcr.io/agentworkforce/charts/agent-relay` with every subchart inside, and
it is byte-identical to the release's `agent-relay-<chart version>.tgz` asset. A
release's chart version is `.chart.version` in its `release-manifest.json` asset:

```bash
REL=2026.11.19
CHART_VERSION="$(curl -fsSL "https://github.com/AgentWorkforce/infra/releases/download/agent-relay-$REL/release-manifest.json" | jq -r .chart.version)"
helm pull oci://ghcr.io/agentworkforce/charts/agent-relay --version "$CHART_VERSION" --untar
helm upgrade --install agent-relay ./agent-relay -n agent-relay \
  -f agent-relay/values-eks.yaml -f agent-relay/values-eks-native.yaml -f values.yaml
```

`helm pull --untar` is what makes the bundled `values-eks*.yaml` files usable
with `-f`; `helm show values` prints only the top-level `values.yaml`. Nothing is
built, so this needs neither a checkout nor `helm-deps.sh`.
`configure-rds.sh` does the same with
`HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay`, at
`RELEASE_VERSION`'s chart version, and looks up `HELM_EXTRA_VALUES` names such
as `values-eks.yaml` in the pulled chart.

## Building chart dependencies

`helm-deps.sh` runs `helm dependency build` for `charts/sessions-pipeline`,
then `charts/agent-relay`, from the `Chart.lock` files, with no `helm repo add`.
The CloudNativePG and OpenTelemetry charts come from OCI registries; the MinIO
chart is published only at `https://charts.min.io/`, which the script registers
in a throwaway repository config, so your own Helm repositories are neither read
nor changed. Run it from a checkout before installing from `charts/agent-relay`;
the published chart above needs neither.

## Checking values before an install

`check-values.sh` takes the same `-f` files as the helm command and, with no
cluster, lists every values problem at once: example values (the
`examples/aws` domain, bucket, OpenSearch endpoint, org and admin email) still
in your own files, by file and line, then every check the chart makes before
it renders anything (site values, a component value that contradicts them, the
public History origin, OpenSearch URLs, the shared bucket), each with the
value's path and the fix. It exits 0 when it finds nothing.

```sh
scripts/selfhost/check-values.sh -f charts/agent-relay/values-eks.yaml \
  -f charts/agent-relay/values-eks-native.yaml -f values.yaml
```

`--chart oci://... --version <v>` checks a published chart instead of the
checkout; `--allow-example-values` skips the example-value scan.

## Mirroring images to ECR

`mirror-images-to-ecr.sh` copies the images an environment's chart render pins
into that environment's ECR, so it can pull with no GHCR access. It is default
off: without `--apply` it prints the plan and contacts nothing. See its header
for flags, and [the supply chain doc](../../docs/self-hosted-image-supply-chain.md)
for what must be true before an image is used in a customer install.

## Managed RDS bootstrap

`rds-setup.sh` prepares the supported shared-instance AWS RDS layout: separate
`relaycontrol`, `hoopdb`, and `relaycast` databases with distinct owner and
runtime roles. Unlike the verification scripts below, it is intentionally
mutating. Run it only from the approved administrator context for the target
cluster and RDS instance.

The `pre` phase runs before Helm. It retrieves the RDS administrator credential
from AWS Secrets Manager, runs the reviewed bootstrap SQL in short-lived
Kubernetes Jobs, creates the `rds-ca` ConfigMap those Jobs use (with
`global.rdsCa.bundle`, delete it before the first Helm install so the chart can
create its own; a chart-managed `rds-ca` is never rewritten), and writes Secret input files
under a mode-0700 state directory. It never prints passwords or connection
strings.

```bash
export AWS_REGION=us-west-2
export RDS_HOST="$(terraform output -raw database_host)"
export RDS_ADMIN_SECRET_ARN="$(terraform output -raw database_admin_secret_arn)"
export SERVICES_IMAGE='registry.example/sessions-pipeline@sha256:<approved-digest>'
export NAMESPACE=agent-relay
export KUBE_CONTEXT=<approved-kube-context>
export STATE_DIR="$PWD/.private/agent-relay-install"
scripts/selfhost/rds-setup.sh pre
```

Normally `pre` creates `hoopdb`. If the reviewed first-install Terraform
configuration made literal `hoopdb` the provider-created initial database, run
the first command normally. The script proves the database has neither the
`sessions` schema nor HoopDb roles before activation; this classification is
not an ownership-transfer switch.

Merge the generated `secret-files/` entries with the other release-packet
secrets, then create the named Kubernetes Secrets before installing the chart.
Do not commit or archive the state directory in the source bundle. One RDS
instance supports one HoopDb install because a required search role is
server-wide.

`STATE_DIR` keeps the generated role passwords (`passwords/`) and the
connection strings built from them and from the RDS admin credential
(`secret-files/`) in plain text, because `post` and `refresh-admin` need them
later. Keep it on one administrator host or one dedicated, persistent
self-hosted runner (never a GitHub-hosted or ephemeral runner, and never
inside a workflow workspace, cache or artifact), on an encrypted volume. Every
directory must be `0700` and every file `0600`, owned by the user that runs
the scripts; `rds-setup.sh` creates them that way, and
`agent-relay-upgrade.sh --rds-setup` refuses a state directory that group or
others can reach. Check with
`find "$STATE_DIR" \( -type d ! -perm 700 \) -o \( -type f ! -perm 600 \) -print`
(it must print nothing). To retire it, stop the runner and
`rm -rf -- "$STATE_DIR"` (`shred -u` the files first where the filesystem
allows). After that, `post` and `refresh-admin` cannot run for that install;
if the directory may have been exposed, rotate the role and RDS admin
passwords. See
[Upgrading from your own GitHub Actions](../../docs/selfhost-upgrades-github-actions.md#the-state-directory-holds-database-passwords).

After the current Helm migration Job has completed, run the `post` phase. Pass
the exact content-addressed Job name from the selected release manifest. The
script verifies its release/component labels and succeeded status in the
selected context before it activates the read, ingest, and search logins over
verified TLS.

```bash
export RELEASE=agent-relay
export MIGRATION_JOB="$(
  helm get manifest "$RELEASE" --kube-context "$KUBE_CONTEXT" \
    --namespace "$NAMESPACE" |
    yq -r 'select(.kind == "Job" and .metadata.labels."app.kubernetes.io/component" == "hoopdb-migrate") | .metadata.name'
)"
[[ -n "$MIGRATION_JOB" && "$MIGRATION_JOB" != *$'\n'* ]] || {
  echo "expected exactly one current HoopDb migrate Job" >&2
  exit 1
}
kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" wait \
  --for=condition=complete "job/$MIGRATION_JOB" --timeout=20m &&
  scripts/selfhost/rds-setup.sh post
kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" rollout restart \
  deploy/agent-relay-read-api \
  deploy/agent-relay-ingest-edge \
  deploy/agent-relay-search-indexer
```

For an existing administrator-owned install, run `refresh-admin` immediately
before every later upgrade. It rewrites only the local
`secret-files/hoopdb-admin-jobs` inputs with the current RDS administrator
password; never publish them into `agent-relay-secrets` or
`search-indexer-owner`. Create the temporary `hoopdb-admin-jobs` Secret for
the migration/bootstrap Jobs, then delete it after Helm, Jobs and Deployments
succeed. Do not re-run `pre` for this: once `post` has given the session roles
LOGIN, `pre` classifies and preserves the legacy layout. `refresh-admin`
touches no database role and needs no services image.
`agent-relay-upgrade.sh --rds-setup` (implied by `--profile eks-rds-native`)
performs that temporary-Secret flow around `helm upgrade`, and on
`--first-install` runs `post` after the HoopDb migration. For
`pre` and `post`, the services image and optional PostgreSQL client image must
be immutable digest references.

## OpenSearch roles: opensearch-roles.sh

With an FGAC OpenSearch domain, `opensearch-roles.sh` creates or updates the
`relayhistory_indexer` (including `indices:data/read/mget`, #572) and
`relayhistory_reader` roles, adds each IAM role ARN to its mapping with and
without its IAM path, keeps every existing mapping entry, and reads both back.
`--check` only verifies. It reaches a VPC domain through a temporary relay pod
(or `--direct` from inside the VPC), signs with SigV4 (`OS_AUTH=sigv4`) or the
internal master user (`OS_AUTH=basic`), and writes only after every initial
role and mapping read succeeded (existing ones change only by additive JSON
Patch). Run it as the domain's FGAC admin before the install, or when the
search preflight prints a `403 from fine-grained access control` line:

```sh
export INDEXER_ROLE_ARN=<arn> READER_ROLE_ARN=<arn> OPENSEARCH_DOMAIN=<domain> AWS_REGION=<region>
bash opensearch-roles.sh           # apply, then verify
bash opensearch-roles.sh --check   # verify only
```

Details: [docs/self-hosted-eks.md](../../docs/self-hosted-eks.md#opensearch-roles).
Offline tests: `tests/opensearch-roles-test.sh` (in `tests/run-tests.sh`); a
real-OpenSearch proof: `ci/sessions-pipeline-search-preflight/opensearch-proof/roles-script.sh`.

## Verification safety properties

Both scripts:

- runs only read operations (`helm status` and `kubectl get`/`api-resources`);
- never requests Kubernetes `Secret` resources;
- never requests pod logs, rendered manifests, Helm values, or response bodies;
- never prints raw command output, ingress certificate references, certificate
  contents, health URLs, or error responses;
- does not run `apply`, `patch`, `delete`, `rollout restart`, Helm upgrade, or
  any other deployment mutation.

It reads cert-manager `Certificate` status when that API is available. A
`Certificate` can reference a Secret in its spec, but the referenced Secret is
not fetched and its name is not printed.

Neither script proves that a database migration is reversible. Helm rollback
changes Kubernetes release resources; it does not reverse database schema or
data changes.

For load-balancer-terminated TLS without Ingress `spec.tls`, repeat
`--external-tls-host <hostname>` for each expected endpoint. Each hostname must
belong to the selected ingress rules (including any `--ingress-host` filter),
and undergoes the normal chain, hostname and expiry checks. This adds a TLS
verification target; it does not skip TLS checks. Supply explicit per-service
`--health-url` paths when their health endpoints differ from `/health`.

## Requirements

- Bash 4 or newer
- `helm`
- `kubectl`
- `python3`
- `curl`
- `openssl`
- GNU `timeout`
- network access to the Kubernetes API and public ingress endpoints
- read access to Deployments, StatefulSets, DaemonSets, Jobs, Pods, Ingresses,
  and, when installed, cert-manager Certificates

## Pre-upgrade gate

Create three non-secret JSON evidence files. The backup must represent the
currently deployed release revision and a recovery set captured while writes
were quiesced:

```json
{
  "recoveryId": "ar-20261102T180000Z",
  "status": "PASS",
  "providerStatus": "SUCCESSFUL",
  "sourceRelease": "agent-relay",
  "sourceRevision": 7,
  "writesQuiesced": true,
  "artifactsComplete": true,
  "completedAt": "2026-11-02T18:10:00Z"
}
```

The restore evidence must identify the same recovery set and a completed
isolated restore:

```json
{
  "recoveryId": "ar-20261102T180000Z",
  "status": "PASS",
  "isolated": true,
  "allVerificationGatesPassed": true,
  "completedAt": "2026-11-02T19:00:00Z"
}
```

The compatibility evidence must name the source revision and reviewed target.
`databaseMigration` is either `backward-compatible` or `forward-only`.
`rollbackStrategy` must be `database-restore` or `side-by-side-restore`;
`helm-rollback` is deliberately not accepted because it cannot undo database
migrations.

```json
{
  "status": "PASS",
  "sourceRevision": 7,
  "targetChartVersion": "0.1.0",
  "databaseMigration": "forward-only",
  "rollbackStrategy": "side-by-side-restore",
  "reviewedAt": "2026-11-02T19:15:00Z"
}
```

Run the gate immediately before the reviewed `helm upgrade`:

```bash
scripts/selfhost/pre-upgrade-check.sh \
  --context my-gcp-context \
  --namespace agent-relay \
  --release agent-relay \
  --target-chart charts/agent-relay \
  --backup-evidence ./evidence/backup.json \
  --restore-evidence ./evidence/restore.json \
  --compatibility-evidence ./evidence/compatibility.json
```

The default maximum ages are 24 hours for backup evidence, 720 hours for a
restore drill, and 168 hours for compatibility review. Tighten them to match
policy. The reviewed `targetChartVersion` must match `helm show chart` for
`--target-chart`. A passing result is a gate, not permission to mutate the
cluster and not a promise that automatic rollback is safe.

## Post-install and post-upgrade verification

### Basic use

```bash
./verify-agent-relay.sh \
  --context my-gcp-context \
  --namespace agent-relay \
  --release agent-relay
```

The default suite selector is:

```text
app.kubernetes.io/instance=<release>
```

Override it when the chart uses another release label:

```bash
./verify-agent-relay.sh \
  --namespace agent-relay \
  --release agent-relay \
  --selector 'app.kubernetes.io/part-of=agent-relay'
```

Run `./verify-agent-relay.sh --help` for all options.

For the current native History architecture, add
`--require-native-history`. That gate requires the read API, ingest edge and
search indexer Deployments; rejects RelayAuth and any leftover standalone
RelayHistory Deployment; and
requires Relay Control to use `RELAYHISTORY_BACKEND=native` without either
legacy URL environment variable.

After the read-only gate passes, the end-to-end proof uses the ingest edge for
an idempotent session upload and polls the read API until the session is
visible in Dashboard list, replay and search:

```bash
./verify-agent-relay.sh \
  --context my-gcp-context \
  --namespace agent-relay \
  --release agent-relay \
  --require-native-history \
  --health-url https://relay.example.com/healthz \
  --health-url https://api.relay.example.com/healthz \
  --health-url https://cast.relay.example.com/health \
  --health-url https://history.relay.example.com/healthz

./e2e-gcp-proof.sh \
  --context my-gcp-context \
  --namespace agent-relay \
  --secret agent-relay-secrets \
  --base-domain relay.example.com \
  --require-public
```

History is always native, so the proof has no History profile to choose
(`--history-profile pipeline` is still accepted and changes nothing).

The e2e proof creates disposable workspaces, agents and session data, then
removes them in its cleanup case. It emits `CASE|...` records and ends with
`E2E_RESULT=PASS` only when the session upload, Dashboard reads/search,
tenant isolation, restart durability, public edge and cleanup pass.

### What is proved

1. **Release:** `helm status --output json` reports `deployed`.
2. **Migrations:** matching Kubernetes Jobs have `Complete=True`, no failed
   attempts, and no incomplete Jobs.
3. **Workloads:** release Deployments, StatefulSets, and DaemonSets have
   observed their current generation and have all desired replicas ready and
   updated.
4. **Pods:** selected Pods are running with every regular container ready, or
   have successfully completed.
5. **Ingress:** matching Ingresses exist, expose rule hosts, and have admitted
   load-balancer addresses.
6. **Health:** every explicit or derived endpoint returns an HTTP 2xx response.
   The response body is discarded.
7. **Certificate:** each selected TLS ingress host completes a trusted TLS
   handshake, matches its hostname, and remains valid for the configured
   minimum period. TLS hosts come from Ingress `spec.tls`, or, for a GKE
   Ingress without `spec.tls`, from the rule hosts of an Ingress that names a
   ManagedCertificate in its `networking.gke.io/managed-certificates`
   annotation. cert-manager `Certificate` readiness is also checked when
   available.
8. **Managed certificate:** every GKE ManagedCertificate named by a selected
   Ingress reports `certificateStatus: Active` and its domains cover the
   hosts it serves.

`--ingress-host HOST` limits derived health URLs, TLS hosts, and certificate
references to that one host, even when it shares an Ingress with other hosts.

Migration Job completion proves only that the selected Job completed. It does
not prove application-version compatibility, downgrade compatibility, or
migration reversibility; those are pre-upgrade review inputs.

By default, health URLs are derived as:

```text
https://<ingress-rule-host>/health
```

For charts with another health route, set `--health-path`:

```bash
./verify-agent-relay.sh \
  --namespace agent-relay \
  --release agent-relay \
  --health-path /healthz
```

The services behind the agent-relay GKE Ingress do not share a health path
(relay-webapp, relay-control, and the native read API serve `/healthz`;
relaycast serves `/health`), so no single `--health-path` passes for every
host. For the GKE umbrella, supply one URL per host instead:

```bash
./verify-agent-relay.sh \
  --namespace agent-relay \
  --release agent-relay \
  --health-url https://relay.example.com/healthz \
  --health-url https://api.example.com/healthz \
  --health-url https://cast.example.com/health \
  --health-url https://history.example.com/healthz
```

Here `relay.example.com` is `gkeIngress.hosts.root` (served by
relay-webapp), and `api`, `cast`, and `history` are the other
`gkeIngress.hosts` values.

Or supply one or more exact endpoints:

```bash
./verify-agent-relay.sh \
  --namespace agent-relay \
  --release agent-relay \
  --health-url https://relay.example.com/health \
  --health-url https://api.example.com/healthz
```

Health URLs containing user information, passwords, query strings, or fragments
are rejected. URL paths and hosts are not included in proof output. Do not put
tokens or other secrets in a health URL path.

### Migration selection

Without an override, Jobs are first selected by the suite selector, then
identified as migrations when their name or common component labels contain
`migration`, `schema`, `database-setup`, or `db-setup`.

If the chart uses another convention, select its migration Jobs explicitly:

```bash
./verify-agent-relay.sh \
  --namespace agent-relay \
  --release agent-relay \
  --migration-selector 'app.kubernetes.io/component=database-migration'
```

The verifier is evidence-oriented: no discoverable migration Job is a failure.
Use `--allow-missing-migrations` only when successful Jobs are intentionally
deleted and migration proof is provided elsewhere.

### Intentional exceptions

Strict checks can be relaxed for known deployment shapes:

- `--allow-missing-migrations`
- `--allow-missing-workloads`
- `--allow-missing-ingress`
- `--allow-no-tls`

Each accepted exception produces a `PROOF|SKIP|...` record, so omitted evidence
is visible rather than silently treated as success.

### Proof output and exit status

Output is line-oriented and suitable for CI logs:

```text
PROOF|PASS|release|status=deployed
PROOF|PASS|migrations|jobs=1 complete=1
PROOF|PASS|workloads|controllers=4 ready=4
PROOF_RESULT=PASS
PROOF_COUNTS pass=10 fail=0 skip=1
```

The final result is `PASS` only when there are no failed checks. Exit code `0`
means `PASS`, `1` means one or more checks failed, and `2` means invalid usage.

## Operator support scripts (support/)

One-file scripts an install owner runs against a live install, each writing a
`<name>-<time>.txt` log in the working directory to send back to Agent Relay
support. None holds a deployment-specific value; each finds the install from the
kube context (`NS`/`RELEASE` default `agent-relay`).

| Script | What it does |
| --- | --- |
| `support/erase-fix-v2.sh [--check]` | Session delete failing with `erase_step_failed` (`transcriptObjects` or `searchDocuments`): simulates every S3 (and OpenSearch SigV4) call the eraser role makes, adds the missing grants as one additive inline policy after a y/N (the conditional summary-sentinel write needs `s3:GetObject` as well as `s3:PutObject`), verifies, and re-requests the deletes that already failed. |
| `support/erase-s3-check.sh` | Read-only: assumes the eraser role from a pod on the delete's ServiceAccount and runs the bucket reads the delete makes first. |
| `support/webapp-update.sh [--check]` | Moves only relay-webapp to `WEBAPP_DIGEST` (default: the customer profiles' pin) with `helm --reuse-values` on the deployed chart version; stops if relay-control's image moved. |
| `support/relay-control-upgrade.sh [--dry-run]` | Moves only relay-control to the 0.5.49-include-stale image: Control DB preflight, RDS snapshot, upgrade, verify (migration 0113). |
| `support/session-summaries-fix.sh` | Turns on the Sessions list short summaries (`relay-webapp.runtime.sessionShortSummariesEnabled`, `sessions-pipeline.sessionReadApi.summaries.listShortSummary`) with `--reuse-values`, after a y/N. |

Tests: `bash support/tests/support-scripts.sh` (CI: `lint.yml`).

## Syntax checks

Run:

```bash
bash -n pre-upgrade-check.sh
bash -n verify-agent-relay.sh
bash -n opensearch-roles.sh
```

If ShellCheck is installed:

```bash
shellcheck pre-upgrade-check.sh
shellcheck verify-agent-relay.sh
shellcheck opensearch-roles.sh
```
