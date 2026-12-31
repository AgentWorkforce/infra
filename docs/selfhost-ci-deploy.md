# Deploying an environment from CI

Every change to an environment's Helm releases goes through GitHub Actions: a reviewed plan, an approved
apply, a snapshot first, health checks after, and a rollback in the same workflow. Nobody runs `helm upgrade`
from a laptop.

```
GitHub job ──OIDC──> role that can only start one CodeBuild project ──> CodeBuild in the cluster's VPC
  bundle (charts + env)  ─── S3 ───>                                     ci-deploy.sh plan|apply|rollback
  report (plan.md, diff) <── S3 ────                                     ──> private EKS API, RDS / Postgres
```

The EKS API stays private (or limited to operator addresses): GitHub runners never reach it.

## Pieces

| Piece | Where |
|---|---|
| AWS: OIDC roles, CodeBuild projects, bucket, EKS access | `terraform/modules/aws/ci-deploy` (one instance per environment) |
| Reusable workflow | `.github/workflows/selfhost-ci-deploy.yml`, pinned to a commit by the caller |
| Bundle, start, log, report | `scripts/selfhost/ci-deploy-run.sh` (GitHub side) |
| Plan, apply, rollback | `scripts/selfhost/ci-deploy.sh` and `ci_deploy_plan.py` (CodeBuild side) |
| Values and settings | the caller's repository: one directory per environment (below) |

## Environment directory (caller repository)

```
<env>/deploy.json      releases, snapshot, health checks
<env>/values/*.yaml    non-secret values; Secrets are referenced by name, never inlined
<env>/allow-drop.txt   reviewed exceptions to the drop guard (optional)
<env>/replace-orphans.txt  reviewed Jobs made outside Helm that the apply replaces (optional)
<env>/plan-rbac.yaml   the module's plan_rbac_manifest output (re-applied by every apply)
```

```json
{
  "environment": "dev",
  "releases": [
    {"name": "agent-relay", "namespace": "agent-relay-dev", "chart": "infra/charts/agent-relay",
     "values": ["infra/charts/agent-relay/values-eks.yaml", "env/values/agent-relay.yaml"], "timeout": "25m"}
  ],
  "snapshot": {"type": "rds", "instance": "agent-relay-dev-pg"},
  "health": ["https://dev.example.com/readyz"]
}
```

Paths are relative to the bundle: `infra/charts` is this repository's charts at the caller's `infra-ref` (what
the environment runs), `infra/scripts/selfhost` the deploy scripts at `tools-ref` (the workflow's own pin, so an
environment on an older chart still gets the current tooling), and `env/` is the environment directory. `snapshot` is one of:

- `{"type": "rds", "instance": "<id>", "keep": 30}`: `CreateDBSnapshot` named `<module name>-<run>`, waited on.
  Old snapshots are pruned first (`keep`, below).
- `{"type": "pg_dump", "databases": [{"label": "control", "namespace": "<ns>", "secret": "<Secret>", "key": "<key>"}]}`:
  a custom-format `pg_dump` per database, streamed to `s3://<bucket>/snapshots/<run>/<label>.dump`. The URL is
  read from the Secret inside the job and never printed. Use a session-mode (not transaction-mode) pooler URL.
  For `sslmode=verify-full`, add `"ca": {"configMap": "<name>", "key": "ca.crt"}` (same namespace): the
  CA the application trusts becomes `PGSSLROOTCERT` for the dump.
- `{"type": "none"}`.

### RDS snapshot retention

Every apply creates a manual RDS snapshot, and an AWS account holds at most 100 manual snapshots per region
(`SnapshotQuotaExceeded` after that, which fails the apply before Helm runs). So before it creates this run's
snapshot, the apply prunes the deploy's own old ones:

- It lists the instance's manual snapshots (`DescribeDBSnapshots --db-instance-identifier <id> --snapshot-type
  manual`, every page). A candidate is a snapshot this deploy's CI made, and must meet all of these:
  - its status is `available` and it has a `SnapshotCreateTime`;
  - its id is exactly `<module name>-<run id>-<run attempt>`, the shape the workflow's `RUN_ID` gives;
  - it is tagged `agent-relay/run=<run id>-<run attempt>`, matching its id, the tag every CI snapshot gets.

  No other snapshot is deleted, whoever made it, even one named under the deploy's prefix:
  - a hand-made `<module name>-before-migration`;
  - a sibling deploy's `<module name>-2-<run>`;
  - an untagged copy;
  - one made by other tooling or another deploy.

  A snapshot that fails the tag check is logged and left alone, and it is not counted.
- A snapshot tagged `agent-relay/keep=true` is protected: never deleted, and not counted. The script matches the
  key and the value ignoring case (and spaces around the value); IAM matches the value ignoring case, and the key
  as AWS matches tag keys in conditions.
- A snapshot the listing returns twice is counted once.
- With `keep` or more unprotected candidates, the oldest (by `SnapshotCreateTime`) are deleted until `keep - 1`
  remain, so `keep` remain once this run's snapshot exists. Each deletion is logged by id, and the apply waits (up
  to 5 minutes in all) for the deletions to finish before the create.
- `keep` is an integer from 5 to 1000; default 30.
- Pruning is best effort. A failed deletion is logged and the next one is tried. A listing or tag read that fails or
  cannot be parsed (no `DBSnapshots` or `TagList` array), or a listing of more than 100 pages, is logged and nothing is deleted, so a snapshot whose tags
  cannot be read is never deleted. Only a failed `CreateDBSnapshot` fails the apply, with its own error.

To keep a deploy's restore point for good, for example before a one-way migration, dispatch the apply with the
reusable workflow input `keep-snapshot: true` (the caller workflow has to pass it through, like
`force-upgrade-release`); it reaches `ci-deploy.sh` as `CI_DEPLOY_KEEP_SNAPSHOT=1`, which tags this run's snapshot
`agent-relay/keep=true`. To protect or release an existing snapshot, add or remove that tag in RDS
(`aws rds add-tags-to-resource` / `remove-tags-from-resource`). Protected snapshots still count against the
account quota: delete them by hand once they are no longer needed.

The rules above are enforced by `ci-deploy.sh`. The `terraform/modules/aws/ci-deploy` module adds a coarser IAM
backstop, not the same rules:
- `RdsSnapshotTags` allows `rds:ListTagsForResource` on `<module name>-*` snapshots.
- `RdsSnapshotPrune` allows `rds:DeleteDBSnapshot` on `<module name>-*` snapshots, only when they carry an
  `agent-relay/run` tag (any value).
- `RdsSnapshotKeepDeny` denies `rds:DeleteDBSnapshot` on any snapshot tagged `agent-relay/keep=true`, using the
  `rds:snapshot-tag/<key>` condition key, which `DeleteDBSnapshot` supports.

IAM does not check the exact id shape or that the run tag matches the id: only the script keeps a sibling deploy's
`<module name>-2-<run>` snapshots (which match `<module name>-*` and carry a run tag) and other mistagged snapshots
safe. The apply role also keeps `rds:AddTagsToResource` on `<module name>-*` snapshots (it tags the snapshot it
creates), so the role itself could retag a snapshot, for example overwrite `agent-relay/keep` or add an
`agent-relay/run` tag, and then delete it; `ci-deploy.sh` never does.

None of these statements covers the database. The tags used to count the snapshots normally come from the
`describe-db-snapshots` listing, so counting works without them. Until the module is applied with them, the tag read
that `ci-deploy.sh` makes right before each delete fails with `AccessDenied`: that snapshot is skipped and logged,
nothing is deleted, and the apply creates its snapshot as before.

## Secrets

Secret values live in AWS Secrets Manager, never in git, a laptop or a log. A `secrets` entry in `deploy.json`
copies one Secrets Manager secret into Kubernetes Secret keys whenever an apply runs (server-side apply of
that key only; other keys of the Secret are untouched). With `"generate": "base64url-32"` the apply job creates the
secret the first time (32 random bytes, unpadded base64url), so a shared key such as the direct-upload
witness is minted inside AWS and written to every consumer from the same value:

```json
"secrets": [
  {"source": "agentrelay-dev/upload-witness-key", "generate": "base64url-32",
   "targets": [{"namespace": "agent-relay-dev", "name": "agent-relay-upload-witness", "key": "upload-witness-key"}]}
]
```

The module's `secrets_manager_prefix` (e.g. `agentrelay-dev/`) is the only Secrets Manager scope the apply job
can read or create; the plan job has none, and its report lists the mappings without values.

Secrets are synced only when an apply runs, that is when the plan has changes (or with `FORCE_UPGRADE=1` or `force-upgrade-release`; a forced apply syncs every mapping). Pods
read a value when they start: the upgrade that first references a secret restarts its consumers, but after
rotating a value in Secrets Manager, restart the consumers (or ship the rotation with a values change).
Each data key is written with its own field manager, so mappings that share a Secret never remove each other's
keys, and an existing Secret keeps its type. The apply reads every source before it writes any key, then writes
the keys. Both steps run up to `CI_DEPLOY_JOBS` (default 6) at a time, so the `secrets:` log lines can appear in any
order. A source named by several mappings is read, or generated, once. Any failed read or write stops the apply
before Helm runs.

## What each mode does

**plan** (read-only; from the protected branch only): builds chart dependencies one chart at a time, then for every
release at once (up to `CI_DEPLOY_JOBS`, default 6) reads the live release (`helm get values/manifest/hooks`),
renders the upgrade with `helm upgrade --dry-run=server`, and compares. Each release's output is printed in
`deploy.json` order.
The report (`plan.md` in the job summary, `diff.txt` and per-release JSON as an artifact) lists added,
changed and dropped values and resources. Secret data and secret-looking values appear only as digests.

The **drop guard** refuses a plan that removes a live user-supplied value or a live rendered resource
(including hooks), unless `allow-drop.txt` lists it:

```
value agent-relay relay-control.featureX        # the path and everything under it
resource agent-relay ConfigMap/agent-relay-dev/old-config
```

A first plan that is not empty means the committed values do not reproduce what is live: fix the values,
do not apply.

**apply** runs only when the plan has changes, in the caller's approval environment (its required reviewers
approve). It rebuilds the bundle and refuses if the digest differs from the plan's, re-runs the plan and
refuses if any release's revision moved since the reviewed plan, snapshots, applies `plan-rbac.yaml`, runs
`helm upgrade --install --wait` per changed release (or a per-workload wait with `waitExclude`, below), fails on any Job that failed during the upgrade (helm
`--wait` does not), records the running images and chart versions, and checks every health URL for a 2xx.

**Excluding a workload from the wait.** `helm --wait` waits for every Deployment, StatefulSet and DaemonSet of
the release, so one workload that is unhealthy for reasons unrelated to the change (for example a worker whose
fix is still in review) times out every upgrade of the release and leaves it `failed`. A release may list such
workloads by name in `"waitExclude": ["<name>", ...]`. The apply then runs `helm upgrade --install` without
`--wait` (the `timeout` still bounds hooks) and waits itself for what the upgraded release renders
(`helm get manifest`), with the readiness Helm checks: Deployments, StatefulSets and DaemonSets (rollout
complete), standalone Pods (Ready), PersistentVolumeClaims (Bound) and LoadBalancer Services without
`externalIPs` (an ingress address). Everything shares one deadline, the release `timeout`; any item not ready by
then fails the apply, as does any failed Job. Each excluded workload is skipped and logged with its ready count
(`readyReplicas/replicas`, or `numberReady/desiredNumberScheduled` for a DaemonSet). A name that matches no
workload of the release is logged and ignored. Because Helm already recorded the upgrade as `deployed` before
these checks, a gated workload that does not become ready makes the apply rewrite Helm's history to what
`helm --wait` records on the same failure: the new revision `failed` (with the reason), the previous one `deployed`
again (only those release Secrets change, each replaced at the resourceVersion it was read with), then fail with
that rollback revision. "Previous" is the newest revision that was `deployed` before the upgrade, not the newest
revision of any status, so an earlier failed revision is never promoted. On a first install, or when no revision
was deployed before, only the new revision is marked `failed` and the apply says there is nothing to roll back to. For
an existing release the apply reads the Helm history before changing anything (before orphan Jobs are replaced): a
release whose status cannot be read (other than "not found"), or whose history cannot be read, stops the apply
with nothing changed, rather than guessing that nothing was deployed.
If the rewrite itself fails, the apply says Helm still reports the revision deployed and still fails. The tradeoff: an excluded workload can roll out broken without
failing the apply, so list only a workload whose state is tracked elsewhere, and remove the entry once it is
healthy again. Unset or empty keeps the release-wide `--wait`.

**Forcing one release.** An apply with no changes does nothing, so a release left `failed` (for example after a
Helm timeout whose change is nevertheless live) stays `failed` until its next real change. To reconcile it on
purpose, dispatch `mode=apply` with the reusable workflow input `force-upgrade-release: <release name>`: the apply
job runs even though the plan shows no changes, and `ci-deploy.sh` upgrades exactly that release
(`FORCE_UPGRADE_RELEASE`), with the same snapshot, revision check, Job checks, `waitExclude` and health checks as
any apply, and it also waits for that release's existing Helm-rendered Jobs (a hash-named migration Job left failed
or running by an earlier attempt is not recreated by the re-upgrade): one still running is waited for, and one that
failed makes the forced apply fail instead of being skipped. Pre-existing Jobs created by a CronJob are not counted
(a CronJob Job created after the upgrade starts is waited on, as in any apply). The plan job refuses a name that is not in
`deploy.json`, before the approval gate. Other unchanged releases are skipped.

**Orphan Jobs.** `helm upgrade` refuses to adopt an object it renders when a same-named live object has no Helm
ownership for the release, for example a hash-named bootstrap Job someone ran by hand. List such Jobs, after
review, in `replace-orphans.txt` (`job <release> <namespace>/<name>  # why, who approved`). For a release with
entries, the plan's dry run takes ownership (writing nothing) and then refuses unless every unowned live object
it would take is a listed Job that has finished; the plan log names the Jobs the apply will replace. The apply
deletes each one, only if it is still unowned and finished, right before that release's upgrade, which
re-creates it. Remove the entries once applied.

**rollback**: `helm rollback <release> <revision> --wait`, then the health checks. Also gated by the approval
environment. The revision to return to is the "Live revision" column of the plan that preceded the apply.
A rollback does not undo database migrations: restore from the run's snapshot if one must be undone.

## Setting up an environment

1. Apply the module once per environment (an operator with admin rights; afterwards the module itself can
   be applied from CI). Inputs: the cluster, its security group and private subnets, the KMS key, the GitHub
   repository and the approval environment name.
2. `kubectl apply -f` the `plan_rbac_manifest` output, and commit it as `<env>/plan-rbac.yaml`.
3. In GitHub, create the approval environment: required reviewers, "prevent self-review", deployment
   branches limited to the default branch.
4. Commit the environment directory with values that reproduce what is live, and a caller workflow:

```yaml
jobs:
  deploy:
    uses: AgentWorkforce/infra/.github/workflows/selfhost-ci-deploy.yml@<commit>
    permissions: { contents: read, id-token: write }
    with:
      environment-dir: deploy/dev
      infra-ref: <commit of AgentWorkforce/infra whose charts deploy>
      tools-ref: <the commit in the uses: line above>
      mode: ${{ inputs.mode }}
      approval-environment: dev
      aws-region: us-west-2
      plan-role-arn: <plan_role_arn>
      apply-role-arn: <apply_role_arn>
      plan-project: <plan_project>
      apply-project: <apply_project>
      bucket: <bucket_name>
      log-group: <log_group>
      rollback-release: ${{ inputs.rollback_release }}
      rollback-revision: ${{ inputs.rollback_revision }}
      force-upgrade-release: ${{ inputs.force_upgrade_release }}   # optional; see "Forcing one release"
      keep-snapshot: ${{ inputs.keep_snapshot }}   # optional boolean; see "RDS snapshot retention"
```

5. Dispatch `plan`. The first plan must show no changes: that proves the committed values are what is live.

## Exclusive AWS Control migration (opt-in, staging rehearsal required)

Use this only for an existing single-replica Control where the new API must wait for a new,
hash-named migration Job. Ordinary installations omit this field. Never scale down before dispatch.
The caller in enterprise-onboarding must pin the reusable workflow and tools-ref to the reviewed
infra commit, keep both HTTPS public `/cloud/api/health` URLs in `health`, use an RDS snapshot,
and add a one-use top-level entry to deploy.json for the approved revision. For example,

```json
{
  "controlCutover": {
    "release": "agent-relay",
    "deployment": "relay-control",
    "fromRevision": 79,
    "previousJob": "relay-control-migrate-85aef14f",
    "owner": "named-recovery-operator",
    "seconds": 300
  }
}
```

Before approval, review the plan, Job replacement allowlist, old and new digests, and recovery
procedure with the named operator and a backup. Stage all required service accounts, secrets,
network access and image pulls first. The migration must run against the existing environment
after secret sync and before any other Helm resource changes. Isolate this release and avoid
unrelated changes in the umbrella chart. Require tested recovery for writes since the snapshot.
If consistency requires a final write freeze or additional writers, this procedure is insufficient.
Control owners must confirm callback and sender safety, pause external ingress as needed and
verify no workers outside the Deployment can process moved callbacks. API downtime is expected.

Keep all changes on the same one-slot CodeBuild apply project. GitHub serializes apply and
rollback by project. Freeze manual scaling, autoscaling, alternative pipelines and rollback
until the operator closes the window. The annotation protects cooperating cutovers only.
Keep independent monitoring of ALB targets, 5xx and authenticated probes on both hosts and
an out-of-band pager. Reserve recovery time beyond the forward-progress budget. Ensure the
build has that time remaining when the snapshot finishes.

The apply checks revision, predecessor, ready capacity, endpoints, admission and public health
before snapshot and again just before the drain. After secret sync a fresh server-side Helm
render must pass validation and match the planned Control Deployment and migration Job.
A rejected render leaves replicas untouched. Inspect any synced credentials before retrying.
It claims the Deployment and sets zero replicas
in one resource-version-checked patch, waits for all matching pods to disappear, creates the
rendered Job with Helm ownership, waits for Complete, then lets Helm adopt the Job and deploy
the API. Rehearse this adoption, replica restoration and interruption paths with the exact
chart and Helm version on a disposable cluster before use. CodeBuild records the phases.
Inspect the durable marker with

```sh
kubectl -n "$NS" get deployment relay-control -o json | jq '.metadata.annotations["agentrelay.com/control-cutover"] | fromjson?'
```

Helm gets the remaining budget less 20 seconds for rendering, status writes and cancellation.
With ten seconds left the client requests graceful termination, then forces termination at the
deadline if needed. The report `helm-<release>.txt` contains the wait budget, exit status or
interruption and a classified reason. Raw chart notes and Helm diagnostics may contain secrets
and are excluded. Use protected access to inspect Kubernetes events for unclassified failures.

### Interruption or deadline

Check CodeBuild directly even when GitHub is cancelled. A client timeout bounds forward work,
but Kubernetes Jobs and submitted changes may continue. A missing or stale heartbeat, deadline,
zero targets or failed probe requires immediate operator attention. Do not queue another run.

* **Draining** — Establish the build has stopped, check the marker UID and owner, unchanged
  revision and image, absence of the target Job and schema activity, and compatibility of synced
  secrets. Only after proving no migration can start may the approved operator restore the
  recorded replica count with a resource-version precondition.
* **Migrating, upgrading or uncertain** — Keep old writers fenced. Inspect Job status, database
  evidence, Helm history and live image. A failed Job may have committed changes. Use approved
  forward repair or a proven compatible digest. Never automatically roll back, reverse schema
  changes or restore over newer writes. If Helm history shows `pending-upgrade`, first confirm
  the original client and all competing builds have stopped. Preserve release metadata and
  reconcile the actual resources, migration result and compatible image with the release owner.
  Require an approved Helm recovery procedure before retrying. Do not delete release Secrets
  or roll back to an incompatible image to clear the lock.
* **Verification** — The workflow clears its marker only after the intended revision, image,
  ready replica, populated endpoints and HTTP 200 on all configured API routes. After manual
  recovery verify those same signals, healthy ALB targets, authenticated reads, messaging,
  agent join and callback correctness. Only then clear a residual marker with an ownership
  and resource-version check. Remove the one-use configuration in a reviewed follow-up.

This change enables no environment by default. Independent watchdogs, write fencing within
Control, customer notifications and authenticated external canaries remain operator and
application integration work.

When preparing a forward repair, compare the live Deployment with both the last
deployed revision and the failed revision. Helm 3 can preserve a field added by
a failed upgrade if neither the last deployed manifest nor the repair names it.
Explicitly set the intended readiness probe and verify the live pod template
and ready endpoints after recovery.
