# Recipe: Agent Relay on an existing EKS cluster with RDS, OpenSearch and Okta

## Upgrade path: one file, one command

`update.sh` is self-contained: it can be sent on its own. Put it in the folder
that holds your filled-in `env.sh` (your old kit is fine) and run:

```sh
cd ~/ar-kit                       # the folder with your env.sh
RDS_ADMIN_SECRET_ARN=<arn> bash update.sh 2026.12.6 --dry-run    # what it would do; changes nothing
RDS_ADMIN_SECRET_ARN=<arn> bash update.sh 2026.12.6
```

It downloads the scripts it runs (`lib.sh`, `02`, `03`, `07`, `08`, `09`)
from this repository at one pinned commit into a private temp folder, checks
each against the SHA-256 written in `update.sh`, and runs nothing if any
differs. Then, in order, each step skipped when the cluster already shows it
done: preflight (tools, AWS identity, kube context, `env.sh`), the RDS snapshot
(asks for its identifier, or `--snapshot` takes it), `09-upgrade.sh 2026.12.6
--enforce-capture-policy`, the session eraser's IAM role, `02-opensearch-roles.sh`
for it, the legacy-worker check, `08-session-erase.sh --check` and each stage
(`fence`, `bytes`, `api`, one per run), and `07-verify.sh`. It stops with exit 3
when a person must act (it says what, and the exact rerun), exit 1 on a
failure, and exit 4 when it finished but workloads were kept on older images
(`UPDATE_ALLOW_STALE_PINS=yes`, below). After a pause or a failure, fix what it
said and rerun the same command: it resumes (`--from <step>` to start later).
Exit 4 is a finished run, and rerunning it unchanged gives exit 4 again: use the
`NEXT:` command it prints (see Image checks). `bash update.sh --help` lists every option.

- **Dated copies.** An install is sent `update-MM-DD-YY.sh`, a byte-identical
  copy of `update.sh` named from its `UPDATE_SCRIPT_DATE`
  (`scripts/package-customer-handoff.sh build` writes it next to the
  archives; a `--mode preview` build names it `update-MM-DD-YY-DEVELOPMENT-PREVIEW.sh`,
  like its archives). It prints its name, date and recipe kit commit when it starts;
  `bash update-MM-DD-YY.sh --version` prints just that. Change
  `UPDATE_SCRIPT_DATE` whenever the script or its `KIT_COMMIT` changes for a
  new handoff.
- **Image checks.** Before 09 it compares the image pins in `VALUES` with the
  target's `release-manifest.json`: a pin on an older digest (typically a
  registry mirror, which 03's release-pin rewrite does not touch) stops the
  update until the new digest is mirrored and set. `--fix-pins` sets them for
  you: it copies `VALUES` into the update's state folder, then replaces exactly
  the stale digests with the release's on the same lines (the repository and
  any trailing comment are kept; for a mirror it warns that the mirror must hold
  the new digest first), and carries on; with `--dry-run` it prints each change.
  One exception: an image the release ships with more than one digest is left
  for you to set, and the update stops on it as before. If `09` then does not
  finish (declined, refused or failed) and Helm has no new revision, `VALUES` is
  put back as it was; if Helm did apply a new revision, `VALUES` keeps the new
  digests and the copy is named for a deliberate rollback. Postgres images,
  comments and the fence qualification list
  (`global.operatorSessionErase.fenceCapableWorkerDigests`) are never compared
  or changed. `UPDATE_ALLOW_STALE_PINS=yes` keeps the old pins on
  purpose, but those workloads then lack the release's features: a `RESULT: PASS`
  that `09` prints covers the chart and `07` only (update.sh says so after it),
  verify lists them as KEPT (never "pods on the release's digests"), and the run
  ends `RESULT: NOT A PASS: KEPT OLD IMAGES` with exit 4 and the command that
  moves them. After `07-verify.sh` passes, every running pod of the release that
  runs a release image must run the release's digest (the pod spec's pin or the
  runtime image ID; init containers included), or verify fails. The one
  exception is a pod on a digest that `UPDATE_ALLOW_STALE_PINS=yes` keeps: it is
  not a verify failure, it is the exit 4 above.
- **Re-apply.** The upgrade step is skipped when Helm runs the target chart
  *and* the image check finds no Deployment or StatefulSet of the release on an
  image older than the target's. If the workloads run older images because
  `VALUES` pinned them, and those pins have since been corrected (by hand or with
  `--fix-pins`), it reruns `09` at the same release, which reruns `03` (a
  repair). While `UPDATE_ALLOW_STALE_PINS=yes` keeps them it stays skipped and
  says so loudly. If the image check can't run (the release manifest or the
  workload list is unreadable), it warns once and skips the upgrade on the chart
  alone; verify still compares the running pods with the release's digests.

- **Eraser role.** By default it prints the three policies
  (`08 --print-iam-policy`; also written to `eraser-iam-policy.json`) for the
  AWS admin and pauses; rerun with `ERASER_ROLE_ARN=<arn>`. An operator with
  IAM rights can add `--create-eraser-role` (role name `ERASER_ROLE_NAME`,
  default `agent-relay-eraser-<install hash>`, in the signed-in account, tagged
  `agent-relay-install`; it refuses a role another install owns): it creates or updates exactly that
  role, its trust and permission policies, and the `sts:AssumeRole` statement
  on the ingest role, and says what it changed. The eraser is never the ingest
  writer's role. Already mapped in OpenSearch some other way? Set
  `ERASE_OPENSEARCH_ROLE_MAPPED=yes` and `02` is skipped.
- **Confirmations without a terminal.** A snapshot this login can't match to
  the database needs `RDS_SNAPSHOT_CONFIRMED=<id>`; a `09` CHECK result needs
  `UPDATE_ACCEPT_CHECK=yes` (after reading `03`'s table). With a terminal it asks.
- **Legacy workers.** The fence refuses while `hoopdb-indexer`, `referee` and
  `bob-costas` run (they do by default). Scaling them to zero stops those
  workers. The native consumer takes over `hoopdb-indexer`'s session index, so
  new sessions still list, but nothing replaces `bob-costas` (summaries) or
  `referee` (status): new sessions get no summary and no status. Agree it with
  the install owner and Agent Relay support, then add
  `--stop-legacy-workers` (it sets their `replicas: 0` in `VALUES` and runs `03`).
- **Still manual** (the summary lists them): an organization owner opens the
  Policies page, chooses **Automatically upload new sessions** and saves it;
  everyone reinstalls the desktop app from the release's customer-profile build.

To refresh the whole kit folder as well (keeps `env.sh`, `VALUES`, `STATE_DIR`
and `evidence/`, backs the old kit up to `kit-backups/`), from the old kit:

```sh
R=agent-relay-2026.12.9   # the release tag that ships refresh-kit.sh (its release notes name it); main only for testing
curl -fsSLo refresh-kit.sh "https://raw.githubusercontent.com/AgentWorkforce/infra/$R/scripts/selfhost/recipes/eks-rds-okta/refresh-kit.sh" && bash refresh-kit.sh --ref "$R"
```

It resolves the ref to one commit and checks every file against that commit's
git tree (GitHub API) before changing anything; `--sha256 <kit digest>` also
pins the exact files.

Install, or repair in place, Agent Relay release **2026.11.24** (chart 0.7.91)
on an EKS cluster you already run, with:

- RDS PostgreSQL 16 or later, using a dedicated owner and runtime login per
  service (this recipe creates them, as the RDS master user)
- Amazon OpenSearch, with or without fine-grained access control (FGAC)
- EKS Pod Identity
- an internal or internet-facing ALB with an ACM certificate
- Okta (OIDC) sign-in

The numbered scripts wrap the release's own `configure-rds.sh`,
`eks-alb-ingress.sh` and `diagnose-install.py`. They are fetched from the
`agent-relay-2026.11.24` tag on first use and checksum-verified against
`vendor/SHA256SUMS` before anything runs, so the recipe runs the same files
whatever branch you have checked out. Every script writes what it saw to
`evidence/` with credentials redacted on a best-effort basis (`redact.py`);
treat `evidence/` as confidential (it holds hostnames).

## Upgrading an existing install

Take a manual RDS snapshot first (database migrations are forward-only), then:

```sh
RDS_ADMIN_SECRET_ARN=<arn> bash 09-upgrade.sh 2026.12.5
# also refuse uploads that break the organization's capture policy:
RDS_ADMIN_SECRET_ARN=<arn> bash 09-upgrade.sh 2026.12.5 --enforce-capture-policy
```

`09-upgrade.sh` refuses a version that is not a published release (its
`release-manifest.json` and its chart in the OCI registry) and any downgrade,
and renders the new chart with `VALUES` before anything changes. Before it
asks anything, it runs two more checks:

- **OpenSearch roles.** When fine-grained access control is on (or its state
  can't be read), 09 runs `02-opensearch-roles.sh --check`. A role missing a
  permission stops 09 here instead of failing inside Helm. Fix it by running
  `02-opensearch-roles.sh` with the OpenSearch admin, then rerun 09. If the
  admin manages the roles and has checked them, set
  `UPGRADE_SKIP_ROLES_CHECK=yes`. With `OS_AUTH=basic`, the check asks for the
  OpenSearch admin password before 09's own questions, and `UPGRADE_CONFIRM=yes`
  does not answer it: a non-interactive run also sets `OS_ADMIN_PASSWORD_CMD`.
  With `UPGRADE_REPAIR_ROLES=yes` (`update.sh` sets it), a role or mapping that
  is only *missing* something does not stop 09: after both questions, and
  before anything else changes, 09 runs `02-opensearch-roles.sh --no-eraser`,
  which adds the missing permissions and mappings and keeps every other grant.
  02 refuses (and 09 stops) on a role with a document or field filter on
  `relayhistory-*`, a reserved role, or a role it could not read; a check that
  could not sign in is never treated as drift.
- **relaygate hosted rule.** relay-control 0.5.36+ enrols hosted MCP clients
  (ChatGPT, Grok Bot, Muse, Cursor cloud, plain MCP) at relaygate as kind
  `hosted`, and relaygate refuses them unless a `controlPrincipals` rule's
  `kinds` include `hosted`. 09 refuses a relaygate policy without one; the rule
  to add is in [Hosted MCP participants](../../../../docs/self-hosted-relaygate.md#hosted-mcp-participants).
  If you allow no hosted clients, set `UPGRADE_NO_HOSTED_RULE=yes`: the upgrade
  proceeds and hosted clients are refused. When relaygate runs but its policy
  is not in the render (pulled from Control or an existing ConfigMap), 09 can't
  read it and refuses until you check it yourself and set
  `UPGRADE_HOSTED_RULE_CHECKED=yes`.

It then shows the Helm revision, chart and image digests before and after, and
asks you to confirm (`UPGRADE_CONFIRM=yes` for a non-interactive run). It
records the revision, digests and copies of `env.sh` and `VALUES` under
`$STATE_DIR/upgrades/`, writes `RELEASE_VERSION` and `CHART_VERSION` into
`env.sh` (so every later `03`, `06`, `07` and `08` run stays on the new
release), runs `03-install.sh` and `07-verify.sh` (`--no-edge` passes
through), and ends with `RESULT: PASS`, `CHECK` (chart deployed and 07 green,
but 03 exited non-zero: read its table) or `FAIL`. It prints the exact
`helm rollback` command to the recorded revision, except in one case: when
the new revision failed in a pre-upgrade hook and no earlier failed attempt
sits between it and the deployed revision, Helm applied nothing, so 09 says
not to roll back. Fix what the hook reported and rerun 09, or give up on the
target by restoring the `env.sh` and `VALUES` copies it names (a rollback there
only stops on "cannot patch immutable completed Job
...-relay-control-migrate-<hash>"). After a rollback, the older release runs on
a schema the new one may have migrated (migrations are forward-only); if it
fails, restore the RDS snapshot you took before the run.
Deleting that completed Job is the printed last resort for a rollback that
stops on it: Helm then recreates the old revision's Job, which runs the older
migrator against the newer schema. If 03 stops before Helm
changes anything (Helm history still shows the same latest revision),
`env.sh` and `VALUES` are put back; if Helm history can't be read after 03,
09 leaves them as written and prints the `cp` commands to restore them.

`--enforce-capture-policy` (or `--capture-policy report`, which only logs
violations; the docs suggest it first) adds
`sessions-pipeline.ingestEdge.capturePolicyUploads` and
`relay-control.capturePolicyUploads` to `VALUES` and checks both render
(chart 0.7.115 / release 2026.12.5 or later, ingest edge on). An organization
owner must then choose **only new sessions** on the Policies page and **save**
it: until then the "session predates the policy" check has no start time. See
[Enforcing the capture policy on uploads](../../../../docs/self-hosted-eks.md#enforcing-the-capture-policy-on-uploads).

## Check Pod Identity first (read-only, AWS CLI only)

Before install day, the AWS admin can run this without the rest of the recipe:

```sh
bash pod-identity-check.sh <eks-cluster-name> [region] [namespace] [release]
```

It shows whether the Pod Identity agent is available and, for each of the four
ServiceAccounts that need AWS access (`<release>-worker`,
`<release>-session-ingest-api`, `<release>-search-indexer`,
`<release>-session-read`), the IAM role linked to it or MISSING, with the
command to create each missing link. Exit 0 = all linked, 1 = something
missing, 2 = could not list associations. It does not check the roles' S3 and
OpenSearch permissions; `03-install.sh` proves those from inside the cluster.

## Check the sessions bucket first (read-only)

Operator session erase needs the sessions (Locker) bucket to have versioning
**Enabled**, MFA delete off, no lifecycle rule in force that expires objects,
noncurrent versions or delete markers under the session key root
(`sessions-pipeline.ingestEdge.keyRoot`, chart default `96bulls`) and, with the
fence-aware workers, default encryption none or SSE-S3 (not `aws:kms`). Set
these before the upgrade, not during it. For a bucket you created yourself,
the AWS admin runs:

```sh
aws s3api put-bucket-versioning --bucket <bucket> --versioning-configuration Status=Enabled
```

`08-session-erase.sh` checks only part of this: versioning at `--stage bytes`
(and at `--stage fence` with the fence-aware workers), lifecycle rules and
encryption only with the fence-aware workers, and never MFA delete.
`bash 01-preflight.sh` checks all four (and, on an SSE-S3 bucket, the
`DenySSEKMSWrites`/`DenySSECWrites` bucket-policy statements via
`get-bucket-policy`), read-only (`s3api get-bucket-versioning`,
`get-bucket-encryption`, `get-bucket-lifecycle-configuration`). It takes the
bucket and key root from the same files the install passes to Helm
(`HELM_EXTRA_VALUES`, then `VALUES`, then the HoopDb layout overlay
`$STATE_DIR/hoopdb-layout-values.yaml` when there is one), else from the
deployed release, and says which. It never guesses a key root: one it can't tell is reported, and
lifecycle rules are then checked over the whole bucket. Each setting that is
off is a WARN with the fix and what `08` does about it; a WARN does not fail the
preflight. A bucket from the Terraform examples is SSE-KMS unless
`sessions_bucket_encryption = "AES256"` (not combinable with `history_upload`);
switching an existing one changes new objects only, so sessions already written
stay SSE-KMS and the fence-aware erase cannot erase them until their objects are
rewritten. If a customer-managed `kms_key_arn` encrypted them, keep it set and
its key enabled, not scheduled for deletion, meanwhile (with `null` they use
`aws/s3`; nothing to keep)
([infra#730](https://github.com/AgentWorkforce/infra/issues/730)). Why each setting matters:
[Sessions bucket settings](../../../../docs/self-hosted-eks.md#sessions-bucket-settings).

## People and access

| Who | Why |
|---|---|
| Kubernetes operator (on the cluster's network/VPN) | runs the scripts |
| AWS admin | Pod Identity associations, ACM certificate, maybe a new RDS instance |
| OpenSearch FGAC admin (master role or user) | `02-opensearch-roles.sh` |
| Okta admin | creates the app and assigns the group |
| DNS admin for the app domain | four records to the ALB |

Laptop: `aws` v2, `kubectl`, `helm` 3, `jq`, `openssl`, `curl`, `python3`
3.10+, and outbound access to `ghcr.io` and `raw.githubusercontent.com`
(`01-preflight` checks all of it). Run every script as `bash <script>.sh`
(macOS `/bin/bash` 3.2 works; `sh` and `zsh` don't).

You do not create Postgres roles yourself. `03` asks for the RDS master
password at a hidden prompt, stores it in Secrets Manager
(`agent-relay/rds-admin`), and creates every login.

## Steps

1. **Settings.** `bash autoenv.sh <app domain>` writes `env.sh` from the
   cluster and AWS (read-only). It asks for the first admin's email, plus the
   RDS endpoint and master user when there is not exactly one PostgreSQL 16+
   database, and the OpenSearch domain when there is more than one. Set
   `NAMESPACE`/`RELEASE` for a non-default install; both go into `env.sh`.
   Review what it prints and fill in any placeholder it lists. Or `cp env.example.sh env.sh` and fill it in. `VALUES` is your filled-in
   values file. No passwords go in `env.sh`.
2. **Look first (read-only).**
   `bash 00-collect.sh`, `bash 01-preflight.sh`, and if the search indexer is
   failing, `bash 04-indexer-triage.sh`.
3. **OpenSearch roles** (only if FGAC is on): `bash 02-opensearch-roles.sh`
   with the OpenSearch admin (`OS_AUTH=basic` for an internal master user).
   With `ERASER_ROLE_ARN` set it also creates the `relayhistory_eraser` role
   (delete-by-query on the index prefix) and maps the session eraser role.
4. **Install or repair:** `bash 03-install.sh` (about 15 minutes). It backs up
   every install Secret first, creates the database logins, writes the
   Secrets, upgrades the chart and waits for migrations. Rerun after a failure
   with `RDS_ADMIN_SECRET_ARN=<arn> bash 03-install.sh`.
5. **Ingress:** `bash 05-ingress.sh`. Give the four DNS records it prints to
   the DNS admin.
6. **Verify:** `bash 07-verify.sh` until green.
7. **First admin.** Read the one-time setup key, then open
   `https://<DOMAIN>/login`, choose **First-time setup: enter setup key**, and
   set a password (12+ characters). Do this before anyone opens the desktop
   app as that admin.
   ```sh
   kubectl --context "$KUBE_CONTEXT" -n agent-relay get secret agent-relay-secrets \
     -o jsonpath='{.data.selfhost-setup-key}' | base64 -d; echo
   ```
8. **Okta.** The Okta admin creates an OIDC **Web Application** (Authorization
   Code; sign-in redirect `https://<DOMAIN>/login/oidc/callback`; assigned to
   `OKTA_GROUP`). Then `OKTA_MODE=console bash 06-okta.sh` and paste the
   client ID and secret. Then `bash 07-verify.sh --final` and
   `bash 01-preflight.sh --final`.
9. **Okta acceptance (people, in a browser):** "Continue with Okta" appears; a
   group member signs in; someone outside the group is refused.
10. **Users.** With Okta, add people to `OKTA_GROUP`; anyone with an
    `ALLOWED_DOMAIN` email joins as a member. Without Okta, the owner runs
    [`docs/gcp-install/add-user.sh`](../../../../docs/gcp-install/add-user.sh)
    `<DOMAIN> member`, which prints a temporary password.
11. **Desktop.** Install the customer-profile build, click **Continue in
    browser**, sign in. Google/Microsoft buttons instead mean the app can't
    reach the site (VPN, DNS); fix that and reopen it.
12. **Prove it.** Send a message in a desktop session; it shows on the
    dashboard's Sessions page; search finds it within about a minute.
13. **Back up.** Move `$STATE_DIR/backups/<time>-after-03/secrets.json` into
    your secret store and delete the laptop copy. Back up keys from the
    cluster, never from `~/.agent-relay-install`.

Every script exits non-zero when a required check fails. Don't read a green
summary line over a red exit code.

## Decision points (01 prints each)

- **Master-owned tables.** If an older release migrated as the master user,
  01 prints one of: `in-place OK` (carry on), `reset needed` (only after
  confirming nobody has signed in or stored anything:
  `bash 03-install.sh --reset-databases`), or `data present: STOP` (new
  PostgreSQL 16+ instance; never reset over data).
- **PostgreSQL 15:** stop. Create RDS PostgreSQL 17 in the same VPC and subnet
  group, allow 5432 from the cluster, set `RDS_HOST`, run 03.
- **Pod Identity MISSING:** agree the role with the AWS admin, set
  `POD_IDENTITY_ROLES="sa=roleArn,..."`, and 03 creates the associations.
- **FGAC off:** the domain access policy must allow both roles `es:ESHttp*`.
- **Saved passwords missing** (`dedicated-owner HoopDb exists but STATE_DIR
  lacked saved passwords`): an earlier `configure-rds.sh` ran on another
  machine. Run 03 there, copy its `~/.agent-relay-install/passwords/`, or run
  `bash 03b-rekey-logins.sh` and then 03.

## Known failures

| Symptom | Fix |
|---|---|
| indexer `pipeline consumer secret is not JSON` / `malformed-url-or-json` | 03 rewrites the Secret; never re-apply hand-written Secret YAMLs |
| indexer `security_exception` / 403 | 02, then `kubectl rollout restart` the indexer |
| indexer `Unable to locate credentials` / `AccessDenied` | Pod Identity: `POD_IDENTITY_ROLES`, rerun 03 |
| indexer `ETIMEDOUT` to OpenSearch | domain security group must allow 443 from the cluster |
| helm `search.opensearch.url must be a base https origin` | add `https://` to the URL in `VALUES` |
| helm `origin must be a public HTTPS origin` | a leftover `example.com` in `VALUES` |
| relaycast stuck in `Init`, `_engine_migrations does not exist` | `kubectl delete job relaycast-migrate-<hash>`, rerun 03 |
| reset refused: `NOT_OWNER` | rerun 03 without `--reset-databases` |
| dashboard loads, but the desktop app can't reach the server, uploads stay on "Waiting to retry" and web sign-in says "That request failed" | the certificate misses `api.`/`cast.`/`history.`: a parent-zone wildcard (`*.example.com`) does not cover `api.ar.example.com`. Request `DOMAIN` + `*.DOMAIN`, set `CERT_ARN`, rerun 05 (it refuses an uncovered certificate) |
| Okta `no_matching_policy` | leave `OKTA_ISSUER` empty (org issuer) |
| Okta `User is not assigned` | add the person to the group |
| Okta callback error or spinner | relay-control can't reach `*.okta.com` (06 checks this first) |

## Never

- `kubectl apply` of old hand-filled Secret YAMLs.
- The RDS master password in chat, email or `env.sh`; 03 asks for it.
- `--reset-databases` without the data owner's explicit OK.
- Rebuilding `agent-relay-secrets` from `~/.agent-relay-install` to add the
  Okta secret: that folder may not hold the encryption key. 06 patches one key.

## Okta acceptance, secret rotation and turning Okta off

Rerun 06 with the new secret (it stores it and restarts relay-control), have a
real person sign in, then deactivate, test and delete the old secret in the
Okta console. `bash 06-okta.sh --off` removes the whole OIDC block and proves
login-config has no OIDC.

## Optional: deleting sessions (operator session erase)

Off by default. A workspace owner can hard-delete a session only once all
three stages of
[`docs/operator-session-erase-upgrade.md`](../../../../docs/operator-session-erase-upgrade.md)
are on. `08-session-erase.sh` runs them on an existing install, one stage per
run, in order.

**Start with the read-only check.** It changes nothing and is what to send
when asking for help with a half-configured install:

```sh
bash 08-session-erase.sh --check
```

It always reports the three switches, the erase env each runtime Deployment
really carries (read API, search consumer, ingest edge, relay-control) and
unfinished rollouts, Jobs that wrongly carry the fence, the erase Secrets
(names and keys only), the search backend (and OpenSearch FGAC), bucket
versioning, whether `VALUES` carries every erase key that is on, and an
unauthenticated probe of the erase route from Control when the API is on.
Then it names the next stage and lists only that stage's unmet requirements
with their fixes: the admission, direct-upload and Control grant modes and the
legacy ingest/worker Deployments appear while the fence is the next stage;
the S3 key, search identity and pool size while bytes is; the NetworkPolicy
and API Secret while the API is. FAIL = half-configured or drifted; TODO = not
done yet.

| Stage | Changes | Needs first |
|---|---|---|
| `--stage fence` | `global.operatorSessionErase.fenceEnforced=true`: the permanent erase fence on every read API, consumer and ingest replica (never on Jobs) | ingest edge + read API on; `admission.mode=sync`, `uploadDirect.mode=off`, `relay-control.historyUpload.mode=off` (drain first); legacy alleyoop ingest and every `worker.components.*` at zero replicas; no ClickHouse search; exactly one search consumer; with the fence-aware workers, a Locker bucket with versioning Enabled, default encryption none or SSE-S3 (a Terraform-example bucket needs `sessions_bucket_encryption = "AES256"`) and no lifecycle rule expiring objects, versions or delete markers under the key root |
| `--stage bytes` | `sessions-pipeline.operatorSessionErase.bytes.enabled=true` + the S3 and search Secret names | fence verified; versioned Locker bucket (MFA delete must be off too, though 08 does not check it); `ingestEdge.postgres.poolMax >= 2`; the eraser's S3 key; the search eraser identity |
| `--stage api` | `operatorSessionErase.api` and `relay-control.sessionErasureApi` together: same Secret and key, URL `http://<release>-ingest-edge.<namespace>.svc.cluster.local`; creates the API Secret (64 random hex characters) if missing | bytes verified; an ingest NetworkPolicy, if on, admits relay-control |

Each stage runs a read-only preflight and refuses on anything unmet, renders
the chart with the cluster's Kubernetes and API versions and the deployed
values + only its keys (and with `VALUES` + every erase key that is on after
the stage, the fence included, so a later `03`/`06` keeps them), asks for
confirmation (`ERASE_CONFIRM=yes` to skip), backs up the install Secrets and
records the Helm revision and image digests, then runs one
`helm upgrade --reuse-values -f <the stage's keys>` at the deployed chart
version and verifies in the documented order (read API, consumer, ingest,
Control). The keys are also written into `VALUES` (backup kept). A stage that
is already on in every serving pod changes nothing in the cluster but still
writes any erase key `VALUES` lacks (an install enabled by hand, an older
`VALUES`); `--check` fails while `VALUES` lacks one. A stage counts a switch
as on or off only once its rollout has finished (no old pod still serving).

`STATE_DIR` holds the Secret backups and credential files: every stage
refuses unless the whole tree belongs to you with no group/other access and
no symlinks (`chmod -R go-rwx "$STATE_DIR"`). Keep it on the dedicated,
encrypted runner the install uses, and wipe it (after moving the backups to
your secret store) when the runner is retired.

**Default installs stop at the fence.** The chart's default legacy worker
components (`hoopdb-indexer`, `referee`, `bob-costas`) run on a stock EKS
install, and the fence refuses them. Scaling them to zero stops those
workers (new sessions still list through the native consumer, but get no
summary from `bob-costas` and no status from `referee`); agree it with the install owner and Agent Relay support, set
`sessions-pipeline.worker.components.<name>.replicas: 0` in `VALUES`, and run
`03-install.sh` before `--stage fence`.

**A running `session-brief`** (AI titles and summaries) counts as a legacy
worker that must be at zero replicas, unless `08` verifies all of this on the
running Deployments: it carries `SESSION_ERASE_FENCE_ENFORCED=1`
(`components.session-brief.eraseFence.enforced: true` in the release), runs the
ingest edge's image pinned by digest, that image is in
`global.operatorSessionErase.fenceCapableBriefDigests`, its Locker and key root
are the ingest edge's, push and the first-summary lane are off, and it is ready
on `/readyz`. `08` names each missing condition and never turns the opt-in on
itself. Each setting is read from the one container with the literal
`SERVICE=session-brief` (every gated role likewise).
A sidecar with its own image is ignored; a second worker container, `envFrom`,
`valueFrom` or a repeated setting is refused. `update.sh` pauses at
`legacy-workers` in the same case. To roll it back, scale it to zero; never
turn its fence or the erase off while it runs.

**Only the current rollout counts.** One rule covers the read API, the search
consumer, the ingest edge, relay-control and the legacy workers. Every pod must
belong to the current revision of a running Deployment, by owner UID, and none
may be terminating. Zero replicas counts only when the scale-down is observed
and no pod is left. A stage waits for the pods it replaces, so a normal upgrade
needs no cleanup. If `08` names a pod that will not go by itself (an orphan, or
a `Failed` pod not reported as stopped), it prints the delete command. A
`Failed` or `Succeeded` pod whose containers are all reported stopped is ignored.

**Cluster access for `08`** (the namespace only): get and list on
`deployments`, `replicasets`, `pods`, `jobs`, `configmaps` and `secrets`, get
on `pods/log`, and create on `pods/exec` for `--check` once the API is on. A stage also needs
watch on `deployments` and `pods`, create, patch and delete on `jobs` and
`configmaps`, create on `secrets`, and what `helm upgrade` needs. If the login
can't list `deployments`, `replicasets` or `pods`, the fence, bytes and api
stages refuse. `--stage bytes-off` then refuses too, because it can't prove
that the erase API is off. The same three stages refuse if `jobs` can't be
listed, or a Job carries the fence or uses `envFrom` (which could bring it); the
rollback stages only warn about it.

**Before you activate it**, finish the
[Before activation](../../../../docs/operator-session-erase-upgrade.md#before-activation)
checks: Helm values against the live state, no other writer on the database, and
current evidence of the OpenSearch role mapping. `08` does not do them. With the
fence-aware workers, `--stage bytes` and `--stage api` also read the one-time
worker transition from the database and refuse without it; `--check` never reads
the database and reports it as `UNKNOWN`.

**S3 key or eraser role.** The eraser never reuses the ingest writer's
identity. Pick one:
- *Static key* (default): the AWS admin creates an IAM user with only the
  policy from `bash 08-session-erase.sh --print-s3-policy`
  (`s3:ListBucketVersions` on the bucket for the key root prefix,
  `s3:DeleteObjectVersion` on `<bucket>/<keyRoot>/*`) and one access key. Give
  the key to `--stage bytes` at its hidden prompt, as two lines on stdin with
  `ERASE_S3_FROM_STDIN=1`, or as an existing Secret (`ERASE_S3_SECRET`).
- *Eraser role* (ingest on EKS Pod Identity): set `ERASE_AWS_ROLE_ARN` to a
  dedicated IAM role. The eraser uses the ingest pod's Pod Identity
  credentials only to call STS `AssumeRole` on that role (900 s sessions) and
  signs every S3 and OpenSearch request with the role's credentials. The AWS
  admin creates the role from `bash 08-session-erase.sh --print-iam-policy`:
  its permissions (`eraserRolePermissions`), its trust policy
  (`eraserRoleTrust`: `sts:AssumeRole` and `sts:TagSession` for the ingest
  Pod Identity role) and the statement the ingest role needs
  (`ingestRoleStatement`: `sts:AssumeRole` on the eraser role). On a bucket
  whose default encryption is SSE-KMS with a customer managed key, both
  policies (role and static key) also carry `UseSessionBucketKmsKey`
  (`kms:GenerateDataKey` and `kms:Decrypt` on that key through S3 only); the
  key policy must allow the eraser too unless it delegates to IAM. That
  grant serves erase **without** the fence-aware workers: with them,
  `--stage fence` and `--stage bytes` still refuse an `aws:kms` bucket (see
  the fence row above) until it is SSE-S3 or none, whatever the policy says.
  If 08 can't read the encryption or resolve the key, it says so on stderr
  with the statement to add by hand (`update.sh --create-eraser-role` stops
  instead of replacing the role's policy without it)
  ([upgrade doc](../../../../docs/operator-session-erase-upgrade.md#prepare)). Set
  `ERASE_INGEST_ROLE_ARN` if this login cannot read the Pod Identity
  association. No S3 Secret is created. IRSA is not supported. To move an
  install from a static key to a role: `--stage api-off` (if the API is on),
  `--stage bytes-off`, then `--stage bytes` again with `ERASE_AWS_ROLE_ARN`
  set, then `--stage api`. `--stage bytes` and `--stage api` refuse until the
  ingest logs that it assumed the role (`session_erase_aws_role assumed`).
  A release that already uses the role for only one store keeps that split.

The script never creates IAM.

**Search identity.**
- OpenSearch with fine-grained access control and the internal user database:
  the OpenSearch admin creates a dedicated internal user that may only delete
  session documents under the index prefix; put it in a Secret (keys
  `SESSION_ERASE_OPENSEARCH_USERNAME`, `SESSION_ERASE_OPENSEARCH_PASSWORD`)
  and set `ERASE_OPENSEARCH_SECRET`.
- OpenSearch with IAM/SigV4 (an IAM master role, no internal user
  database): use the eraser role above; `--stage bytes` sets
  `opensearch.auth: sigv4`. The domain access policy must allow the role
  (`es:ESHttpPost` on `<domain>/<prefix>-*/_delete_by_query` only). With FGAC on, the OpenSearch
  admin maps the role to the `relayhistory_eraser` FGAC role by rerunning
  `02-opensearch-roles.sh` with `ERASER_ROLE_ARN` (it records
  `$STATE_DIR/opensearch-eraser-mapping`; set `ERASE_OPENSEARCH_ROLE_MAPPED=yes`
  if the mapping was made another way, which a non-default index prefix
  needs: 02 scopes the role to `relayhistory-*`). 02 refuses to add the role
  to a `relayhistory_eraser` mapping that already names anyone else. Without the role, `--stage bytes`
  refuses on an IAM-only domain and byte deletion stays off.
- PostgreSQL search: `rds-setup.sh post` with `PROVISION_ERASE_SEARCH_LOGIN=1`
  writes the `bulls96_session_erase_search` URL to
  `$STATE_DIR/secret-files/session-erase-search-runtime/`; `--stage bytes`
  turns that file into Secret `ERASE_PG_SECRET`. The dedicated-owner RDS layout
  this recipe installs leaves that login NOLOGIN with no reviewed activation
  path, so on those installs `--stage bytes` refuses.

**Roll back** in reverse: `--stage api-off` (ingest API, member own-session
erase `ownerEnabled` and Control handoff off together; fence and bytes stay), then `--stage bytes-off`. There is no
fence-off: once any erase exists, removing the fence can bring erased bytes
or search rows back. Before the first erase, a failed upgrade may go back to
the Helm revision and images the stage recorded (`$STATE_DIR/session-erase/`:
configured image references and the running image IDs), plus the RDS snapshot
you took before confirming its prompt. The stage only asks about that snapshot
and records nothing about it: write its identifier down next to that record
before you confirm. After the first erase, keep the erase records and recover
only with fence-capable images and values.

## Optional: in-app Desktop updates from your own feed (10-desktop-updates.sh)

`bash 10-desktop-updates.sh setup` turns on Settings > Updates in the Desktop
app, served by this install's relay-control. Set in `env.sh` first:
`DESKTOP_FEED_PROFILE` (the feed profile id Agent Relay gives you) and
`DESKTOP_FEED_AWS_ACCOUNT_ID` (the account that holds the key and bucket);
optional `DESKTOP_FEED_KMS_KEY_ALIAS`, `DESKTOP_FEED_S3_BUCKET`,
`DESKTOP_FEED_S3_PREFIX`. It needs the EKS Pod Identity Agent add-on.

setup creates or reuses an Ed25519 KMS signing key and a private, versioned,
SSE-S3 bucket; gives relay-control's Pod Identity role a least-privilege policy
for them; writes the overlay `$STATE_DIR/desktop-feed/values.json`
(`relay-control.extraEnv` `SELFHOST_DESKTOP_FEED_*`) and applies it with
`helm upgrade --reuse-values` on the chart version already deployed, stopping
if the relay-control image changed; then registers the profile, binds the
workspace and mints a publisher token (mode 0600 under `$STATE_DIR`, never
printed). It prints `DESKTOP_FEED_PUBLIC_KEY=...`, the public key to send back.
`verify` and `print-key` are read-only; `publish <version>` verifies the
attested operator before it runs.

Every later `03`, `06`, `09` or `update.sh` upgrade keeps the feed settings:
`lib.sh` `helm_args` adds the overlay after the HoopDb layout overlay whenever
the file is non-empty.

## Tests

`bash tests/offline.sh` runs every script against stub `kubectl`, `aws`,
`helm` and Okta (no cluster, no cloud), including `tests/session-erase.sh`
for `08-session-erase.sh` and `tests/upgrade.sh` for `09-upgrade.sh`, `tests/update.sh` for `update.sh` and
`tests/refresh-kit.sh` for `refresh-kit.sh`, all under `/bin/bash`. CI runs it in `lint.yml`. Run it after any edit.
The operator support scripts in `scripts/selfhost/support/` have their own
suite: `bash scripts/selfhost/support/tests/support-scripts.sh`.
