# Enterprise AWS installation and first-user guide

Use this guide with the customer's platform administrator, identity administrator
and pilot users. `AgentWorkforce/infra` is the installation source of truth;
customer names, account details and credentials belong in a private handoff.

**Status: the complete AWS installation is not ready for customer handoff.**
Terraform, the application charts, and the managed-RDS bootstrap exist, but the
current target still needs a release-approved Sessions Pipeline image and a
complete application acceptance run. Finish the release checks below before
scheduling an installation. The historical EKS and local kind demonstrations
are useful development evidence, not this release.

## Before you start

For a customer-managed corporate VPN connector, the optional
[VPN network profile](vpn-networking.md) creates a separate connector subnet
and fixed egress path in an existing VPC. It does not establish the tunnel or
private API reachability; complete the profile's routing and live checks.

The release owner supplies one tested release packet:

| Required item | What must be ready |
| --- | --- |
| Infrastructure and application versions | An immutable infra commit, chart package and image inventory, including CPU architectures and customer ECR locations. |
| RDS setup | A supported RDS bootstrap/LOGIN procedure, separate service databases, owner/runtime roles, verified TLS and completed migrations. |
| Application wiring | Control sign-in, native ingest/read routes, authoritative PostgreSQL messaging, S3 and the selected OpenSearch/Lambda path tested together. The Sessions artifact includes schema generation `046010`, fresh-install `search_index` read grants, the session-query path and the coordination-overlaps endpoint. |
| Desktop | Signed customer-profile installers, a working download location and the correct server, URL scheme and update feed. |
| Operator controls | Capture policy, pre-upload scrubbing, authorized deletion and disabled add-ons verified in the actual client and app. Do not claim client-side scrubbing until the selected Desktop build contains the release-qualified R9 scrubber. |
| Recovery | A successful isolated restore and a reviewed upgrade/recovery procedure for this exact release. |

The public tag includes a customer-neutral AWS install pack. Verify the outer
release checksum, then the archive's own checksum before combining it with the
private handoff:

```sh
gh release download "agent-relay-$AGENT_RELAY_VERSION" \
  --repo AgentWorkforce/infra \
  --pattern "agent-relay-$AGENT_RELAY_VERSION-install-pack.tar.gz" \
  --pattern SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS
mkdir "agent-relay-$AGENT_RELAY_VERSION-install-pack"
tar -xzf "agent-relay-$AGENT_RELAY_VERSION-install-pack.tar.gz" \
  -C "agent-relay-$AGENT_RELAY_VERSION-install-pack"
(cd "agent-relay-$AGENT_RELAY_VERSION-install-pack" && sha256sum --check SHA256SUMS)
```

`values.yaml` is the neutral EKS base, `overlay.yaml` selects the managed
RDS/native AWS assembly, and `release-images.values.yaml` carries the accepted
immutable images and must be applied last after replacing only its documented
mirror-root placeholder. Customer names, hosts, account IDs, credentials and
private policy values stay in the private values file; they are never release
assets.

Open work is tracked in the [application proof](terraform-helm-application-proof.md),
[database contract](shared-postgres-storage-contract.md) and
[customer controls checklist](enterprise-customer-controls.md). A missing item
blocks the corresponding installation step; do not substitute an older profile.

The customer provides:

- AWS account, region, existing EKS cluster/network, namespace, storage and
  approved administrator/workload identities.
- For operator session erase, a sessions bucket with versioning **Enabled**,
  MFA delete off, no lifecycle rule that expires objects, noncurrent versions
  or delete markers under the session key root and, with the fence-aware
  workers, default encryption none or SSE-S3
  ([Sessions bucket settings](self-hosted-eks.md#sessions-bucket-settings)).
  The AWS environment below creates the bucket with SSE-KMS (`aws:kms`), which
  the fence-aware erase refuses, unless `sessions_bucket_encryption = "AES256"`
  (the `dev`/`staging`/`prod` profiles set it for a new environment; on an
  existing bucket it changes new objects only, see
  [infra#730](https://github.com/AgentWorkforce/infra/issues/730)). For an
  existing bucket:
  `aws s3api put-bucket-versioning --bucket <bucket> --versioning-configuration Status=Enabled`.
- Private app, API, Relaycast and History origins, DNS, trusted TLS certificates
  and laptop VPN/ZTNA access. A supported shared app/API host is optional;
  Relaycast and History still need their own origins.
- ECR/artifact import access, the secret delivery system, allowed egress and the
  customer's telemetry destination.
- SSO issuer/client configuration, first owner email, organization and pilot
  workspace. Register `<app origin>/login/oidc/callback` with the IdP.
- Supported Desktop operating systems, approved branding, retention and recovery
  requirements. Keep all credentials in the approved secret system.

## 1. Check the administrative environment

**Who:** customer platform administrator.

Use the approved admin runner. Import the pinned source bundle if that runner
cannot reach GitHub. With a normal repository checkout:

```sh
git clone https://github.com/AgentWorkforce/infra.git
cd infra
git checkout --detach "$INFRA_REF"
git rev-parse HEAD
aws sts get-caller-identity
kubectl config current-context
```

`INFRA_REF` comes from the release packet. Compare the commit, AWS account,
region and Kubernetes context with the private handoff before continuing.
Install the release's supported Terraform, Helm, kubectl, Node and Python tools.

For an existing EKS cluster, inventory its private networking, load-balancer
controller, storage, Pod Identity and required access. Follow the
[foundation instructions](../terraform/examples/aws-foundation/README.md) for
missing prerequisites; do not create or adopt a second cluster accidentally.

In a brand-new AWS account, first complete the foundation's
[account prerequisites](../terraform/examples/aws-foundation/README.md#account-prerequisites):
create the missing `AWSServiceRoleForAutoScaling` and
`AWSServiceRoleForAmazonOpenSearchService` service-linked roles, then the
durable KMS key from the reference
[key policy](../terraform/examples/aws-foundation/kms-key-policy.json.example).
Without them the key policy is rejected, managed nodes never launch, or the
OpenSearch domain create fails.

When foundation creates the cluster, finish its Kubernetes prerequisites after
the foundation apply and before step 2, in this order (details in
[After apply](../terraform/examples/aws-foundation/README.md#after-apply)):

```sh
LBC="$(terraform output -json load_balancer_controller)"  # null unless enable_load_balancer_controller = true
aws eks update-kubeconfig --name "$(jq -r .cluster_name <<<"$LBC")" --region "$(jq -r .region <<<"$LBC")"
# 1. AWS Load Balancer Controller
helm repo add eks https://aws.github.io/eks-charts && helm repo update eks
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --version 3.6.2 --namespace kube-system \
  --set clusterName="$(jq -r .cluster_name <<<"$LBC")" \
  --set region="$(jq -r .region <<<"$LBC")" \
  --set vpcId="$(jq -r .vpc_id <<<"$LBC")" \
  --set serviceAccount.create=true \
  --set serviceAccount.name=aws-load-balancer-controller
kubectl -n kube-system rollout status deployment/aws-load-balancer-controller
# 2. Encrypted, retained gp3 StorageClass
terraform output -json storage_class_manifest | kubectl apply -f -
```

Run these from the initialized foundation root. Without the controller no
Ingress gets a load balancer; without the StorageClass no persistent volume binds.

**Checkpoint:** the admin runner and a pilot laptop can reach the intended
network, and the deployment identity can manage only the approved resources.

## 2. Provision or bind the AWS data services

**Who:** customer platform administrator.

Use the [AWS environment instructions](../terraform/examples/aws-environments/README.md)
and the matching `profiles/*.example` files. Fill in the customer's existing
resource IDs and approved sizing. Keep the private variables and backend files
outside the checkout, with restricted permissions. Foundation, data and
application state have separate keys.

```sh
python3 terraform/scripts/aws-environment.py plan \
  --variables /approved/private/customer.tfvars.json \
  --backend /approved/private/customer.backend.json
python3 terraform/scripts/aws-environment.py show \
  --variables /approved/private/customer.tfvars.json \
  --backend /approved/private/customer.backend.json
```

Review the saved plan: account, region, existing versus new resources, cost,
networking, backups and retention. After approval of that exact plan, use its
recorded digest:

```sh
python3 terraform/scripts/aws-environment.py apply \
  --variables /approved/private/customer.tfvars.json \
  --backend /approved/private/customer.backend.json \
  --approve-plan "$PLAN_SHA256"
python3 terraform/scripts/aws-environment.py output \
  --variables /approved/private/customer.tfvars.json \
  --backend /approved/private/customer.backend.json
```

The plan grants the search indexer and session-read roles read-only access to
the environment's own sessions bucket (and its `kms_key_arn`, when set) by
default; there is no separate step. Without it uploads are accepted but no
session reaches the dashboard. See
[Search access to the sessions bucket](../terraform/examples/aws-environments/README.md#search-access-to-the-sessions-bucket)
for the opt-out and for environments applied before this default.

Retain the plan/apply receipt and non-secret `verification.json`. Reconcile a
failed apply before preparing another plan. Preserve state and backup storage.

**Record the application namespace now.** Every workload Pod Identity
association is bound to the environment's namespace, which defaults to
`agent-relay-<environment>` (for example `agent-relay-dev`), not `agent-relay`.
Pods installed into any other namespace run without AWS access. Take it from
`verification.json` and use it for every later step:

```sh
export NAMESPACE="$(jq -r .namespace terraform/.runs/<account>/<region>/<environment>/verification.json)"
```

**Checkpoint:** actual RDS, S3 and selected search/function resources match the
reviewed inventory and are privately reachable from the intended workloads.

## 3. Bootstrap the service databases

**Who:** the named database provisioning operator, then each service's migration owner.

The AWS target is **one RDS instance with separate logical databases**:

| Service | Database | Schema | Migration owner | Runtime role |
| --- | --- | --- | --- | --- |
| Control | `relaycontrol` | `public` | `control_owner` | `control_api_runtime` |
| Pipeline / HoopDb | `hoopdb` | `sessions` | `hoopdb_owner` (fresh installs) | `sessions_pipeline_runtime` |
| Relaycast | `relaycast` | `public` | `relaycast_owner` | `relaycast_runtime` |
| Relayfile, if selected | `relayfile` | `public` | `relayfile_owner` | `relayfile_runtime` |

Use the accepted [database bootstrap contract](shared-postgres-storage-contract.md).
Terraform creates only the initial RDS database; its binding outputs do not
create the other databases, users or grants. Use the tracked
[`rds-setup.sh`](../scripts/selfhost/rds-setup.sh) procedure with the approved,
digest-pinned Sessions Pipeline services image. Do not use the CNPG superuser
bootstrap as an RDS substitute.

Before Helm, export the non-secret Terraform outputs and the Secrets Manager
ARN from the reviewed environment, then run `pre`:

```sh
export AWS_REGION=<approved-region>
export RDS_HOST="$(terraform output -raw database_host)"
export RDS_ADMIN_SECRET_ARN="$(terraform output -raw database_admin_secret_arn)"
export SERVICES_IMAGE='<customer-registry>/sessions-pipeline@sha256:<approved-digest>'
export NAMESPACE="$(jq -r .namespace terraform/.runs/<account>/<region>/<environment>/verification.json)"  # not a guessed agent-relay
export KUBE_CONTEXT=<approved-kube-context>
export STATE_DIR=/approved/private/agent-relay-install
scripts/selfhost/rds-setup.sh pre
```

The standard environment creates `relaycontrol` as the initial RDS database,
so `pre` creates `hoopdb` itself. If a new environment instead chose literal
`hoopdb` as the provider-created initial database, the script first proves
that it has no `sessions` schema or HoopDb roles and then treats it as fresh.
An administrator-owned database with either kind of state is classified as an
existing legacy installation and is not converted.

The command creates the `rds-ca` ConfigMap its Jobs verify TLS with, and
mode-restricted Secret input files under `$STATE_DIR/secret-files`. Set
`global.rdsCa.bundle` to the RDS region (or `global`) in the private site
values: the chart then renders `rds-ca` from the AWS bundle it ships and pins
its SHA-256 in every Postgres client, so the RDS CA hashes in
`values-eks-rds-native.yaml` need no override. Delete the `rds-ca` that `pre`
created before the first Helm install (`kubectl -n "$NAMESPACE" delete
configmap rds-ca`; the install refuses an `rds-ca` it does not own and says
so). A later `pre` leaves the chart-managed `rds-ca` as it is. It prints neither database passwords nor
connection strings. Merge those files with the non-database secrets in the
private release packet and create the referenced Kubernetes Secrets; never put
their contents in values or the source checkout.

For each service, create the dedicated database, install its owner/runtime
identities and required extensions, then run its pinned migrations as the
owner. Use real runtime LOGINs over verified TLS to prove allowed operations,
denial of other service databases, and denial of DDL/owner access. Preserve an
existing installation's actual database names until a reviewed migration changes them.

History is a pipeline capability (read API, ingest edge and search indexer on
HoopDb); no profile uses a standalone History store. Keep an older
installation's History or Auth database until its reviewed cutover.
After the HoopDb migration Job succeeds, run `rds-setup.sh post` and restart the
read API, ingest edge, and search indexer. The post phase refuses to activate
those logins before migration evidence exists and verifies each login over TLS.

On a fresh install, `agent-relay-secrets` (`HOOPDB_MIGRATION_URL`) and
`search-indexer-owner` hold the plain `hoopdb_owner` URL, never the RDS master
URL. An existing administrator-owned install creates the RDS master URL only
in temporary `hoopdb-admin-jobs` while migration and bootstrap Jobs run.
Anyone who can read Secrets in the namespace, or start a pod there, can use
whichever database credential is present. EKS access entries with
`AmazonEKSClusterAdminPolicy`, `AmazonEKSAdminPolicy` or
`AmazonEKSEditPolicy` grant that. Keep them to the people who install and
upgrade, give everyone else `AmazonEKSViewPolicy` scoped to the namespace, and
follow [selfhost-secret-access.md](selfhost-secret-access.md) for the example
Role and RoleBinding and the commands that check who has access.

### Optional operator eraser role (2026.11.1 pull update)

The alpha.5 customer install predates operator hard-delete and needs no eraser login.
For a fresh installation on the later approved update, `pre` also creates the separate
`bulls96_session_erase_search` identity as `NOLOGIN NOINHERIT` and writes its
private input to
`$STATE_DIR/secret-files/session-erase-search-runtime/SESSION_ERASE_SEARCH_POSTGRES_URL`.
Optional-role provisioning reuses its password and does not disable an already
activated eraser login.
Neither this file nor the new role enables hard-delete or mounts credentials
into a workload. No chart version changes accompany this role support.

Provision the optional **Postgres search** eraser login only after both the
current HoopDb migrate Job and the search-indexer owner bootstrap complete.
With the approved pipeline runtime that accepts the RDS owner's admin-only
creator edge, use `PROVISION_ERASE_SEARCH_LOGIN=1` with the normal `post`
command. For an existing installation, use `refresh-admin` for the usual admin
credential refresh and this explicit `post` provisioning for the optional role;
do not repeat the full `pre` bootstrap after the core logins were activated.
The optional portion creates or reuses the new identity and private credential;
standard `post` behavior for core roles is unchanged. Default `post` needs no
optional credential or new role on an old installation.
It refuses missing search tables, missing forced tenant RLS, broad
content/write privileges, unsafe attributes, and borrowed memberships. The
RDS owner retains only its creator ADMIN edge (no INHERIT or SET on PG16+),
so later password rotation remains possible. The eraser itself belongs to no
other role. The adapter grants only schema USAGE, DELETE, key-column SELECT
and database CONNECT, with 5s statement, 2s lock and 10s idle-transaction limits.
It does not use the direct-superuser CNPG bootstrap on RDS.

Keep the default `PROVISION_ERASE_SEARCH_LOGIN=0` for old images and installs
without the Postgres search schema; normal `post` continues to activate the
existing read/ingest/indexer logins. OpenSearch deletion has a separate backend
credential contract; this optional Postgres credential does not authorize it.
Use the approved secret system to bind the dedicated input only in a separately
reviewed hard-delete rollout. Applying role/grant changes to a real database,
provisioning deletion credentials, deployments, and enabling erase flags still
require Khaliq's explicit approval. Keep this out of the alpha.5 install packet.

**Checkpoint:** all required migrations and runtime-role checks pass on managed
RDS. `application_sql_ready=false` or a pending generation means stop here.

## 4. Configure the application and install it

**Who:** platform and identity administrators.

Use the release packet's complete RDS values overlay. The historical
`values-eks.yaml` proof is not a substitute. Current umbrella names are
`relay-control` and `relay-webapp`; older installations must follow the
[naming upgrade guide](control-webapp-chart-rename.md).

1. Deliver credentials through the approved secret system. Values contain
   existing Secret references, never passwords, signing keys or bootstrap tokens.
2. Set `relay-control.bootstrap.orgName` and `relay-control.bootstrap.adminEmail`, the selected
   workspace, Relaycast internal-secret reference and app origin. Configure
   `relay-control.auth.oidc` with the IdP callback from the handoff. See the
   [Control chart](../charts/relay-control/README.md#sign-in-bootstrap-and-invites).
3. Configure the approved [Webapp profile](../charts/relay-webapp/README.md),
   all service origins, private DNS/TLS and permitted egress. Select the
   qualified [native ingest](self-hosted-native-ingest.md) and
   [session reader](self-hosted-session-read-api.md) profile from the packet.
   Do not enable a slot without its supported image, role and authentication contract.
   For the AWS RDS native profile, keep `READ_API_SESSION_QUERY=true` and verify
   a fresh database can list sessions and read events before accepting the
   services digest. Verify `GET /v1/coordination/overlaps` with an authorized
   workspace token too. A 501 from session list, 503 from events, or 404 from
   overlaps blocks release. The profile also writes the evaluation data from
   the first upload: `searchIndexer.outputFacts.enabled` stores each session's
   commit, branch and file facts, and `sessionReadApi.output.enabled` /
   `digest.enabled` serve them as `GET /v1/sessions/output` and
   `GET /v1/digest/daily`. The digest narrative model stays unset, so no
   session content leaves the cluster. These need migration `045040` in the
   services artifact and no extra database role.
4. For a core pilot, set `components.relayflows: false`; leave Relayfile and
   Chief uninstalled unless selected. Verify the matching server and UI
   capability behavior in the [controls checklist](enterprise-customer-controls.md).
5. Import the full pinned image inventory into customer ECR through the approved
   credential-helper/import procedure. Verify destination digests and use those
   references in the overlay. Include migration and supporting images. See the
   [image supply-chain guide](self-hosted-image-supply-chain.md).
6. Built-in relaygate, sessions-only (recommended once available): the
   history host goes through relaygate, the cast host stays on Relaycast
   ([relaygate](self-hosted-relaygate.md#built-in-sessions-only)). It needs
   agent-relay chart 0.7.77 or later **and a release whose signed image
   inventory pins relaygate**: the pull-based upgrader refuses a render with an
   image the release did not mirror, and no release pins relaygate yet. Until
   one does, install without it. When it is available, pass the chart's
   `values-eks-relaygate.yaml` before the customer values on every install and
   upgrade (`tar -xOzf "$CHART_PACKAGE" agent-relay/values-eks-relaygate.yaml`),
   set its REQUIRED values in the customer values (the relaygate image mirrored by
   its pinned digest, the history
   and dashboard hosts, `policy.controlPrincipals` (no `readerKinds` unless relay-control is 0.5.38 or later with `relay-control.services.sessionReadMintIncludeReaderKind: true`),
   `eksIngress.domain` or `hosts` and `certificateArn`), and render the ALB from
   the release (`eksIngress.enabled`, which the profile sets):
   `scripts/selfhost/eks-alb-ingress.sh` has no gate mode. Hand a
   script-applied Ingress of the same name to the release first (label
   `app.kubernetes.io/managed-by=Helm`, annotations `meta.helm.sh/release-name`
   and `meta.helm.sh/release-namespace`). The NetworkPolicy isolation needs the
   VPC CNI with network policy enforcement on.
7. Render and lint the selected chart with that overlay. Check every namespace,
   origin, Secret reference, image and network setting before installation.

Set `RELEASE`, `CHART_PACKAGE`, `KUBE_CONTEXT` and `INSTALL_PACK_DIR` from the
handoff. Prepare `/approved/private/release-images.values.yaml` from the
verified pack copy by replacing only its documented mirror-root placeholder.
`NAMESPACE`
must be the Terraform environment's `namespace` recorded in step 2; a different
namespace leaves every workload without its Pod Identity role.
`rds-setup.sh pre` writes the database's authoritative, non-secret layout to
`$STATE_DIR/hoopdb-layout-values.yaml`: `separate-database` for a fresh
dedicated owner and `master-owner` for an existing administrator-owned
database. The chart's `values-eks-rds-native.yaml` carries the fresh layout,
while the `eks` and compatibility `eks-native` profile files do not. Always
pass the generated overlay after the pack/site values as shown below so an
older pack or site-values copy cannot omit or reverse the database's layout.
Run `helm list --all` in that exact context/namespace. Only confirmed absence
permits this **first-install** command:

```sh
helm install "$RELEASE" "$CHART_PACKAGE" \
  --kube-context "$KUBE_CONTEXT" --namespace "$NAMESPACE" \
  --create-namespace \
  --values "$INSTALL_PACK_DIR/values.yaml" \
  --values "$INSTALL_PACK_DIR/overlay.yaml" \
  --values /approved/private/customer.values.yaml \
  --values "$STATE_DIR/hoopdb-layout-values.yaml" \
  --values /approved/private/release-images.values.yaml \
  --no-hooks --timeout 20m
```

Do not add `--wait` to this first command. The read API, ingest edge and search
indexer cannot become ready until their RDS logins are activated, while login
activation must wait for the HoopDb migration Job. Complete that barrier in
order:

```sh
MIGRATION_JOB="$(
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
KUBE_CONTEXT="$KUBE_CONTEXT" RELEASE="$RELEASE" MIGRATION_JOB="$MIGRATION_JOB" \
  scripts/selfhost/rds-setup.sh post
kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" rollout restart \
  deployment/$RELEASE-read-api deployment/$RELEASE-ingest-edge \
  deployment/$RELEASE-search-indexer
kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" rollout status deployment \
  --selector "app.kubernetes.io/instance=$RELEASE" --timeout=20m
```

The release's pull-based upgrader performs this same first-install sequence
from a verified, published release (see [Upgrades](#upgrades)): add
`--first-install` (and `--rds-setup` when `rds-setup.sh` bootstrapped the
databases) to the command shown there. It refuses `--first-install` when the
release already exists, and a plain upgrade when it does not. With
`--rds-setup` it runs `rds-setup.sh post` with the release's own mirrored
services and PostgreSQL client images, so export `AWS_REGION`, `RDS_HOST`,
`RDS_ADMIN_SECRET_ARN` and `STATE_DIR` as for `pre` first.

Inspect every Job before running `post`; a failed or missing current migration
blocks activation. Run the packet's ordered pre-install SQL/Jobs before the
Helm command where required.
If the migrate Job reports `"error_code":"rds_profile_unproven"`, inspect the
rendered `HOOPDB_RDS_LAYOUT`: a fresh `hoopdb_owner` database needs
`separate-database`, while an administrator-owned database needs the
`master-owner` overlay produced by `rds-setup.sh pre`. The refusal is
pre-migration; fix the values/profile pairing rather than changing role
attributes.
For an existing release, follow the [pre-upgrade gate](../scripts/selfhost/README.md#pre-upgrade-gate)
and use `helm upgrade` with its reviewed package and values. Do not add `--install`
to an upgrade, or `--atomic` to a database-changing installation. If the
upgrade rotates or creates RDS logins, use the same migrate-then-post ordering
rather than waiting on Deployments first.

**Search preflight.** With OpenSearch, `helm install` and every `helm upgrade`
that runs hooks (not `--no-hooks`, see below) first run `<release>-search-preflight-indexer` and `-reader` (sessions-pipeline
`searchPreflight`, on by default) as the indexer's and read API's own
ServiceAccounts, so a missing Pod Identity association, a security group that
drops 443, or an unmapped FGAC role stops the install with one line instead of
a search-indexer CrashLoopBackOff. Read the cause and fix with
`kubectl -n "$NAMESPACE" logs -l app.kubernetes.io/name=search-preflight --prefix --tail=-1`
(both workloads; selected by label because long release names are shortened)
(each line is `FAIL <workload> <check>: <cause> | fix: <fix>`: the exact
`aws eks create-pod-identity-association` command, the security group rule, or
the `relayhistory_indexer`/`relayhistory_reader` role and mapping to `PUT`),
fix it, and run the same Helm command again as `helm upgrade`: the failed
release is kept, and no uninstall is needed. A bare `site.opensearchUrl` host
is corrected to `https://<host>`. The index does not exist until the search
bootstrap Job has run, so a first install can only warn about `_mget`/`_bulk`
(`WARN indexer index`); `helm test "$RELEASE" -n "$NAMESPACE" --logs` (which
`configure-rds.sh` runs) repeats the checks against the created index. The
upgrader's `--first-install` uses `--no-hooks`, so nothing is checked before its
workloads start: run that `helm test` right after it. `configure-rds.sh` with
`POD_IDENTITY_ROLES` creates the named associations before Helm, also on a fresh
install, so the preflight finds them. Details: [sessions-pipeline README, Search preflight](../charts/sessions-pipeline/README.md#search-preflight-opensearch).

**Checkpoint:** required Jobs complete and workloads become ready. Inspect a
failed Job or missing image/profile instead of bypassing a verifier.

### Optional: enable the private telemetry collector

The neutral EKS profile keeps application analytics off. To opt in, first
select the release packet's approved collector and TLS-proxy digests and create
the retained `ReadWriteOncePod` collector storage. Through the approved secret
system, create a producer Secret containing `producers.json` plus a dedicated
random Relaycast token, and a separate `kubernetes.io/tls` Secret whose
certificate covers the collector Service DNS name. Put only the issuing CA in
a ConfigMap; never put a token or private key in values.

Enable `components.telemetryCollector` and configure its images,
`producersSecret`, `tlsSecret`, and storage as described in the
[collector chart](../charts/telemetry-collector/README.md). Then add the
matching Relaycast binding to the private values overlay:

```yaml
relaycast:
  analytics:
    enabled: true
    collectorUrl: https://telemetry-collector.<namespace>.svc.cluster.local:8443/v1/events
    deploymentId: <stable-opaque-installation-id>
    existingSecret: <relaycast-producer-token-secret>
    tokenKey: token
    caConfigMap: <collector-issuing-ca-configmap>
    caKey: ca.crt
```

Render before applying; the chart refuses an unqualified Relaycast image,
shared credentials, plaintext endpoints, or incomplete TLS inputs. Verify a
real `dm.sent` event reaches the retained collector file before accepting this
optional capability. The Dashboard Usage page reads Control/PostgreSQL and
does not depend on this collector, so leaving analytics disabled does not block
the core installation.

### Agent launch over MCP (optional, `launch`)

The customer EKS profile selects `launch` together with `usage`. This requires
relay-control image 0.5.14 or later and relay-control chart 0.4.10 or later.
Migration `0041_relay_spawns` runs automatically and only adds a table. Remove
`launch` from `selectedFeatures` to disable the tools without changing Usage or
any other service.

Each machine that should accept launches must run Agent Relay Desktop signed
in to this installation. Desktop enrolls the machine as a Relaycast node and
claims it for the signed-in person. Owners and admins then receive these MCP
tools:

- `list_relay_spawn_targets`: list eligible machines, best first, with each
  target's allowed decision and reason.
- `spawn_relay_agent`: start an advertised harness such as Codex or Claude on
  one named machine.
- `get_relay_spawn_status`: poll the launch through `ready` and obtain the
  agent's address.
- `release_relay_agent`: stop that exact launched agent.

`describe_capabilities` reports `can_launch: true`. Members, OAuth MCP
connectors, workspace API tokens and service tokens cannot use the launch
tools. Targets are limited to machines enrolled in this installation and the
caller's workspace. The caller's own claimed machine is allowed; a teammate's
machine is allowed only after they enable **Allow teammates to spawn here** in
Desktop. Unclaimed machines and machines from another workspace or install
are never eligible. Nothing is provisioned, queued or rerouted.

Control records each launch in `relay_spawns` before sending it and retains the
record after release. The launch belongs to the initiating MCP session, and
repeating the same `idempotency_key` cannot launch twice. At install time,
exercise list, spawn, idempotent replay, Ready status, release and roster
removal against an enrolled owner/admin Desktop. If that lifecycle regresses,
remove only `launch`. See relay-control `docs/agent-launch.md` for the complete
contract.

### Optional: customer logo on the sign-in page

The charts host the customer's logo on the dashboard origin; no separate web
server, ConfigMap-backed nginx or extra ingress route is needed (`/` already
reaches the dashboard). Set it once on the umbrella:

```yaml
global:
  branding:
    logo:
      # Either paste an SVG (at most 256 KiB, no script; served as logo.svg) ...
      svg: |
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 32">...</svg>
      # ... or reference a ConfigMap the operator creates in $NAMESPACE first
      # (PNG only; key = served file name):
      #   kubectl -n "$NAMESPACE" create configmap relay-brand --from-file=logo.png
      # existingConfigMap: relay-brand
      # key: logo.png
relay-control:
  login:
    orgName: ""   # optional; empty shows relay-control.bootstrap.orgName
relay-webapp:
  customerProfile:
    logo: /brand/logo.svg   # optional: also use it as the dashboard's mark
                            # (/brand/<key>, e.g. /brand/logo.png, for a ConfigMap)
```

relay-webapp serves the file at `<dashboard origin>/brand/<file>`, and
relay-control sets `SELFHOST_LOGIN_LOGO_URL` to that https URL (from
`relay-control.dashboardUrl`, or `https://<global.singleHost.host>`). To use a
logo hosted elsewhere instead, set `relay-control.login.logoUrl` to its https
URL. Control publishes the organization name only while a logo is set, so
`login-config` returns `org_name: null` without one even when
`bootstrap.orgName` is set. Do not also set `SELFHOST_LOGIN_LOGO_URL` in
`relay-control.extraEnv`; the chart refuses the duplicate. Needs a
relay-control image with the co-branded sign-in page (relaycontrol `7b57625`
or later). Dashboard images from relay-webapp #132 or later add a
script-free CSP and a 404 for missing files under `/brand/`; older images
still serve the file (with `nosniff`).

Check it after install (step 7):

```sh
# Use /brand/<key> (e.g. logo.png) for an existingConfigMap logo.
curl -sSI "https://$APP_HOST/brand/logo.svg" | grep -Ei '^(HTTP|content-type)'
curl -sS "https://$APP_HOST/cloud/api/v1/auth/login-config" | jq '{logo_url, org_name}'
```

### Upgrades

Use the release's pull-based upgrader instead of assembling a chart or image
set by hand. It is plan-only unless `--apply` is present. The plan downloads
`release-manifest.json`, `release-images.values.yaml`, and `SHA256SUMS` from
the requested GitHub release, verifies their checksums and GitHub build
attestations (bound to the `release-agent-relay.yml` workflow in
`AgentWorkforce/infra`, the release tag, and a GitHub-hosted runner), checks
the packaged chart, mirrors the manifest's exact image digests, and prints the
image change and every rendered resource that differs from the deployed
release. The manifest labels the image overlay for EKS, and the upgrader
refuses to apply an overlay for a different profile. This preserves the
approved collector-capable EKS Relaycast pin instead of substituting the GCP
Postgres Relaycast image.

```sh
scripts/selfhost/agent-relay-upgrade.sh \
  --version "$AGENT_RELAY_VERSION" \
  --registry "$ECR_REGISTRY" \
  --profile "$AGENT_RELAY_PROFILE" \
  --values /approved/private/customer.values.yaml \
  --context "$KUBE_CONTEXT" \
  --namespace "$NAMESPACE" \
  --release "$RELEASE"
```

Set `AGENT_RELAY_PROFILE` to the profile already used by the installation:
`eks` for `values-eks.yaml`, `eks-native` when the installation also names
`values-eks-native.yaml` (now an empty compatibility overlay), or `eks-rds-native` for `values-eks.yaml` +
`values-eks-rds-native.yaml`. The upgrader refuses to switch profiles
implicitly, and refuses `eks-rds-native` for a release whose chart does not
ship `values-eks-rds-native.yaml` (2026.11.0 does not).

If `rds-setup.sh` bootstrapped the databases, add `--rds-setup` (implied by
`eks-rds-native`) and export `AWS_REGION`, `RDS_HOST`, `RDS_ADMIN_SECRET_ARN`
and `STATE_DIR` as for `pre`. Fresh PostgreSQL 16+ installs store the dedicated
`hoopdb_owner` URL in the two long-lived keys; no administrator URL enters the
cluster. An existing administrator-owned install is detected and left in its
legacy role graph. Immediately before its upgrade the upgrader creates
`hoopdb-admin-jobs` and points only migrate/bootstrap Jobs at it. After Helm,
all Jobs and all Deployments succeed, it removes the old administrator-derived
keys from the long-lived Secrets and deletes the temporary Secret. If that
Secret cannot be created, the upgrade stops before Helm changes anything.
Ownership transfer for existing installs is a follow-up under #480. When values
select `databaseMode: rds` without `--rds-setup`, the plan prints a note rather
than guessing.

For a new installation, add `--first-install`; see step 4.

Review that plan and its exact release identifiers. The plan ends with
`plan: changes=true` or `plan: changes=false`. After approval, repeat the
same command with `--apply --db-instance "$RDS_INSTANCE_ID"`. Apply takes and
waits for an RDS snapshot before Helm, passes the verified release image
overlay last, waits for migrations and rollouts, and stops with the prior Helm
revision and snapshot ID if a step fails. AWS, Kubernetes, and GitHub
credentials come only from the administrator's normal environment or stdin;
never add credentials to command arguments or values files.

The EKS customer profile is the reader-first phase of the ruleset-10 scrubber
rollout. On an existing installation, complete that upgrade and verify every
Sessions Deployment is Ready and every current Sessions Job completed with
`READER_MAX_RULESET=10` before a separate Helm revision adds
`charts/agent-relay/values-scrub-wasm-bindgen.yaml`. The second revision
selects and requires `wasm-bindgen` on every workload using the Services image.
Do not combine the phases on a populated database. A fresh customer installation
with an empty Sessions database may include the cutover overlay in its initial
install because every reader starts at ceiling 10 before any data is written.
On rollback, retain the ceiling at 10 while ruleset-10 objects exist.

## 5. Verify ingress, TLS and services

**Who:** platform administrator, with a pilot laptop on the customer network.

Use the exact health URLs for the selected images, not a guessed common path:

```sh
scripts/selfhost/verify-agent-relay.sh \
  --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" --release "$RELEASE" \
  --health-url "$APP_HEALTH_URL" --health-url "$API_HEALTH_URL" \
  --health-url "$CAST_HEALTH_URL" --health-url "$HISTORY_HEALTH_URL"
```

For TLS terminated at the load balancer with no Ingress `spec.tls`, also repeat
`--external-tls-host <hostname>` for each selected ingress host. The verifier
checks the real certificate chain, hostname and expiry. Do not disable TLS
verification or count a SPA HTML fallback as an API health response.

**Checkpoint:** the script passes and a pilot laptop resolves and reaches all
client-facing origins through VPN/ZTNA, including selected upload endpoints.

## 6. Provision and promote the private Desktop feed

**Who:** platform administrator and Desktop release owner, from a macOS admin
runner after Relay Control is healthy.

Relay Control must start with the private feed enabled before this step:

- `SELFHOST_DESKTOP_FEED_SIGNER=awskms` and
  `SELFHOST_DESKTOP_FEED_STORAGE=s3`;
- `SELFHOST_DESKTOP_FEED_KMS_KEY_ALIASES` maps the exact profile ID from the
  private handoff to its AWS KMS alias. The referenced key must use key spec
  `ECC_NIST_EDWARDS25519` and key usage `SIGN_VERIFY`;
- the Control workload role can call `kms:Sign` and `kms:GetPublicKey` on that
  key and can put, get and delete feed objects in the approved S3 prefix; and
- `SELFHOST_DESKTOP_FEED_S3_BUCKET`, `SELFHOST_DESKTOP_FEED_S3_REGION` and
  `SELFHOST_DESKTOP_FEED_S3_PREFIX` match the reviewed application overlay.
  Keep the bucket private.

The AWS environment can create the key, alias, private bucket and Control role:
set `desktop_feed` in its inputs (see
[Private Desktop feed](../terraform/examples/aws-environments/README.md#private-desktop-feed-optional))
and merge the `desktop_feed.extra_env` output (a `[{name, value}]` list) into
`relay-control.extraEnv` in the private values overlay.
Confirm first that the selected Control image reads EKS Pod Identity
credentials ([module note](../terraform/modules/aws/desktop-feed/README.md)).

Confirm the Control migration Job completed before continuing. The admin
runner needs `bash`, `curl`, `jq`, an authenticated GitHub CLI with permission
to manage the Desktop repository's environment secrets and dispatch its
workflows, and `hdiutil` to inspect the macOS candidate. Inject
`RELAY_ADMIN_TOKEN` from the approved secret system as an environment variable;
never put it in an argument, command transcript or handoff. It must be a Control
bootstrap token or an organization owner/admin bearer for the selected site.

Set every non-secret input from the current private handoff. In particular,
`DESKTOP_CANDIDATE_RUN` and `DESKTOP_VERSION` must name the qualified Desktop
candidate recorded in that handoff. Candidate identifiers from an older packet
are superseded; never carry them forward or substitute an unreviewed run.

```bash
export DESKTOP_REPO="AgentWorkforce/relay-app"
export DESKTOP_SITE_URL="https://api.<customer-domain>"
export DESKTOP_ORG_ID="<organization-id>"
export DESKTOP_PROFILE_ID="<profile-id>"
export DESKTOP_WORKSPACE_ID="<workspace-id>"
export DESKTOP_ASSET_PREFIX="<approved-asset-prefix>"
export DESKTOP_CANDIDATE_RUN="<approved-candidate-run-id>"
export DESKTOP_VERSION="<approved-desktop-version>"
export DESKTOP_ENVIRONMENT="desktop-${DESKTOP_PROFILE_ID}"
: "${RELAY_ADMIN_TOKEN:?inject RELAY_ADMIN_TOKEN from the approved secret system}"
gh auth status -h github.com
```

Run the provisioner without `--apply` first. This plan reads the existing
profile and downloads the candidate for its embedded-key check, but does not
register or bind a profile, mint a token, change a GitHub secret or dispatch a
workflow.

```bash
scripts/selfhost/desktop-feed-provision.sh \
  --site "$DESKTOP_SITE_URL" \
  --org "$DESKTOP_ORG_ID" \
  --profile "$DESKTOP_PROFILE_ID" \
  --workspace "$DESKTOP_WORKSPACE_ID" \
  --asset-prefix "$DESKTOP_ASSET_PREFIX" \
  --candidate-run "$DESKTOP_CANDIDATE_RUN" \
  --version "$DESKTOP_VERSION"
```

Require the plan to identify the intended site, profile and
`desktop-<profile>` GitHub environment. For an existing profile it must report
that `$DESKTOP_CANDIDATE_RUN` embeds the site's public feed key. A first-time
plan cannot perform that key check because the profile and KMS public key do
not exist in Control yet; it reports `would register profile` instead.

After explicit approval of these exact inputs and the external mutations, run
the same command once with `--apply`:

```bash
scripts/selfhost/desktop-feed-provision.sh \
  --site "$DESKTOP_SITE_URL" \
  --org "$DESKTOP_ORG_ID" \
  --profile "$DESKTOP_PROFILE_ID" \
  --workspace "$DESKTOP_WORKSPACE_ID" \
  --asset-prefix "$DESKTOP_ASSET_PREFIX" \
  --candidate-run "$DESKTOP_CANDIDATE_RUN" \
  --version "$DESKTOP_VERSION" \
  --apply
```

The apply registers or reuses the profile, binds the workspace, sets the
public key in `DESKTOP_FEED_PUBLIC_KEY`, mints the publisher token directly
into `DESKTOP_FEED_PUBLISHER_TOKEN` in `$DESKTOP_ENVIRONMENT`, and dispatches
`desktop-promote.yml` only after the candidate's embedded key matches. The
publisher token is never printed or written to disk.

This operation is not transactional. A missing or mismatched candidate key
fails apply before workspace binding, GitHub secret updates, token minting or
Promote, although a newly registered profile can remain. A later failure can
leave earlier completed mutations in place. Do not retry blindly: the profile
retains at most two active tokens and a third mint revokes the oldest. Inspect
the recorded state and reconcile a failed step before another apply.

Verify secret names without reading their values, then require the dispatched
Promote run and the profile feed acceptance to pass:

```bash
gh secret list -R "$DESKTOP_REPO" --env "$DESKTOP_ENVIRONMENT"
gh run list -R "$DESKTOP_REPO" --workflow desktop-promote.yml --limit 5
```

**Checkpoint:** the intended workspace is bound, the GitHub environment lists
both feed secret names, the Promote run for `$DESKTOP_CANDIDATE_RUN` and
`$DESKTOP_VERSION` succeeds, and a bound Desktop accepts the signed profile
feed. A dispatch alone is not publication or client-acceptance proof.

## 7. Onboard the first owner and pilot users

**Who:** the configured customer owner, then each invited user.

1. Open the approved app's `/login` page and sign in through customer SSO.
   If the customer logo was configured
   ([sign-in logo](#optional-customer-logo-on-the-sign-in-page)), confirm it
   and the organization name appear beside the Agent Relay lockup.
   Confirm the organization/workspace, then invite pilot users in Members.
   Verify an uninvited account is refused.
   Microsoft Entra issuers that omit `email_verified` need the narrowly scoped
   `SELFHOST_OIDC_TRUST_MISSING_EMAIL_VERIFIED_ISSUER` setting for that exact
   issuer in `relay-control.extraEnv`; never use it as a generic trust bypass.
   Until the release packet records a successful real-IdP SSO acceptance run,
   use the qualified password/email-link flow for day-one onboarding.
2. Without SSO or SMTP, use the one-time **setup key** for the first owner
   (needs `relay-control.auth.password.enabled: true`,
   `relay-control.secretKeys.setupKey: selfhost-setup-key` and a relay-control
   image from source `bd1c9a03` or later; see the
   [relay-control chart](../charts/relay-control/README.md#first-admin-without-smtp-or-sso-the-setup-key)).
   Before the Helm install, the authorized Kubernetes operator generates it
   into the existing Secret (`openssl rand -hex 32` as key
   `selfhost-setup-key`). After install, the operator reads it back once and
   passes it to the configured owner out of band:

   ```sh
   kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" get secret "$CONTROL_SECRET" \
     -o jsonpath='{.data.selfhost-setup-key}' | base64 -d
   ```

   The owner opens `/login`, chooses **First-time setup: enter setup key**,
   sets a password and is signed in; the key is then spent. It expires 24
   hours after Control first records it. If it is lost or expired, the
   operator mints a fresh one with the bootstrap bearer
   (`POST /api/v1/installation/setup-key`, returned once). The owner then
   gives pilot users temporary passwords from Members, which also work
   without SMTP. `relay-control.auth.trustedProxies` must equal the number of
   proxies in front of Control (`1` for the single ALB/ingress, with direct
   pod and Service access restricted).
3. If no sign-in method is configured at all, have the identity administrator
   finish OIDC/SMTP or the setup key above. For first-owner recovery, the
   customer's authorized Kubernetes operator uses the
   [device approval runbook](operator-device-login.md).
   The bootstrap bearer stays inside Control; employees do not send it,
   the setup key or their approval codes to our engineers.
4. Open the release packet's customer download page (the intended route is
   `/downloads`). Install the signed package for the selected OS/CPU. A missing
   or wrong-profile package blocks onboarding; do not substitute a hosted build.
5. Open Desktop and sign in to the customer site. Compare the computer,
   workspace and code in the normal signed-in browser, approve only that
   request, and verify Desktop connects to the same customer workspace.
6. Confirm the effective administrator capture policy and pre-upload scrubber.
   Browser sign-in alone does not prove Desktop is connected. A server-side
   scrub result also does not prove client-side pre-upload scrubbing; verify the
   selected Desktop build carries the release-qualified R9 scrubber first.

**Checkpoint:** a real pilot user can complete SSO, install the correct Desktop
profile and approve their own device without Kubernetes or bootstrap access.

## 8. Prove the workflow and hand it over

**Who:** pilot user, customer administrator and release owner.

- Capture a short real agent session with a harmless unique marker and the
  release's synthetic secret-test value. Verify removal **before upload**,
  then find the same session in app list, transcript and search.
- Once that workspace has its first sessions, run the output facts bootstrap
  Job: set `sessions-pipeline.searchIndexer.outputFacts.bootstrap.enabled: true`
  with a new `runId` in the release overlay and apply it through the reviewed
  upgrade procedure ([when and how](../charts/sessions-pipeline/README.md#output-facts-output-and-the-daily-digest)).
  It writes the workspace's coverage watermark; until then Output and the
  digest answer 501 `*_backfill_incomplete` even though facts are being
  written. Verify both routes return 200 with an authorized workspace token,
  and rerun the Job with a new `runId` for each later workspace.
- After first sign-in, copy the real workspace ID into the umbrella release
  overlay's `sessions-pipeline.worker.nativeBrief.workspaceIds`, apply that
  corrected overlay through the reviewed upgrade procedure, and only then
  enable descriptions. This is an explicit bounded list; never use `"*"`, and
  add later workspaces deliberately.
- Retry the supported delivery once and verify one logical result. Restart the
  relevant workloads and confirm durable readback and PostgreSQL messaging.
- Use a second workspace/user to verify cross-tenant denial. Check that each
  runtime role is denied other service databases and privileged operations.
- Change capture policy as an authorized admin and verify client enforcement.
  A normal member must be refused. Delete the test session through the
  authorized operator flow and verify read denial, cleanup and no resurrection.
- Verify disabled Flows/Chief navigation, direct routes and background work;
  check that telemetry goes only to the approved customer collector.
- Validate agreed usage/cost views against known reported activity. Complete
  the [backup and isolated restore drill](selfhost-backup-restore.md), then the
  approved upgrade check and a second Terraform plan with no unexpected drift.

Give the customer the app/download URLs, two named administrators, pinned
release identifiers, policy/add-on selection, recovery procedure, test results
and support contact. List remaining failures with owners. Call the installation
complete only when this exact release passes the agreed workflow.
