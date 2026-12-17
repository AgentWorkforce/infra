#!/usr/bin/env bash
# 08  OPT-IN. Operator session erase (hard delete of sessions) on an EXISTING
#     install, in the stages of docs/operator-session-erase-upgrade.md. Off by
#     default; nothing here runs unless you ask for it.
#
#   bash 08-session-erase.sh --check             READ-ONLY. What is on, what is missing, what is
#                                                half-configured, and the next stage. Run this first,
#                                                and send its output when asking for help.
#   bash 08-session-erase.sh --print-s3-policy   READ-ONLY. The minimal IAM policy for the eraser's
#                                                S3 key (the AWS admin creates the user/key; this
#                                                script never creates IAM).
#   bash 08-session-erase.sh --print-iam-policy  READ-ONLY. Role mode (EKS Pod Identity): one JSON
#                                                document with the eraser role's permission and trust
#                                                policies, the statement the ingest role needs, and
#                                                the OpenSearch FGAC role + mapping (never applied here)
#   bash 08-session-erase.sh --stage fence       1 the permanent erase fence on the read API, the
#                                                  search consumer and the ingest edge (API and byte
#                                                  deletion stay off)
#   bash 08-session-erase.sh --stage bytes       2 byte + search deletion on the ingest edge, with the
#                                                  dedicated S3 key and search identity Secrets
#   bash 08-session-erase.sh --stage api         3 the ingest erase API and the Control handoff,
#                                                  together (creates the API Secret if missing)
#   bash 08-session-erase.sh --stage api-off     roll back 3 (fence and bytes stay on)
#   bash 08-session-erase.sh --stage bytes-off   roll back 2 (needs api-off first; the fence stays on)
#
# There is no fence-off: once an erase exists, removing the fence can bring
# erased bytes or search rows back. Roll back with api-off, then bytes-off.
#
# One stage per run. Each stage: read-only preflight (refuses on anything
# unmet), a render check of the chart with the deployed values + the new keys
# AND with VALUES + the new keys, a confirmation (ERASE_CONFIRM=yes skips the
# prompt), a private backup of the install Secrets and a record of the Helm
# revision and image digests, then ONE
#   helm upgrade --reuse-values -f <only the erase keys>
# at the deployed chart version, then verification in the documented order
# (read API, consumer, ingest, then Control). The same keys are written into
# VALUES (backup kept) so a later 03/06 run keeps them: a 03 rerun that dropped
# the fence after an erase would be the unsupported rollback above. VALUES gets
# every erase key that is on after the stage (the fence always), and a stage
# that is already on in every serving pod still writes any key VALUES lacks.
# Renders use the cluster's Kubernetes and API versions. STATE_DIR must be
# private (this user's, no group/other access, no symlinks) or a stage refuses.
#
# Secrets (names in env.sh; none of their values ever go in argv, env.sh,
# values, logs or evidence):
#   ERASE_API_SECRET   the API bearer (64 random hex characters, created by --stage api)
#   ERASE_S3_SECRET    the eraser's static S3 key: an existing Secret, or typed at a hidden
#                      prompt (or two lines on stdin with ERASE_S3_FROM_STDIN=1). Not used
#                      in role mode (below)
#   ERASE_PG_SECRET    Postgres search eraser URL (bulls96_session_erase_search)
#   ERASE_OPENSEARCH_SECRET  OpenSearch: a dedicated basic-auth user (FGAC internal user
#                      database). Not used in role mode.
# Role mode, for EKS Pod Identity installs (no static key, and an OpenSearch domain on IAM
# FGAC with no internal user database). Needs agent-relay chart 0.7.118+ and a
# sessions-pipeline image with the eraser role:
#   ERASE_AWS_ROLE_ARN the dedicated eraser IAM role. The ingest pod's own Pod Identity role
#                      (the writer) only assumes it; its session signs the eraser's S3 and
#                      (OpenSearch backend) SigV4 requests. The AWS admin creates it from
#                      --print-iam-policy; the OpenSearch admin maps it with
#                      ERASER_ROLE_ARN=... bash 02-opensearch-roles.sh. A release that
#                      already names a role keeps it.
#   ERASE_INGEST_ROLE_ARN  the ingest ServiceAccount's Pod Identity role, for the trust
#                      policy (default: read from the EKS Pod Identity association)
# Cluster access (namespace only): every action needs get/list on deployments, replicasets,
# pods, jobs, configmaps and secrets (Helm keeps its release in Secrets), and get on pods/log; --check needs create on
# pods/exec once the API is on. A stage also needs watch on deployments and pods, create/patch/delete
# on jobs and configmaps, create on secrets, and what helm upgrade of this chart needs.
# A pod counts only when its ReplicaSet and Deployment prove it current, and a stopped worker only when
# none of its pods is left: if deployments, replicasets or pods can't be listed, the stages refuse.
# If jobs can't be listed, or a Job carries the fence, the fence, bytes and api stages refuse too.
# With the fence-aware workers, the fence, bytes and api stages read the worker transition from the
# database in a read-only Job, as the HoopDb migration owner; --check never reads the database.
# Other knobs: ERASE_CONFIRM=yes (no prompt), ERASE_BUCKET_VERSIONED=yes (you confirmed
# versioning when this login can't read it), ERASE_ROLLOUT_TIMEOUT (default 10m).
source "$(dirname "$0")/lib.sh"
usage() { awk 'NR > 1 && /^source / { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; }

# Fence-aware workers (FAW): the one-time owner operation that selects the worker transition
# (the pipeline's supabase/operations/operator_erase_select_worker_transition.sql; the release's
# migrations install the function, 08 only calls it). Final: checked against relayhistory-pipeline
# c96fd08f (the reviewed cut-1 services build). Change them here and nowhere else.
WT_FUNCTION="operator_erase_select_worker_transition_v1"
WT_FUNCTION_ARGS="boolean, text, text"            # oidvectortypes(proargtypes): types only, no parameter names
WT_MIGRATIONS='["96bulls:0007_summary_erase_cutover.sql","upstream:20261208030000_operator_erase_unverified_receipts.sql"]'
WT_MODE_TABLE="sessions.operator_erase_install_mode"   # read-only: its mode column says if it is selected
WT_MODE_SELECTED="worker_transition"
WT_INGEST_ENV="SESSION_ERASE_WORKER_TRANSITION"   # the chart renders it =1 on the ingest edge
# 1: the inputs above are final (pipeline cut-1 review passed on c96fd08f). 0 makes the
# one-way select refuse.
WT_FINAL=1
# compatibleReceiptReaders (FAW fence) attests that relay-control and relay-web read the cut-1
# erasure receipts: relay-control containing #434 and relay-web containing #199. The proof is
# what the cluster runs: every relay-control and relay-webapp Deployment of this release has
# finished its rollout and runs only these image digests (the attested reviewed builds; a
# registry mirror keeps the digest). A local version string is not proof. Otherwise the fence
# asks (ERASE_RECEIPT_READERS_CONFIRMED=yes, or a typed yes at a terminal).
RECEIPT_READERS_RELAY_CONTROL_COMMIT="956c37ac"   # relay-control #434
RECEIPT_READERS_RELAY_WEB_COMMIT="a13b4c6b"       # relay-web #199
# relay-control 0.5.47 (956c37ac, run 48013495030), 0.5.48 (a5024a48, run 48249226667; 956c37ac
# is its ancestor) and 0.5.49-include-stale (0de8e2c, run 48621347226; a5024a48 is its ancestor).
# Space-separated.
RECEIPT_READERS_CONTROL_DIGESTS="sha256:64108eb700bf1bab429e14ad9326cca9000c273e54ad4ac6b26a6a9786f55dd2 sha256:da548a1be9b4b9116fa9a6a7ef191a1fdf1f1f122f8db925b5b5986b8ca45a03 sha256:a0d6e0f9fe18e0a51de80522a56c71e13727ffe67428742f86edea5fd32478da"
# relay-webapp a13b4c6b (run 48013534215), 5ba740e8 (run 48249230733) and 00d5db54 (run 48676183450);
# a13b4c6b is an ancestor of both
RECEIPT_READERS_WEBAPP_DIGESTS="sha256:6cc056f48caf7f9f4819bc06e2daef09bf99df90e02e6de0f5f6e48d56ccdd77 sha256:937afde4aad3a51c067f6d465cbcd26c14b3961dbe8f7596b5b2c06ba79e40b1 sha256:26a88b8645f481874bb93a6bed8d1f05d5713bfb1ee8e02a72d26711256f1996"

MODE=""; STAGE=""
while (( $# )); do
  case "$1" in
    --check) [[ -z "$MODE" ]] || die "one action per run"; MODE=check ;;
    --print-s3-policy) [[ -z "$MODE" ]] || die "one action per run"; MODE=policy ;;
    --print-iam-policy) [[ -z "$MODE" ]] || die "one action per run"; MODE=iam-policy ;;
    --stage) [[ -z "$MODE" ]] || die "one stage per run"; MODE=stage; STAGE="${2:-}"; [[ $# -lt 2 ]] || shift ;;
    --stage=*) [[ -z "$MODE" ]] || die "one stage per run"; MODE=stage; STAGE="${1#--stage=}" ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option $1 (try --help)" ;;
  esac
  shift
done
[[ -n "$MODE" ]] || { usage; exit 2; }
case "$STAGE" in
  ""|fence|bytes|api|api-off|bytes-off) ;;
  fence-off|off|all) die "no such stage: '$STAGE'. The fence is never removed by this recipe (an erase may exist; removing it can resurrect erased data). Roll back with --stage api-off, then --stage bytes-off" ;;
  *) die "unknown stage '$STAGE' (fence, bytes, api, api-off, bytes-off)" ;;
esac
[[ "$MODE" != stage || -n "$STAGE" ]] || die "--stage needs a name: fence, bytes, api, api-off or bytes-off"
need kubectl helm jq python3
for v in KUBE_CONTEXT NAMESPACE RELEASE; do placeholder "${!v:-}" && die "set $v in env.sh"; done
if [[ "$MODE" == stage ]]; then
  for v in VALUES HELM_CHART CHART_VERSION; do placeholder "${!v:-}" && die "set $v in env.sh"; done
  [[ -f "$VALUES" ]] || die "VALUES $VALUES not found"
fi
verify_vendor
: "${ERASE_API_SECRET:=session-erase-api}" "${ERASE_S3_SECRET:=session-erase-s3}"
: "${ERASE_PG_SECRET:=session-erase-search-runtime}" "${ERASE_OPENSEARCH_SECRET:=}"
: "${ERASE_AWS_ROLE_ARN:=}" "${ERASE_INGEST_ROLE_ARN:=}"
ROLE_ARN_RE='^arn:(aws|aws-us-gov|aws-cn):iam::[0-9]{12}:role/([!-~]+/)?[A-Za-z0-9_+=,.@-]{1,64}$'
for v in ERASE_AWS_ROLE_ARN ERASE_INGEST_ROLE_ARN; do
  [[ -z "${!v}" || "${!v}" =~ $ROLE_ARN_RE ]] || die "$v must be an IAM role ARN (arn:aws:iam::<account>:role/<name>)"
done
for v in ERASE_API_SECRET ERASE_S3_SECRET ERASE_PG_SECRET ERASE_OPENSEARCH_SECRET; do
  [[ -z "${!v}" || "${!v}" =~ ^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$ ]] || die "$v must be a Kubernetes Secret name"
done
mkdir -p "$EVID"
SP='.["sessions-pipeline"]'
RC='.["relay-control"]'

# --- What the cluster runs now (read-only) ---------------------------------
VALS_ALL="$(private_tmp)"; VALS_USER="$(private_tmp)"; DSUM="$(private_tmp)"; JSUM="$(private_tmp)"; SETTLE="$(private_tmp)"
REV=""; RSTATUS=""; RCHART=""
load_release() {
  local l err; l="$(private_tmp)"; err="$(private_tmp)"
  # helm history (not list -a: Helm 4 dropped -a) reads exactly this release's
  # latest revision, whatever its status, the same way on Helm 3 and 4.
  if ! read_json History "$l" "$err" helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" history "$RELEASE" --max 1 -o json; then
    grep -qi 'not found' "$err" && die "no Helm release $RELEASE in $NAMESPACE (this script only changes an existing install)"
    die "helm can't read release $RELEASE in $NAMESPACE ($(head -c 200 "$err"))"
  fi
  REV="$(jq -r '.[0].revision' "$l")"; RSTATUS="$(jq -r '.[0].status' "$l")"
  RCHART="$(jq -r '.[0].chart' "$l")"; RCHART="${RCHART##*-}"
  read_json Values "$VALS_ALL" "$err" helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" --all -o json \
    || die "helm get values --all failed ($(head -c 200 "$err"))"
  read_json UserValues "$VALS_USER" "$err" helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o json \
    || die "helm get values failed ($(head -c 200 "$err"))"
  # helm prints null for a release installed without values
  [[ "$(jq -r 'type' "$VALS_USER")" == object ]] || echo '{}' > "$VALS_USER"
  redact < "$VALS_USER" > "$EVID/values-user.json" || true
}
# One line of JSON per Deployment of THIS release (another install may share the
# namespace): role, replicas, whether its rollout finished, its pod labels and
# which erase settings its template carries.
REL_LABEL="app.kubernetes.io/instance=$RELEASE"
# The worker subchart labels its Deployments with its alias in the sessions-pipeline chart (worker);
# the chart's own name is accepted too.
WORKER_APP_RE='^(worker|sessions-pipeline-worker)$'
# ONE RULE for every gated role (read API, search consumer, ingest edge, relay-control, the legacy
# workers and the receipt readers), in two parts:
#   1 bind: one container of the pod template decides what a Deployment runs, the one with the literal
#     SERVICE=<service> (relay-control has no SERVICE: its container is named api). Its image, probe,
#     fence and settings are read from it alone, so a container beside it can neither supply a setting
#     it lacks nor get it refused. bind(service; names) gives {c: that container, why: [reasons it is
#     not clear]}; with a reason, nothing about it is trusted. Reasons carry names, never a value.
#   2 settle (SETTLE_JQ): a role runs what its template says only when every pod of it belongs to the
#     current revision of a live Deployment, by owner UID, and none is terminating.
BIND_JQ='
  def gated_services: ["session-brief", "bob-costas", "referee", "hoopdb-indexer", "coordination-advisor", "session-analysis",
    "session-read-api", "session-pipeline-consumer", "session-ingest"];
  # a literal setting: {v: value ("" when absent), why: null or the reason it is not one literal}
  def lit($c; $n): [$c.env[]? | select(.name == $n)] as $m
    | if ($m | length) == 0 then { v: "", why: null }
      elif ($m | length) > 1 then { v: "", why: "\($n) is set \($m | length) times" }
      elif $m[0].valueFrom != null then { v: "", why: "\($n) comes from valueFrom, not a literal" }
      elif (($m[0].value // "") | test("[$][(]")) then { v: "", why: "\($n) refers to another variable, not a literal" }
      else { v: ($m[0].value // ""), why: null } end;
  def bind($svc; $names):
    # everything that runs beside it: the containers and the native sidecars (init containers that restart)
    ([.containers[]?, (.initContainers[]? | select(.restartPolicy == "Always"))]) as $all
    | (if $svc == "relay-control" then [$all[] | select(.name == "api")]
       else [$all[] | select(lit(.; "SERVICE") | .why == null and .v == $svc)] end) as $hit
    | [$all[] | . as $o | lit($o; "SERVICE") | select(.why != null) | "container \($o.name): \(.why)"] as $unclear
    | if ($hit | length) == 0 then { c: {}, why: ([if $svc == "relay-control" then "no container is named api" else "no container has the literal SERVICE=\($svc)" end] + $unclear) }
      elif ($hit | length) > 1 then { c: {}, why: ["\($hit | length) containers run SERVICE=\($svc) (\($hit | map(.name) | join(", ")))"] }
      else $hit[0] as $w | { c: $w, why: ($unclear
        # another container that may serve or write too: a gated service, or the same image with no literal SERVICE
        + [$all[] | select(.name != $w.name) | . as $o | lit($o; "SERVICE") | select(.why == null)
           | .v as $v | select((gated_services | index($v)) != null or ($v == "" and $o.image == $w.image))
           | "container \($o.name) may run a second one (\(if $v == "" then "the same image, no SERVICE" else "SERVICE=\($v)" end))"]
        + (if (($w.envFrom // []) | length) > 0 then ["container \($w.name) uses envFrom, so its settings are not all literal"] else [] end)
        + [$names[] as $n | lit($w; $n).why | select(. != null) | "container \($w.name): \(.)"]) } end;
'
# The role of a Deployment or a pod, from its labels and (Deployment) name; the service its serving
# container runs, and the literal settings read from that container.
ROLE_JQ='
  def role_of($l; $n): ($l["app.kubernetes.io/component"] // "") as $c | ($l["app.kubernetes.io/name"] // "") as $a
    | if ($c == "read-api" or ($n | test("read-api$"))) then "reader"
      elif (($c | test("^(search-indexer(-v2)?|native-consumer)$")) or ($n | test("(search-indexer|native-consumer)$"))) then "consumer"
      elif ($c == "ingest-edge" or ($n | test("ingest-edge$"))) then "ingest"
      elif ($a == "relay-control" or ($n | test("(^|-)relay-control$"))) then "control"
      elif ($a == "relay-webapp" or ($n | test("(^|-)relay-webapp$"))) then "webapp"
      elif ($c == "alleyoop-ingest" or ($a | test($wapp))) then "legacy"
      else "" end;
  def service_of($role; $comp):
    { reader: "session-read-api", consumer: "session-pipeline-consumer", ingest: "session-ingest", control: "relay-control" }[$role]
    // (if $role != "legacy" then ""
        else ({"session-brief": "session-brief", "bob-costas": "bob-costas", "session-summary-worker": "bob-costas",
               "referee": "referee", "session-status-worker": "referee"}[$comp] // "") end);
  def settings_of($svc):
    if $svc == "relay-control" then ["SESSION_ERASE_API_URL"] else
    ["SESSION_ERASE_FENCE_ENFORCED"]
    + (if $svc == "session-brief" or $svc == "session-ingest" then ["LOCKER_BUCKET", "LOCKER_ENDPOINT", "LOCKER_REGION", "LOCKER_PROVIDER"] else [] end)
    + (if $svc == "session-ingest" then ["INGEST_KEY_ROOT", "SESSION_ERASE_WORKER_TRANSITION", "SESSION_ERASE_API_ENABLED", "SESSION_ERASE_BYTES_ENABLED",
         "SESSION_ERASE_S3_AUTH", "SESSION_ERASE_OPENSEARCH_AUTH", "SESSION_ERASE_AWS_ROLE_ARN"] else [] end)
    + (if $svc == "session-brief" then ["PIPELINE_KEY_PREFIX", "PIPELINE_ORG_FROM_PREFIX", "SESSION_BRIEF_CANONICAL_INPUT",
         "SESSION_BRIEF_SWEEP_SECONDS", "SESSION_BRIEF_WORKSPACE_IDS", "WORKER_HEALTH_PORT"] else [] end) end;
'
# Part 2 of the rule. Input: the pod list; $ds the Deployment summary, $dl and $rl the Deployments and
# ReplicaSets as listed. Output: {error, items: [{role, kind, rolling, pod, text}], pods: {Deployment: [pod]}}.
# A pod is good only by proof: controller ReplicaSet (by UID) of the Deployment (by UID), at the
# Deployment's current revision, and not terminating. kind says what is wrong otherwise:
#   terminating  it may still serve or write, and no Deployment or ReplicaSet counts it
#   old          an older revision, or its Deployment is set to 0 replicas
#   orphan       no live Deployment of its role owns it (deleted, replaced, or created by hand)
#   ended        Failed or Succeeded, without proof that its containers stopped
#   zero, short  a scale-down not observed yet; fewer pods listed than the Deployment asks for
# rolling marks what the rollout of a running Deployment replaces by itself.
# Job pods (bootstrap, migrations) are no gated role, and a Failed or Succeeded pod whose containers
# are all reported terminated is gone: neither counts.
SETTLE_JQ='
  def items_of: if (.items | type) == "array" then .items else error("no items") end;
  def controller: [.metadata.ownerReferences[]? | select(.controller == true)] | first // {};
  def revision: .metadata.annotations["deployment.kubernetes.io/revision"] // "";
  def ended: (.status.phase == "Failed" or .status.phase == "Succeeded")
    and ([.status.containerStatuses[]?, .status.initContainerStatuses[]?] as $cs
      | (.spec.containers | length) as $n | $n > 0 and (.status.containerStatuses | length) >= $n and all($cs[]; .state.terminated != null));
  ($ds[0] | map({ key: .name, value: . }) | from_entries) as $sum
  | ($dl[0] | items_of | map({ key: .metadata.uid, value: . }) | from_entries) as $deps
  | ($rl[0] | items_of | map({ key: .metadata.uid, value: . }) | from_entries) as $sets
  | [ items_of[] | . as $p | (.metadata.labels // {}) as $l | controller as $o
      | select($o.kind != "Job")
      | (if $o.kind == "ReplicaSet" then $sets[$o.uid // ""] else null end) as $rs
      | (($rs // {}) | controller) as $ro
      | (if $rs != null and $ro.kind == "Deployment" then $deps[$ro.uid // ""] else null end) as $d
      | (if $d == null then null else $sum[$d.metadata.name] end) as $s
      # its role: by label, owner, the selector of a gated Deployment, or name
      | ([ role_of($l; ""), ($s.role // ""),
           ($deps[] | select((.spec.selector.matchLabels // {}) as $m | ($m | length) > 0 and all($m | to_entries[]; $l[.key] == .value)) | $sum[.metadata.name].role),
           role_of({}; .metadata.name | sub("-[a-z0-9]+-[a-z0-9]+$"; "")) ] | map(select(. != "" and . != null)) | first // "") as $role
      | select($role != "")
      | { role: $role, pod: .metadata.name, dep: ($d.metadata.name // ""), phase: (.status.phase // "phase unknown"),
          what: ($l["app.kubernetes.io/component"] // $role), live: ($s != null and $s.role == $role and $s.replicas > 0) }
      | if $p.metadata.deletionTimestamp != null then .kind = "terminating"
        elif ($p | ended) then empty
        elif .phase == "Failed" or .phase == "Succeeded" then .kind = "ended" | .why = "its containers are not reported as stopped"
        elif $o.kind == null then .kind = "orphan" | .why = "nothing owns it"
        elif $rs == null then .kind = "orphan" | .why = "its \($o.kind) \($o.name // "?") is not a listed ReplicaSet"
        elif $d == null then .kind = "orphan" | .why = "its ReplicaSet belongs to no listed Deployment"
        elif $s.role != $role then .kind = "orphan" | .why = "its Deployment \(.dep) is not a \($role) Deployment"
        elif $s.replicas == 0 then .kind = "old" | .why = "its Deployment \(.dep) is set to 0 replicas"
        elif ($d | revision) == "" or ($rs | revision) != ($d | revision) then .kind = "old" | .why = "not the current revision of \(.dep)"
        else .kind = "" end ] as $pods
  | { error: "",
      pods: ([$pods[] | select(.kind == "")] | group_by(.dep) | map({ key: .[0].dep, value: map(.pod) }) | from_entries),
      items: ([ $ds[0][] | select(.role != "") | . as $s | ([$pods[] | select(.kind == "" and .dep == $s.name)] | length) as $n
          | if .replicas == 0 then (select(.stopped | not) | { role, kind: "zero", rolling: false, pod: "", text: "\(.name) is set to 0 replicas but its scale-down is not observed yet" })
            else (select($n < .replicas) | { role, kind: "short", rolling: true, pod: "", text: "\(.name) asks for \(.replicas) replica(s) but \($n) pod(s) of its current revision are listed" }) end ]
        + [ $pods[] | select(.kind != "") | { role, kind, pod, rolling: (.live and (.kind == "terminating" or .kind == "old")),
            text: "pod \(.pod) (\(.what), \(if .kind == "terminating" then "terminating" else .phase end))\(if .why then ": " + .why else "" end)" } ]) }
'
load_live() {
  local raw err deps sets; raw="$(private_tmp)"; err="$(private_tmp)"; deps="$(private_tmp)"; sets="$(private_tmp)"
  read_json List "$raw" "$err" k get deploy -l "$REL_LABEL" -o json || die "can't list Deployments in $NAMESPACE ($(head -c 200 "$err"))"
  cp "$raw" "$deps"
  jq "$BIND_JQ$ROLE_JQ"'[.items[] | . as $d
      | ($d.metadata.labels // {}) as $l
      | ($l["app.kubernetes.io/component"] // "") as $c | $d.metadata.name as $n
      | { name: $n, component: $c, app: ($l["app.kubernetes.io/name"] // ""),
          replicas: ($d.spec.replicas // 1), ready: ($d.status.readyReplicas // 0),
          updated: ($d.status.updatedReplicas // 0), available: ($d.status.availableReplicas // 0),
          # scaled to zero as the controller observed it, not only as asked for
          stopped: (($d.spec.replicas // 1) == 0 and (($d.status.observedGeneration // 0) >= ($d.metadata.generation // 0))
                    and (([$d.status.replicas, $d.status.updatedReplicas, $d.status.readyReplicas, $d.status.availableReplicas] | map(. // 0) | max) == 0)),
          # finished rollout, as kubectl rollout status decides it: the controller saw
          # this template, and every pod is on it and available (no old pod still serves)
          rolled: ((($d.status.observedGeneration // 0) >= ($d.metadata.generation // 0))
                   and (($d.status.updatedReplicas // 0) == ($d.spec.replicas // 1))
                   and (($d.status.replicas // 0) == ($d.status.updatedReplicas // 0))
                   and (($d.status.availableReplicas // 0) == ($d.status.updatedReplicas // 0))),
          podLabels: ($d.spec.template.metadata.labels // {}),
          role: role_of($l; $n),
          # receipt readers: every image the pods run (init containers included)
          rr: (role_of($l; $n) | if . == "control" or . == "webapp" then . else "" end),
          images: [$d.spec.template.spec.initContainers[]?.image, $d.spec.template.spec.containers[]?.image] }
      # Every gate setting comes from the one bound container. No secret value: only literal settings
      # and Secret names.
      | service_of(.role; $c) as $svc
      | (if $svc == "" then { c: {}, why: [] } else ($d.spec.template.spec | bind($svc; settings_of($svc))) end) as $b | $b.c as $w
      | def set($n): if ($b.why | length) > 0 then "" else lit($w; $n).v end;
        def ref($n): if ($b.why | length) > 0 then "" else ([$w.env[]? | select(.name == $n)] | if length == 1 then (.[0].valueFrom.secretKeyRef.name // "") else "" end) end;
        # for "off": set on any container at all (or possibly, through envFrom on the serving one)
        def anywhere($n): (($w.envFrom // []) | length) > 0
          or any(($d.spec.template.spec.containers[]?, $d.spec.template.spec.initContainers[]?) | .env[]?; .name == $n and ((.value // "") != "" or .valueFrom != null));
        . + { fence: set("SESSION_ERASE_FENCE_ENFORCED"), api: set("SESSION_ERASE_API_ENABLED"), bytes: set("SESSION_ERASE_BYTES_ENABLED"),
              apiUrl: set("SESSION_ERASE_API_URL"), transition: set("SESSION_ERASE_WORKER_TRANSITION"),
              s3Auth: set("SESSION_ERASE_S3_AUTH"), osAuth: set("SESSION_ERASE_OPENSEARCH_AUTH"), roleArn: set("SESSION_ERASE_AWS_ROLE_ARN"),
              apiSecret: ref("SESSION_ERASE_API_SECRET"), s3Secret: ref("SESSION_ERASE_S3_ACCESS_KEY_ID"),
              pgSecret: ref("SESSION_ERASE_SEARCH_POSTGRES_URL"), osSecret: ref("SESSION_ERASE_OPENSEARCH_USERNAME"),
              any: { api: anywhere("SESSION_ERASE_API_ENABLED"), bytes: anywhere("SESSION_ERASE_BYTES_ENABLED"), apiUrl: anywhere("SESSION_ERASE_API_URL") } }
      | if .transition == "" then del(.transition) else . end
      | if $svc == "" then . else
          . + { run: ({ why: $b.why, container: ($w.name // ""), image: (if ($b.why | length) > 0 then "" else ($w.image // "") end) }
            + (if $svc == "session-brief" or $svc == "session-ingest" then {
                bucket: set("LOCKER_BUCKET"), endpoint: set("LOCKER_ENDPOINT"), region: set("LOCKER_REGION"), provider: set("LOCKER_PROVIDER") } else {} end)
            + (if $svc == "session-ingest" then { root: set("INGEST_KEY_ROOT") } else {} end)
            + (if $svc == "session-brief" then {
                prefix: set("PIPELINE_KEY_PREFIX"), orgPrefix: set("PIPELINE_ORG_FROM_PREFIX"), canonical: set("SESSION_BRIEF_CANONICAL_INPUT"),
                sweep: set("SESSION_BRIEF_SWEEP_SECONDS"), workspaces: set("SESSION_BRIEF_WORKSPACE_IDS"),
                push: ([$w.env[]? | select(.name == "SESSION_BRIEF_MAX_DELAY_SECONDS" or .name == "SESSION_BRIEF_IDLE_SECONDS")] | length > 0),
                firstSummary: ([$w.env[]? | select(.name | startswith("SESSION_BRIEF_FIRST_SUMMARY_"))] | length > 0),
                modelKey: ref("OPENAI_API_KEY"),
                # /readyz on the port this container serves its health on (a named port is its own)
                probed: (($w.readinessProbe.httpGet // {}) as $p | set("WORKER_HEALTH_PORT") as $hp
                  | ($p.port | tostring) as $pp
                  | $p.path == "/readyz" and (($p.host // "") == "") and $hp != ""
                    and ($pp == $hp or [$w.ports[]? | select(.name == $pp) | .containerPort | tostring] == [$hp])) } else {} end)) } end]' \
    --arg wapp "$WORKER_APP_RE" "$raw" > "$DSUM" || die "can't read the Deployment list"
  # Jobs that carry the fence, or may: set on any container or init container, literal or not, or an
  # envFrom that could bring it (its names are not in the Job). "(...)" means the list proves nothing.
  if ! read_json List "$raw" "$err" k get jobs -l "$REL_LABEL" -o json; then
    if [[ -s "$err" ]] && grep -q 'not one complete JSON' "$err"; then echo '["(the Job list could not be read: it is not one complete List document)"]' > "$JSUM"
    else echo '["(the Jobs could not be listed)"]' > "$JSUM"; fi
  elif ! jq '[.items[] | .metadata.name as $n | (.spec.template.spec | if type == "object" and (.containers | type) == "array" then . else error("no pod template") end)
      | [.containers[], (.initContainers // [])[]] as $all
      | [$all[].env[]? | select(.name == "SESSION_ERASE_FENCE_ENFORCED")] as $set
      | if any($set[]; .valueFrom == null) then $n
        elif ($set | length) > 0 then "\($n) [from valueFrom, so its value is unknown]"
        elif any($all[]; ((.envFrom // []) | length) > 0) then "\($n) [uses envFrom, so it may carry it]"
        else empty end]' "$raw" > "$JSUM" 2>/dev/null; then echo '["(the Job list could not be read)"]' > "$JSUM"; fi
  cp "$DSUM" "$EVID/deployments.json"
  settle_live "$deps" "$sets" "$raw" "$err"
}
# One OK/NO line for the fence, bytes and api stages, from the live Job list: no Job may carry the
# fence, and a list that can't be read proves nothing. The chart render can't show a Job already there.
jobs_line() {
  local n; n="$(jq -r 'join(" ")' "$JSUM" 2>/dev/null)" || n="(the Job list could not be read)"
  case "$n" in
    "") echo "OK no Job of release $RELEASE carries the fence (live list)" ;;
    "("*) echo "NO can't tell if a Job carries SESSION_ERASE_FENCE_ENFORCED: ${n//[()]/} :: this login needs get and list on jobs in namespace $NAMESPACE; then rerun" ;;
    *) echo "NO Jobs carry SESSION_ERASE_FENCE_ENFORCED, or may carry it (bootstrap/migration Jobs must not): $n :: let them finish, remove the setting from whatever creates them and delete the finished Jobs (kubectl -n $NAMESPACE delete job <name>), then rerun" ;;
  esac
}
# Part 2 of the rule, from three lists. Any of them unreadable is an error, and an error settles nothing.
settle_live() { # deployments-file replicasets-file pods-file err-file
  local e=""
  if ! read_json List "$2" "$4" k get replicasets -l "$REL_LABEL" -o json; then e="the ReplicaSets of the release could not be listed ($(head -c 200 "$4" | tr '\n' ' '))"
  elif ! read_json List "$3" "$4" k get pods -l "$REL_LABEL" -o json; then e="the pods of the release could not be listed ($(head -c 200 "$4" | tr '\n' ' '))"
  elif ! jq --slurpfile ds "$DSUM" --slurpfile dl "$1" --slurpfile rl "$2" --arg wapp "$WORKER_APP_RE" "$ROLE_JQ$SETTLE_JQ" "$3" > "$SETTLE" 2>/dev/null \
    || ! jq -e '.items | type == "array"' "$SETTLE" >/dev/null 2>&1; then e="the Deployment, ReplicaSet and pod lists could not be read together"; fi
  [[ -z "$e" ]] || jq -n --arg e "$e" '{ error: $e, items: [], pods: {} }' > "$SETTLE"
  cp "$SETTLE" "$EVID/pods-not-settled.json"
}
# unsettled ROLE... : what keeps these roles from running only their current rollout, "; " separated;
# nothing when all is proven. ROLE? leaves out what the rollout of a running Deployment replaces by
# itself (its older and terminating pods): the preflight of a stage that rolls that role and then waits.
WANTED_JQ='def wanted: ($want | split(" ")) as $w | [.items[] | . as $i
  | select(($w | index($i.role)) != null or (($w | index($i.role + "?")) != null and ($i.rolling | not)))];'
unsettled() {
  jq -r --arg want "$*" "$WANTED_JQ"'if .error != "" then .error + ", so a current pod cannot be told from an old, orphaned or draining one"
    else [wanted[].text] | join("; ") end' "$SETTLE" 2>/dev/null || echo "the pods of the release could not be read"
}
settled_line() { # ROLE... : one OK or NO line with what to do
  local l pods fix; l="$(unsettled "$@")"
  if [[ -z "$l" ]]; then echo "OK only pods of the current rollout run ($(sed 's/?//g' <<<"$*"))"; return 0; fi
  if [[ "$(jq -r .error "$SETTLE" 2>/dev/null)" != "" ]]; then fix="this login needs list on deployments, replicasets and pods in $NAMESPACE, then rerun"
  else
    fix="a terminating pod goes by itself: wait, then rerun (kubectl -n $NAMESPACE get pods -l $REL_LABEL). If it stays, its node may be lost: confirm that, then delete the pod with --force"
    pods="$(jq -r --arg want "$*" "$WANTED_JQ"'[wanted[] | select(.pod != "" and .kind != "terminating") | .pod] | join(" ")' "$SETTLE")"
    [[ -z "$pods" ]] || fix="$fix. A pod that is not terminating never leaves by itself unless a rollout is still running: check that nothing needs it, then kubectl -n $NAMESPACE delete pod $pods"
  fi
  echo "NO not only the current rollout runs: $l :: $fix"
}
# the pods proven to be a Deployment's current ones
current_pods() { jq -r --arg d "$1" '(.pods[$d] // []) | join(" ")' "$SETTLE" 2>/dev/null; }
v()  { jq -r "$1" "$VALS_ALL"; }               # computed value (chart defaults included)
vt() { [[ "$(jq -r "($1) == true" "$VALS_ALL")" == true ]]; }
live() { jq -r "$1" "$DSUM"; }                 # query the Deployment summary
role_names() { live "[.[] | select(.role == \"$1\") | .name] | join(\" \")"; }
# every Deployment of a role carries setting $2 = "1" (and at least one exists)
role_all() { [[ "$(live "[.[] | select(.role == \"$1\")] | (length > 0 and all(.$2 == \"1\"))")" == true ]]; }
# no container of the role sets $2 at all
role_none() { [[ "$(live "[.[] | select(.role == \"$1\" and .any.$2)] | length")" == 0 ]]; }
# The role exists, every Deployment of it finished its rollout, and only that rollout's pods are left.
role_rolled() { [[ "$(live "[.[] | select(.role == \"$1\")] | (length > 0 and all(.rolled))")" == true && -z "$(unsettled "$1")" ]]; }
# Deployments of these roles whose serving container is not clear (its settings then read as absent)
role_unclear() { live "(\"$*\" | split(\" \")) as \$w | [.[] | . as \$i | select((\$w | index(\$i.role)) != null and ((.run.why // []) | length) > 0) | \"\\(.name): \\(.run.why | join(\", \"))\"] | join(\"; \")"; }
# one value of setting $2 on every Deployment of role $1 ("" when absent or when they differ)
role_value() { live "[.[] | select(.role == \"$1\") | .$2] | unique | if length == 1 then .[0] else \"\" end"; }
role_unrolled() { live "[.[] | select(.role == \"$1\" and (.rolled | not)) | \"\\(.name) (updated \\(.updated)/\\(.replicas), available \\(.available))\"] | join(\", \")"; }
# Fence-aware workers (FAW): the ACTIVE bob-costas and referee Deployments (chart names
# session-summary-worker and session-status-worker). Their chart renders SESSION_ERASE_FENCE_ENFORCED=1
# (components.<name>.eraseFence.enforced), so the fence counts on them as on the readers.
FW_SEL='select(.role == "legacy" and .replicas > 0 and (.component | test("^(referee|bob-costas|session-status-worker|session-summary-worker)$")))'
fw_names() { live "[.[] | $FW_SEL | .name] | join(\" \")"; }
fw_fenced() { [[ "$(live "[.[] | $FW_SEL] | all(.fence == \"1\" and .rolled)")" == true ]]; }
# active ones whose worker container is not clear (their fence then reads as absent)
fw_unclear() { live "[.[] | $FW_SEL | select((.run.why | length) > 0) | \"\\(.name): \\(.run.why | join(\", \"))\"] | join(\"; \")"; }
fw_unfenced() { live "[.[] | $FW_SEL | select(.fence != \"1\") | .name] | join(\" \")"; }
fw_unrolled() { live "[.[] | $FW_SEL | select(.rolled | not) | \"\\(.name) (updated \\(.updated)/\\(.replicas), available \\(.available))\"] | join(\", \")"; }

# The native session-brief (AI titles and summaries) beside the erase. It is never assumed: an
# active one passes only when brief_missing finds nothing, that is when the LIVE Deployment meets
# every condition the chart sets (_operator-session-erase.tpl fencedBrief, _env.tpl
# validateEraseFence) and is ready. Otherwise it stays a legacy worker that must be at zero.
BRIEF_SEL='select(.role == "legacy" and .replicas > 0 and .component == "session-brief")'
brief_names() { live "[.[] | $BRIEF_SEL | .name] | join(\" \")"; }
# What is missing, "; " separated; nothing when every condition holds. Read-only (DSUM + values).
brief_missing() {
  jq -r --slurpfile vals "$VALS_ALL" '
    ($vals[0] // {}) as $v | ($v.global.operatorSessionErase // {}) as $g
    | (($v["sessions-pipeline"].worker.components // {})["session-brief"] // {}) as $entry
    | [.[] | '"$BRIEF_SEL"'] as $briefs | [.[] | select(.role == "ingest" and .replicas > 0)] as $ingest
    | ($ingest | map(.run.image) | unique | join(", ")) as $ii
    # compared only when both sides are clear
    | ([$ingest[].run.why[]] | length == 0) as $clear
    | [ (if $entry.eraseFence.enforced == true then empty else "sessions-pipeline.worker.components.session-brief.eraseFence.enforced is not true in the release" end),
        (if ($briefs | length) == 0 then "no session-brief Deployment is running, so its fence cannot be verified" else empty end),
        (if ($ingest | length) == 0 then "no ingest edge Deployment is running to compare its image with" else empty end),
        ($ingest[] | select((.run.why | length) > 0) | "the settings of the ingest edge \(.name) are not clear: \(.run.why | join(", "))"),
        ($briefs[] | select((.run.why | length) > 0) | "the worker container of \(.name) is not clear: \(.run.why | join(", "))"),
        ($briefs[] | select((.run.why | length) == 0) | .name as $n | .run as $r | $r.image as $img
          | (if .fence == "1" then empty else "\($n) does not carry SESSION_ERASE_FENCE_ENFORCED=1" end),
            (if ($img | test("^[^@ ]+@sha256:[0-9a-f]{64}$")) then
               (if ($clear | not) or $img == $ii then empty else "\($n) runs \($img) but the ingest edge runs \($ii | if . == "" then "nothing" else . end)" end),
               (if (($g.fenceCapableBriefDigests // []) | index($img)) != null then empty
                else "\($img) is not in global.operatorSessionErase.fenceCapableBriefDigests (fenceCapableWorkerDigests does not cover session-brief)" end)
             else "\($n) is not pinned to one image digest (\(if $img == "" then "no image" else $img end))" end),
            (if $r.probed then empty
             else "\($n) has no readiness probe on /readyz, so ready does not prove the fence" end),
            (if .rolled and .ready >= .replicas then empty else "\($n) is not ready (ready \(.ready)/\(.replicas), updated \(.updated)/\(.replicas), available \(.available))" end),
            (if $r.provider == "" or $r.provider == "s3" then empty else "\($n) runs on Locker provider \($r.provider), not s3" end),
            (("bucket", "endpoint", "region") as $f | if ($clear | not) or all($ingest[]; .run[$f] == $r[$f]) then empty else "\($n) Locker \($f) differs from the ingest edge" end),
            (if $r.bucket == "" then "\($n) has no LOCKER_BUCKET" else empty end),
            (if $r.prefix != "" and (($clear | not) or all($ingest[]; .run.root == $r.prefix)) then empty else "\($n) key prefix (nativeBrief.keyPrefix) differs from ingestEdge.keyRoot" end),
            (if $r.canonical == "true" and $r.orgPrefix == "true" and $r.workspaces != "" and (($r.sweep | tonumber? // 0) > 0) then empty
             else "\($n) is not the canonical-input sweep worker (nativeBrief.enabled: canonical input, org-prefix keys, a workspace list and a sweep above 0)" end),
            (if $r.push then "\($n) has push on (nativeBrief.push.enabled must be false)" else empty end),
            (if $r.firstSummary then "\($n) has the first-summary lane on (nativeBrief.firstSummary.enabled must be false)" else empty end),
            (if $r.modelKey == "" then "\($n) does not read OPENAI_API_KEY from a Secret" else empty end)) ]
    | join("; ")' "$DSUM" 2>/dev/null || echo "the live session-brief state could not be read"
}
# "NO ..." with exactly what is missing, for an active session-brief that does not qualify.
brief_refusal() {
  echo "NO session-brief is not verified to run beside the erase. Missing: $1 :: set sessions-pipeline.worker.components.session-brief.replicas: 0, or fix every item above and let the worker become ready, then rerun (docs/operator-session-erase-upgrade.md)"
}

# Effective settings from the computed values.
# The OpenSearch placeholders values-eks-rds-native.yaml ships (tests/session-erase.sh checks them).
OS_PROFILE_URL="https://search.placeholder.company"; OS_PROFILE_REGION="us-west-2"
derive() {
  FENCE=0; vt '.global.operatorSessionErase.fenceEnforced' && FENCE=1
  # Fence-aware workers: bob-costas and referee images qualified in fenceCapableWorkerDigests run
  # beside the erase (worker.components.<name>.eraseFence.enforced; the chart checks the digest).
  # ERASE_FENCE_AWARE_WORKERS=1 (update.sh sets it) asks the fence stage to turn that on.
  FAW=0; [[ "${ERASE_FENCE_AWARE_WORKERS:-}" == 1 || "$(v "[($SP.worker.components // {}) | to_entries[] | select(.value.eraseFence.enforced == true)] | length")" -gt 0 ]] && FAW=1
  BYTES=0; vt "$SP.operatorSessionErase.bytes.enabled" && BYTES=1
  API=0; vt "$SP.operatorSessionErase.api.enabled" && API=1
  HANDOFF=0; vt "$RC.sessionErasureApi.enabled" && HANDOFF=1
  NATIVE=0; vt "$SP.nativeConsumer.enabled" && NATIVE=1
  INDEXER=0; vt "$SP.searchIndexer.enabled" && INDEXER=1
  if (( NATIVE )); then BACKEND=postgres; else BACKEND="$(v "$SP.searchIndexer.search.backend // \"opensearch\"")"; fi
  PROVIDER="$(v "$SP.ingestEdge.locker.provider // \"s3\"")"
  # A site: block names the bucket and region once (the chart fills the component values and
  # refuses a contradiction), and the computed subchart default region would be wrong: site first.
  BUCKET="$(v "[.site.sessionsBucket, $SP.ingestEdge.locker.bucket] | map(select(. != null and . != \"\")) | first // \"\"")"
  LREGION="$(v "[.site.region, $SP.ingestEdge.locker.region] | map(select(. != null and . != \"\")) | first // \"\"")"
  KEYROOT="$(v "$SP.ingestEdge.keyRoot // \"96bulls\"")"
  API_KEY="$(v "$SP.operatorSessionErase.api.secretKey // \"SESSION_ERASE_API_SECRET\"")"
  S3_ID_KEY="$(v "$SP.operatorSessionErase.bytes.s3Credentials.accessKeyIdKey // \"SESSION_ERASE_S3_ACCESS_KEY_ID\"")"
  S3_SK_KEY="$(v "$SP.operatorSessionErase.bytes.s3Credentials.secretAccessKeyKey // \"SESSION_ERASE_S3_SECRET_ACCESS_KEY\"")"
  PG_KEY="$(v "$SP.operatorSessionErase.bytes.postgresSearch.urlKey // \"SESSION_ERASE_SEARCH_POSTGRES_URL\"")"
  OS_USER_KEY="$(v "$SP.operatorSessionErase.bytes.opensearch.usernameKey // \"SESSION_ERASE_OPENSEARCH_USERNAME\"")"
  OS_PASS_KEY="$(v "$SP.operatorSessionErase.bytes.opensearch.passwordKey // \"SESSION_ERASE_OPENSEARCH_PASSWORD\"")"
  local svc; svc="$(v "$SP.ingestEdge.fullnameOverride // \"\"")"; [[ -n "$svc" ]] || svc="$RELEASE-ingest-edge"
  API_URL="http://$svc.$NAMESPACE.svc.cluster.local"
  # The Secret names the release already uses win over env.sh (never two names for one thing).
  local n
  n="$(v "$SP.operatorSessionErase.api.existingSecret // \"\"")"; [[ -z "$n" ]] || ERASE_API_SECRET="$n"
  n="$(v "$SP.operatorSessionErase.bytes.s3Credentials.existingSecret // \"\"")"; [[ -z "$n" ]] || ERASE_S3_SECRET="$n"
  n="$(v "$SP.operatorSessionErase.bytes.postgresSearch.existingSecret // \"\"")"; [[ -z "$n" ]] || ERASE_PG_SECRET="$n"
  n="$(v "$SP.operatorSessionErase.bytes.opensearch.existingSecret // \"\"")"; [[ -z "$n" ]] || ERASE_OPENSEARCH_SECRET="$n"
  # Role mode: the release's role and its two modes win over env.sh, like the Secret names, and
  # each store keeps the mode the release has (the chart allows S3 by role with OpenSearch basic
  # auth, and the reverse). ERASE_AWS_ROLE_ARN opts a release with no role into both (S3 by role,
  # OpenSearch by SigV4). Byte deletion already on with no role stays as it is: switching is
  # bytes-off, then bytes (ROLE_SWITCH).
  ROLE_ARN="$(v "$SP.operatorSessionErase.bytes.aws.roleArn // \"\"")"; ROLE_SWITCH=0; S3_ROLE=0; OS_SIGV4=0; REL_ROLE=0
  if [[ -n "$ROLE_ARN" ]]; then
    REL_ROLE=1
    [[ "$(v "$SP.operatorSessionErase.bytes.s3Credentials.mode // \"secret\"")" == role ]] && S3_ROLE=1
    [[ "$BACKEND" == opensearch && "$(v "$SP.operatorSessionErase.bytes.opensearch.auth // \"basic\"")" == sigv4 ]] && OS_SIGV4=1
  elif [[ -n "$ERASE_AWS_ROLE_ARN" ]]; then
    if (( BYTES )); then ROLE_SWITCH=1; else
      ROLE_ARN="$ERASE_AWS_ROLE_ARN"; S3_ROLE=1; [[ "$BACKEND" == opensearch ]] && OS_SIGV4=1
    fi
  fi
  # the eraser role is in use when either store signs with it
  ROLE=0; (( S3_ROLE || OS_SIGV4 )) && ROLE=1
  INGEST_CRED_MODE="$(v "$SP.ingestEdge.locker.credentials.mode // \"secret\"")"
  INGEST_SA="$(v "$SP.ingestEdge.serviceAccountName // \"\"")"
  LENDPOINT="$(v "$SP.ingestEdge.locker.endpoint // \"\"")"
  OS_PREFIX="$(v "$SP.searchIndexer.search.opensearch.indexPrefix // \"relayhistory\"")"; [[ -n "$OS_PREFIX" ]] || OS_PREFIX=relayhistory
  # The signing region as the chart renders it (agent-relay.site.unset): with site.opensearchUrl set,
  # site.region replaces a component region that is empty, or that is still the shipped profile
  # placeholder (values-eks-rds-native.yaml) while its URL is empty or the placeholder too. A real
  # component region, or the placeholder region beside a real URL, stays.
  OS_REGION="$(v "($SP.searchIndexer.search.opensearch // {}) as \$o
    | ((\$o.url // \"\") | sub(\"/\$\"; \"\")) as \$u | (\$o.region // \"\") as \$r
    | if ((.site.opensearchUrl // \"\") != \"\") and ((.site.region // \"\") != \"\")
         and ((\$r == \"\") or (\$r == \"$OS_PROFILE_REGION\" and (\$u == \"\" or \$u == \"$OS_PROFILE_URL\")))
      then .site.region else \$r end")"
}

# --- Secrets: names and key lengths only, never values -------------------------
# secret_keys NAME: prints "key length" lines. 0 = read, 1 = NotFound, 2 = other error.
secret_keys() {
  local err; err="$(private_tmp)"
  if k get secret "$1" -o 'go-template={{range $k, $v := .data}}{{$k}} {{len $v}}{{"\n"}}{{end}}' 2>"$err"; then return 0; fi
  grep -q NotFound "$err" && return 1
  return 2
}
# secret_state NAME KEY...: present | missing | incomplete | unreadable
secret_state() {
  local name="$1" out rc key; shift
  set +e; out="$(secret_keys "$name")"; rc=$?; set -e
  case $rc in 1) echo missing; return ;; 2) echo unreadable; return ;; esac
  for key in "$@"; do
    awk -v k="$key" '$1 == k && $2 > 0 { f = 1 } END { exit !f }' <<<"$out" || { echo incomplete; return; }
  done
  echo present
}
# The API bearer must be 32+ characters with no whitespace (the runtime refuses others).
# Its bytes only pass through private 0600 files, never argv or the terminal.
api_secret_ok() {
  local raw dec n; raw="$(private_tmp)"; dec="$(private_tmp)"
  k get secret "$ERASE_API_SECRET" -o "go-template={{index .data \"$API_KEY\"}}" > "$raw" 2>/dev/null || return 1
  { base64 -d < "$raw" > "$dec" || base64 -D < "$raw" > "$dec"; } 2>/dev/null || { : > "$raw"; return 1; }
  : > "$raw"; n="$(wc -c < "$dec" | tr -d ' ')"
  # every byte, not lines: grep would not see a trailing newline
  if (( n < 32 )) || [[ "$(LC_ALL=C tr -d '[:space:]' < "$dec" | wc -c | tr -d ' ')" != "$n" ]]; then : > "$dec"; return 1; fi
  : > "$dec"; return 0
}
# The access key ID in the S3 eraser Secret, judged like the prompt judges a typed
# one: long-lived | temporary (ASIA..., no session token to go with it) | invalid.
# The ID only passes through private 0600 files, never argv or the terminal.
s3_key_kind() {
  local raw dec; raw="$(private_tmp)"; dec="$(private_tmp)"
  k get secret "$ERASE_S3_SECRET" -o "go-template={{index .data \"$S3_ID_KEY\"}}" > "$raw" 2>/dev/null || { echo invalid; return; }
  { base64 -d < "$raw" > "$dec" || base64 -D < "$raw" > "$dec"; } 2>/dev/null || { : > "$raw"; echo invalid; return; }
  : > "$raw"
  if LC_ALL=C grep -q '^ASIA' "$dec"; then echo temporary
  elif [[ "$(LC_ALL=C grep -c '' "$dec")" -le 1 ]] && LC_ALL=C grep -qE '^[A-Z0-9]{16,128}$' "$dec"; then echo long-lived
  else echo invalid; fi
  : > "$dec"
}

# --- AWS facts (read-only, best effort) ----------------------------------------------
FGAC=unknown; INTERNAL_DB=unknown
opensearch_facts() {
  [[ "$BACKEND" == opensearch ]] || return 0
  command -v aws >/dev/null || return 0
  placeholder "${OPENSEARCH_DOMAIN:-}" && return 0
  local d
  d="$(aws opensearch describe-domain --region "$AWS_REGION" --domain-name "$OPENSEARCH_DOMAIN" --output json 2>/dev/null)" || return 0
  FGAC="$(jq -r '.DomainStatus.AdvancedSecurityOptions.Enabled // false' <<<"$d")"
  INTERNAL_DB="$(jq -r '.DomainStatus.AdvancedSecurityOptions.InternalUserDatabaseEnabled // false' <<<"$d")"
}
VERSIONING=unknown
bucket_versioning() {
  [[ -n "$BUCKET" ]] && command -v aws >/dev/null || return 0
  local s
  s="$(aws s3api get-bucket-versioning --bucket "$BUCKET" --output json 2>/dev/null)" || return 0
  # A bucket that was never versioned answers with no body at all.
  if [[ -z "${s//[[:space:]]/}" ]]; then VERSIONING=Disabled; else VERSIONING="$(jq -r '.Status // "Disabled"' <<<"$s")"; fi
}
# FAW only: the Locker bucket settings the fence-aware erase relies on. Read-only (s3api with this
# login); an answer this login can't get is UNKNOWN (reported, not counted), never a pass or a FAIL.
# [skip-versioning]: bytes_prereqs checks versioning itself.
faw_bucket_prereqs() {
  local b="$BUCKET" out err code
  [[ -n "$b" ]] || { echo "NO no Locker bucket in the release :: set sessions-pipeline.ingestEdge.locker.bucket (or site.sessionsBucket)"; return 0; }
  if [[ "${1:-}" != skip-versioning ]]; then
    case "$VERSIONING" in
      Enabled) echo "OK Locker bucket $b versioning Enabled" ;;
      unknown) echo "UNKNOWN can't read versioning of bucket $b with this login (s3:GetBucketVersioning) :: confirm with the AWS admin that it is Enabled" ;;
      *) echo "NO Locker bucket $b versioning is $VERSIONING :: the AWS admin enables it: aws s3api put-bucket-versioning --bucket $b --versioning-configuration Status=Enabled" ;;
    esac
  fi
  err="$(private_tmp)"
  if out="$(aws s3api get-bucket-encryption --bucket "$b" --output json 2>"$err")"; then
    [[ -n "${out//[[:space:]]/}" ]] || out='{}'
    local algs; algs="$(jq -r '[.ServerSideEncryptionConfiguration.Rules[]?.ApplyServerSideEncryptionByDefault.SSEAlgorithm // empty] | unique | join(" ")' <<<"$out" 2>/dev/null || echo "unreadable")"
    if [[ "$algs" == unreadable ]]; then echo "UNKNOWN the default encryption of bucket $b could not be parsed :: confirm with the AWS admin it is none or SSE-S3 (AES256), never aws:kms"
    elif [[ "$algs" == *aws:kms* ]]; then echo "NO Locker bucket $b default encryption is $algs :: the fence-aware erase supports none or SSE-S3 only; the AWS admin sets SSE-S3: aws s3api put-bucket-encryption --bucket $b --server-side-encryption-configuration '{\"Rules\":[{\"ApplyServerSideEncryptionByDefault\":{\"SSEAlgorithm\":\"AES256\"}}]}'"
    elif [[ -z "$algs" || "$algs" == AES256 ]]; then echo "OK Locker bucket $b default encryption ${algs:-none}${algs:+ (SSE-S3)}"
    else echo "NO Locker bucket $b default encryption is $algs :: the fence-aware erase supports none or SSE-S3 (AES256) only"; fi
  else
    code="$(grep -oE '[A-Za-z]+(Error|Exception|Denied|NotFound|Configuration)[A-Za-z]*' "$err" | head -n1 || true)"   # none: UNKNOWN, the checks go on
    if [[ "$code" == ServerSideEncryptionConfigurationNotFound* ]]; then echo "OK Locker bucket $b default encryption none"
    else echo "UNKNOWN can't read default encryption of bucket $b with this login (${code:-error}; s3:GetEncryptionConfiguration) :: confirm with the AWS admin it is none or SSE-S3 (AES256), never aws:kms"; fi
  fi
  if out="$(aws s3api get-bucket-lifecycle-configuration --bucket "$b" --output json 2>"$err")"; then
    [[ -n "${out//[[:space:]]/}" ]] || out='{}'
    # rules in force whose prefix overlaps the key root (no prefix = the whole bucket)
    local hits; hits="$(jq -r --arg k "$KEYROOT/" '
      [.Rules[]? | select(.Status == "Enabled")
       | (.Filter.Prefix // .Filter.And.Prefix // .Prefix // "") as $p
       | select(($k | startswith($p)) or ($p | startswith($k)))
       | { id: (.ID // "<no ID>"),
           why: [ (if ((.Expiration // {}) | del(.ExpiredObjectDeleteMarker) | length) > 0 then "Expiration" else empty end),
                  (if .Expiration.ExpiredObjectDeleteMarker == true then "ExpiredObjectDeleteMarker" else empty end),
                  (if .NoncurrentVersionExpiration != null then "NoncurrentVersionExpiration" else empty end) ] }
       | select(.why | length > 0) | "\(.id) (\(.why | join(", ")))"]
      | join("; ")' <<<"$out" 2>/dev/null || echo "unreadable answer")"
    if [[ "$hits" == "unreadable answer" ]]; then echo "UNKNOWN the lifecycle rules of bucket $b could not be parsed :: confirm with the AWS admin that no rule under $KEYROOT/ has Expiration, NoncurrentVersionExpiration or ExpiredObjectDeleteMarker"
    elif [[ -z "$hits" ]]; then echo "OK no lifecycle rule expires objects or versions under $KEYROOT/ in bucket $b"
    else echo "NO lifecycle rules on bucket $b expire objects or versions under $KEYROOT/: $hits :: the AWS admin removes Expiration, NoncurrentVersionExpiration and ExpiredObjectDeleteMarker from those rules, or scopes them outside $KEYROOT/ (aws s3api put-bucket-lifecycle-configuration)"; fi
  else
    code="$(grep -oE '[A-Za-z]+(Error|Exception|Denied|NotFound|Configuration)[A-Za-z]*' "$err" | head -n1 || true)"   # none: UNKNOWN, the checks go on
    if [[ "$code" == NoSuchLifecycleConfiguration* ]]; then echo "OK no lifecycle rule on bucket $b"
    else echo "UNKNOWN can't read the lifecycle rules of bucket $b with this login (${code:-error}; s3:GetLifecycleConfiguration) :: confirm with the AWS admin that no rule under $KEYROOT/ has Expiration, NoncurrentVersionExpiration or ExpiredObjectDeleteMarker"; fi
  fi
}
# --- FAW worker transition (WT_* at the top) --------------------------------------------
# The install id update.sh tags the eraser role with, and its hash (state scoped per install).
WT_INSTALL="${EKS_CLUSTER:-${KUBE_CONTEXT:-}}/${NAMESPACE:-}/${RELEASE:-}"
sha256_hex() { python3 -I -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }
WT_HASH="$(printf '%s|%s|%s' "${KUBE_CONTEXT:-}" "${NAMESPACE:-}" "${RELEASE:-}" | sha256_hex | cut -c1-8)"
WT_DIR="${STATE_DIR:-}/session-erase/worker-transition-$WT_HASH"
WT_DONE="$WT_DIR/selected"; WT_PENDING="$WT_DIR/pending"
WT_DIGEST=""; WT_ROLE=""
# The facts the operation attests ($1 = true), checked against the live cluster. OK/NO lines;
# sets WT_DIGEST (the one services image) and WT_ROLE (the eraser role ARN as configured).
worker_transition_prereqs() {
  local raw imgs bad_img want n owner key
  load_live   # fresh: this runs after the rollout
  raw="$(private_tmp)"
  # the ingest edge and every ACTIVE fence-aware worker (bob-costas, referee, session-brief), each as
  # its one bound container runs it: name, image, rollout, env
  jq -c "[.[] | select(.role == \"ingest\"), ($FW_SEL | .role = \"worker\"), ($BRIEF_SEL | .role = \"worker\")
      | { name, role, image: .run.image, why: .run.why, rolled, env: (.transition // \"\") }]" "$DSUM" > "$raw.s" 2>/dev/null || { echo "NO can't read the Deployment list :: rerun"; return 0; }
  [[ "$(jq '[.[] | select(.role == "ingest")] | length' "$raw.s")" -gt 0 ]] || echo "NO no ingest edge Deployment found :: the attestation covers the ingest edge; check the release"
  n="$(jq -r '[.[] | select(.rolled | not) | .name] | join(" ")' "$raw.s")"
  [[ -z "$n" ]] && echo "OK every ingest edge and fence-aware worker rollout has finished" \
    || echo "NO rollout not finished: $n :: wait for it (kubectl -n $NAMESPACE rollout status deploy/<name>), then rerun --stage fence"
  imgs="$(jq -r '[.[] | .image] | unique | join(" ")' "$raw.s")"
  want="$(v '(.global.operatorSessionErase.fenceCapableWorkerDigests // []) | join(" ")')"
  bad_img="$(jq -r '[.[] | select(.image | test("^[^@ ]+@sha256:[0-9a-f]{64}$") | not) | "\(.name) (\(.image))"] | join(", ")' "$raw.s")"
  n="$(jq -r '[.[] | select((.why | length) > 0) | "\(.name): \(.why | join(", "))"] | join("; ")' "$raw.s")"
  if [[ -n "$n" ]]; then echo "NO the container to attest is not clear: $n :: deploy the release's own templates (one worker container with literal settings), then rerun --stage fence"
  elif [[ -n "$bad_img" ]]; then echo "NO not pinned by digest (<repository>@sha256:<64 hex>): $bad_img :: deploy the release's services image by digest"
  elif [[ "$imgs" == *" "* ]]; then echo "NO the ingest edge and the fence-aware workers run different images: $(jq -r '[.[] | "\(.name)=\(.image)"] | join(", ")' "$raw.s") :: they must all run one services image (ingestEdge.image and worker.image, the same digest)"
  elif [[ -z "$imgs" ]]; then echo "NO no image read from the Deployments :: check the release"
  elif ! tr ' ' '\n' <<<"$want" | grep -qxF "$imgs"; then echo "NO the services image $imgs is not in global.operatorSessionErase.fenceCapableWorkerDigests (${want:-empty}) :: upgrade to the release that qualifies it"
  else WT_DIGEST="$imgs"; echo "OK the ingest edge and every active fence-aware worker run $imgs (listed in fenceCapableWorkerDigests)"; fi
  n="$(jq -r --arg one 1 '[.[] | select(.role == "ingest" and .env != $one) | .name] | join(" ")' "$raw.s")"
  [[ -z "$n" ]] && echo "OK the ingest edge carries $WT_INGEST_ENV=1" \
    || echo "NO $n lacks $WT_INGEST_ENV=1 :: the fence-aware fence keys (global.operatorSessionErase.workerTransition.enabled) are not deployed; rerun --stage fence once they are"
  settled_line reader consumer ingest legacy
  # an active session-brief has more conditions than the shared image (its own digest list)
  if [[ -n "$(brief_names)" ]]; then
    n="$(brief_missing)"; [[ -z "$n" ]] && echo "OK session-brief ($(brief_names)) is fenced, qualified and ready" || brief_refusal "$n"
  fi
  # Migrations: no cheap read of the applied migration list here (96bulls and upstream keep their
  # own ledgers). The function exists only once the release's migrations ran: the Job checks pg_proc.
  owner=""; key=""; read -r owner key <<<"$(migration_owner_ref)"
  WT_SECRET="$owner"; WT_KEY="$key"
  # TLS to RDS verified (PGSSLMODE=verify-full against the rds-ca ConfigMap), as 03b's owner Jobs do
  k get cm rds-ca >/dev/null 2>&1 && echo "OK ConfigMap rds-ca present (the owner connection verifies the RDS certificate)" \
    || echo "NO ConfigMap rds-ca missing :: 03-install.sh writes it; the owner connection verifies TLS to RDS (verify-full) and never falls back to plaintext"
  if [[ -z "$owner" || -z "$key" ]]; then echo "NO $MIGRATION_OWNER_UNKNOWN, then rerun --stage fence"
  elif [[ "$(secret_state "$owner" "$key")" == present ]]; then echo "OK HoopDb migration owner URL in Secret $owner ($key)"
  else echo "NO no HoopDb migration owner URL in Secret $owner ($key) :: recreate it with the release's rds-setup.sh (legacy-admin layout: the short-lived hoopdb-admin-jobs Secret), then rerun --stage fence"; fi
  [[ -n "$ROLE_ARN" ]] || ROLE_ARN="$ERASE_AWS_ROLE_ARN"
  if [[ -n "$ROLE_ARN" ]]; then WT_ROLE="$ROLE_ARN"; echo "OK eraser role $ROLE_ARN (its SHA-256 is attested)"
  else echo "NO no eraser role ARN :: set ERASE_AWS_ROLE_ARN (the eraser role) in env.sh"; fi
}
WT_SECRET=""; WT_KEY=""
# One psql Job IN the cluster as the HoopDb migration owner (its URL stays in the Secret).
# step read: "FUNC <schema>|missing", "MODE selected|none|unknown". step select: "SELECTED <out>".
# Prints the Job's lines and DONE only when it completed.
# Job and ConfigMap names carry the install hash and a per-run id: two releases (or two runs) in one
# namespace never delete, or read the logs of, each other's Job.
worker_transition_job() { # read|select [record-sha role-sha]
  local name img
  name="kit-erase-wt-$1-$WT_HASH-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
  img="${PSQL_IMAGE:-ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3}"
  local script; script="$(private_tmp)"
  cat > "$script" <<'SH'
set -u
command -v why >/dev/null && command -v ans >/dev/null || { echo "ERROR the Job script is incomplete (psql_why_into did not run): nothing was looked up"; echo DONE; exit 0; }
q() { psql "$OWNER_URL" -X -A -t -v ON_ERROR_STOP=1 -v VERBOSITY=verbose "$@"; }
# one row whatever it finds, so no answer is never read as "not installed"
fn="$(q -c "SELECT format('FOUND %s %s', count(*), min(n.nspname::text)) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE p.proname = '$WT_FUNCTION' AND oidvectortypes(p.proargtypes) = '$WT_FUNCTION_ARGS'" 2>&1)" || { echo "ERROR $(why "$fn")"; echo DONE; exit 0; }
fn="$(ans "$fn")"
case "$fn" in
  "FOUND 0 ") echo "FUNC missing"; echo DONE; exit 0 ;;
  "FOUND 1 "?*) fn="${fn#FOUND 1 }"; echo "FUNC $fn" ;;
  "FOUND "[1-9]*) echo "ERROR $WT_FUNCTION is in more than one schema"; echo DONE; exit 0 ;;
  *) echo "ERROR the lookup of $WT_FUNCTION gave no usable answer"; echo DONE; exit 0 ;;
esac
if [ "$WT_STEP" = read ]; then
  m="$(q -c "SELECT CASE WHEN to_regclass('$WT_MODE_TABLE') IS NULL THEN 'unknown' WHEN EXISTS (SELECT 1 FROM $WT_MODE_TABLE WHERE mode = '$WT_MODE_SELECTED') THEN 'selected' ELSE 'none' END" 2>/dev/null)" || m=unknown
  echo "MODE ${m:-unknown}"
else
  # its own READ COMMITTED transaction; the function refuses once any receipt exists (one-way)
  r="$(q -v rec="$WT_RECORD_SHA" -v role="$WT_ROLE_SHA" <<SQL 2>&1
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT "$fn"."$WT_FUNCTION"(true, :'rec', :'role');
COMMIT;
SQL
)" || { echo "ERROR $(why "$r")"; echo DONE; exit 0; }
  echo "SELECTED $(ans "$r" | tr '\n' ' ' | head -c 160)"
fi
echo DONE
SH
  psql_why_into "$script"
  k create cm "$name" --from-file=wt.sh="$script" >/dev/null || { echo "ERROR can't create the ConfigMap $name"; return 0; }
  jq -n --arg n "$name" --arg img "$img" --arg step "$1" --arg rec "${2:-}" --arg role "${3:-}" --arg s "$WT_SECRET" --arg key "$WT_KEY" \
     --arg fn "$WT_FUNCTION" --arg args "$WT_FUNCTION_ARGS" --arg tbl "$WT_MODE_TABLE" --arg sel "$WT_MODE_SELECTED" '
   { apiVersion: "batch/v1", kind: "Job", metadata: { name: $n },
     spec: { backoffLimit: 0, ttlSecondsAfterFinished: 300, template: { spec: {
       restartPolicy: "Never", automountServiceAccountToken: false,
       securityContext: { runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: { type: "RuntimeDefault" } },
       volumes: [ { name: "s", configMap: { name: $n } }, { name: "ca", configMap: { name: "rds-ca" } } ],
       containers: [ { name: "psql", image: $img, command: ["bash", "/s/wt.sh"],
         env: ((if $step == "read" then [ { name: "PGOPTIONS", value: "-c default_transaction_read_only=on" } ] else [] end) + [ { name: "WT_STEP", value: $step }, { name: "WT_RECORD_SHA", value: $rec }, { name: "WT_ROLE_SHA", value: $role },
           { name: "WT_FUNCTION", value: $fn }, { name: "WT_FUNCTION_ARGS", value: $args },
           { name: "WT_MODE_TABLE", value: $tbl }, { name: "WT_MODE_SELECTED", value: $sel },
           { name: "PGSSLMODE", value: "verify-full" }, { name: "PGSSLROOTCERT", value: "/ca/ca.crt" }, { name: "PGCONNECT_TIMEOUT", value: "15" },
           { name: "OWNER_URL", valueFrom: { secretKeyRef: { name: $s, key: $key } } } ]),
         securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
         volumeMounts: [ { name: "s", mountPath: "/s" }, { name: "ca", mountPath: "/ca", readOnly: true } ] } ] } } } }' \
    | k apply -f - >/dev/null || { echo "ERROR can't create the Job $name"; k delete cm "$name" --ignore-not-found >/dev/null 2>&1; return 0; }
  local s="" _
  for _ in $(seq "${DBCHECK_WAIT_LOOPS:-60}"); do
    s="$(k get job "$name" -o jsonpath='{.status.succeeded}{"/"}{.status.failed}' 2>/dev/null || true)"
    [[ "$s" == 1/* || "$s" == */1 ]] && break; sleep "${DBCHECK_POLL:-3}"
  done
  local out; out="$(k logs "job/$name" 2>/dev/null || true)"
  if [[ "$s" == 1/* ]] && grep -qx DONE <<<"$out"; then grep -E '^(FUNC|MODE|SELECTED|ERROR) ' <<<"$out" || true; echo DONE
  else grep -E '^(FUNC|MODE|SELECTED|ERROR) ' <<<"$out" || true; echo "ERROR the Job $name did not complete (status '$s'; kubectl -n $NAMESPACE logs job/$name)"; fi
  k delete job "$name" --ignore-not-found --wait=false >/dev/null 2>&1; k delete cm "$name" --ignore-not-found >/dev/null 2>&1
}
# migration_owner_ref: "<Secret> <key>" of the HoopDb migration owner URL, as the release's
# migrate Job reads it; empty when that can't be settled from helm get values --all (callers
# then report it with the explicit-settings fix, never guess). Two cases, matching the charts:
#   - databaseGuard.repair on, with the layout it fills (components.sessionsPipeline, the bundled
#     hoopdb off, worker.migrations enabled): _db-repair.tpl dbRepair.layout fills an empty
#     worker.migrations.hoopdb at render time (Secret: worker.hoopdb.existingSecret, then
#     worker.existingSecret, then agent-relay-secrets; key: HOOPDB_MIGRATION_URL). helm get values
#     --all keeps the empty stored values, so the same fill is applied here.
#   - otherwise sessions-pipeline-worker's hoopdbUrlEnv (migrate=true): Secret
#     migrations.hoopdb.existingSecret, then hoopdb.existingSecret, then existingSecret; key
#     migrations.hoopdb.key, then hoopdb.key, then secretKeys.hoopdbUrl (default HOOPDB_URL).
# Explicit values are kept as they are in both cases.
# shellcheck disable=SC2016  # jq variables
MIGRATION_OWNER_JQ='def nz: map(select(type == "string" and . != "")) | first;
  .["sessions-pipeline"] as $sp | ($sp.worker // {}) as $w | ($w.migrations // {}) as $m |
  ((.databaseGuard.repair.enabled == true) and (.components.sessionsPipeline != false)
    and ($sp.hoopdb.enabled == false) and ($m.enabled != false)) as $repair |
  ([$m.hoopdb.existingSecret, $w.hoopdb.existingSecret, $w.existingSecret] | nz) as $s |
  if $repair then ($s // "agent-relay-secrets") + " " + ([$m.hoopdb.key] | nz // "HOOPDB_MIGRATION_URL")
  else ([$m.hoopdb.key, $w.hoopdb.key, $w.secretKeys.hoopdbUrl] | nz) as $k |
    if $s and $k then $s + " " + $k else "" end
  end'
migration_owner_ref() { v "$MIGRATION_OWNER_JQ"; }
MIGRATION_OWNER_UNKNOWN="can't tell from the release's values which Secret and key hold the HoopDb migration owner URL (sessions-pipeline.worker.migrations.hoopdb, worker.hoopdb and worker.existingSecret are empty, and databaseGuard.repair does not fill them) :: set sessions-pipeline.worker.migrations.hoopdb.existingSecret and .key explicitly (examples/aws/values.yaml: agent-relay-secrets / HOOPDB_MIGRATION_URL), helm upgrade"
# One OK/NO line: does the database this release uses NOW show the transition selected? Read in one
# read-only Job as the HoopDb migration owner. $WT_DONE is only this machine's record of an earlier
# run: a database restore makes it wrong, and another machine has none. So it is never the proof.
# "STALE" in front of the NO text: the database answered, and nothing is selected.
worker_transition_proof() {
  local out mode owner="" key="" again="rerun --stage $STAGE"
  read -r owner key <<<"$(migration_owner_ref)"
  if [[ -z "$owner" || -z "$key" ]]; then echo "NO $MIGRATION_OWNER_UNKNOWN, so the worker transition can't be read; then $again"; return 0; fi
  if ! k get cm rds-ca >/dev/null 2>&1; then
    echo "NO ConfigMap rds-ca missing, so the worker transition can't be read :: 03-install.sh writes it; the read verifies TLS to RDS (verify-full) and never falls back to plaintext"; return 0; fi
  if [[ "$(secret_state "$owner" "$key")" != present ]]; then
    echo "NO no HoopDb migration owner URL in Secret $owner ($key), so the worker transition can't be read :: recreate it with the release's rds-setup.sh (legacy-admin layout: the short-lived hoopdb-admin-jobs Secret), then $again"; return 0; fi
  WT_SECRET="$owner"; WT_KEY="$key"
  out="$(worker_transition_job read)"; mode="$(sed -n 's/^MODE //p' <<<"$out" | head -n1)"
  if grep -q '^ERROR ' <<<"$out" || ! grep -qx DONE <<<"$out"; then
    echo "NO can't read the worker transition from the database ($(grep '^ERROR ' <<<"$out" | head -n1 | cut -c7-)) :: $again once HoopDb answers; it only reads"
  elif grep -qx 'FUNC missing' <<<"$out"; then
    echo "NO the database does not have $WT_FUNCTION: the release's migrations have not run in it (or it was restored from before them) :: finish the upgrade (its migrate Job), then run --stage fence"
  elif [[ "$mode" == selected ]]; then echo "OK worker transition selected (read from the database now: $WT_MODE_TABLE)"
  elif [[ "$mode" == none ]]; then
    local old=""; [[ ! -f "$WT_DONE" ]] || old="; this machine's record of an earlier selection ($WT_DONE) is stale, as after a database restore"
    echo "NO STALE the worker transition is not selected in the database ($WT_MODE_TABLE)$old :: run --stage fence (it selects it once the fence-aware fence is live), then --stage bytes and --stage api"
  else echo "NO can't tell from the database if the worker transition is selected ($WT_MODE_TABLE: ${mode:-no answer}) :: nothing goes on without that proof; send this output to Agent Relay support"; fi
}
# bytes and api with the fence-aware workers: nothing goes on, "already on" included, without the proof.
worker_transition_required() {
  (( FAW )) || return 0
  local f; f="$(private_tmp)"; worker_transition_proof | sed 's/^NO STALE /NO /' > "$f"; report bad < "$f"
  (( FAILS == 0 )) || die "stage $STAGE refused: the database does not prove the worker transition (above); nothing changed"
}
# Select the worker transition: once per install, before the first erase (the fence stage, after
# its rollout: only then does the ingest edge carry SESSION_ERASE_WORKER_TRANSITION=1, so that is
# the earliest point where every attested fact holds; no erase is possible before bytes and api).
worker_transition_select() {
  log "Worker transition (fence-aware workers; one-time owner operation)"
  if [[ -f "$WT_DONE" ]]; then   # an earlier run recorded it: ask the database, the record alone skips nothing
    local pf; pf="$(private_tmp)"; worker_transition_proof > "$pf"
    if grep -q '^OK ' "$pf"; then
      report bad < "$pf"; ok "worker transition already selected for this install ($WT_DONE: $(head -n1 "$WT_DONE")); not run again"; return 0
    elif grep -q '^NO STALE ' "$pf"; then
      mv -f "$WT_DONE" "$WT_DONE.stale-$RUN_TS-$$" || die "could not set the stale record $WT_DONE aside"
      warn "$WT_DONE says selected, but the database shows nothing selected ($WT_MODE_TABLE), as after a database restore: the record is set aside ($WT_DONE.stale-$RUN_TS-$$), and every check below applies again"
    else report bad < "$pf"; die "the worker transition can't be verified (above): nothing selected, the fence stays on"; fi
  fi
  mkdir -p "$WT_DIR"; chmod 700 "$STATE_DIR/session-erase" "$WT_DIR"
  local req out fnline mode rec rsha osha at
  req="$(private_tmp)"; worker_transition_prereqs > "$req"; report bad < "$req"
  (( FAILS == 0 )) || die "the worker transition is not selected: $FAILS unmet requirement(s) above (the fence stays on). Fix them, then rerun --stage fence"
  out="$(worker_transition_job read)"
  grep -q '^ERROR ' <<<"$out" && die "can't read the HoopDb state as the migration owner: $(grep '^ERROR ' <<<"$out" | head -n1 | cut -c7-); nothing selected. Rerun --stage fence"
  fnline="$(sed -n 's/^FUNC //p' <<<"$out")"; mode="$(sed -n 's/^MODE //p' <<<"$out")"
  [[ "$fnline" != missing && -n "$fnline" ]] || die "the release's migrations have not run: $WT_FUNCTION($WT_FUNCTION_ARGS) is not in pg_proc. Finish the upgrade (its migrate Job), then rerun --stage fence; nothing selected"
  ok "$fnline.$WT_FUNCTION($WT_FUNCTION_ARGS) is installed (the release's migrations ran)"
  if [[ "$mode" == selected ]]; then
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "found selected in $WT_MODE_TABLE" > "$WT_DONE"; rm -f "$WT_PENDING"
    ok "the database already shows the worker transition selected ($WT_MODE_TABLE); not run again"; return 0
  fi
  [[ ! -f "$WT_PENDING" ]] || die "an earlier run started the worker transition and its outcome is unknown ($WT_PENDING), and the database does not show it ($WT_MODE_TABLE: ${mode:-unknown}). It is one-way: never re-run blindly. Ask Agent Relay support to check, then remove $WT_PENDING to retry"
  [[ "$mode" == none ]] || die "can't tell from the database if the worker transition is selected ($WT_MODE_TABLE: ${mode:-no answer}). It is one-way: nothing selected, the fence stays on. Send this output to Agent Relay support"
  (( WT_FINAL )) || die "worker-transition inputs are provisional; awaiting pipeline review (WT_FINAL=0 in this script: the release that finalizes $WT_FUNCTION sets it to 1). Nothing selected; the fence stays on"
  # the attestation record: canonical JSON, no trailing newline; $2 is the SHA-256 of these bytes
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; rec="$WT_DIR/attestation-$RUN_TS.json"
  jq -cnj --arg i "$WT_INSTALL" --arg d "sha256:${WT_DIGEST##*@sha256:}" --argjson m "$WT_MIGRATIONS" --arg at "$at" \
    '{install: $i, servicesDigest: $d, migrations: $m, workerTransitionEnv: true, at: $at}' > "$rec" || die "could not write $rec"
  chmod 600 "$rec"; cp "$rec" "$EVID/worker-transition-attestation.json"
  rsha="$(sha256_hex < "$rec")"; osha="$(printf '%s' "$WT_ROLE" | sha256_hex)"
  info "attestation record: $rec (SHA-256 $rsha); eraser role SHA-256 $osha"
  confirm "Select the worker transition for this install? One-way: $WT_FUNCTION(true, <record>, <role>) as the HoopDb migration owner, before the first erase"
  printf '%s %s %s\n' "$at" "$rsha" "$osha" > "$WT_PENDING"
  out="$(worker_transition_job select "$rsha" "$osha")"
  if grep -q '^SELECTED ' <<<"$out" && grep -qx DONE <<<"$out"; then
    printf '%s %s %s %s\n' "$at" "$rsha" "$osha" "$WT_DIGEST" > "$WT_DONE"; rm -f "$WT_PENDING"
    ok "worker transition SELECTED ($(sed -n 's/^SELECTED //p' <<<"$out" | head -n1)); recorded in $WT_DONE"
  elif grep -q '^ERROR ' <<<"$out" && grep -qx DONE <<<"$out"; then
    # The call reported an error. Read the mode again before forgetting the attempt (a commit
    # can land even when the client sees an error): selected is done, none clears, unknown keeps.
    local why; why="$(grep '^ERROR ' <<<"$out" | head -n1 | cut -c7-)"
    mode="$(worker_transition_job read | sed -n 's/^MODE //p' | head -n1)"
    case "$mode" in
      selected)
        printf '%s %s %s %s\n' "$at" "$rsha" "$osha" "$WT_DIGEST" > "$WT_DONE"; rm -f "$WT_PENDING"
        ok "worker transition SELECTED (the call reported '$why', but $WT_MODE_TABLE shows it selected); recorded in $WT_DONE" ;;
      none)
        rm -f "$WT_PENDING"   # rolled back: nothing selected
        die "$WT_FUNCTION refused: $why. $WT_MODE_TABLE shows nothing selected; the fence stays on" ;;
      *)
        die "$WT_FUNCTION reported '$why' and $WT_MODE_TABLE can't be read now (${mode:-no answer}): the outcome is unknown, so $WT_PENDING stays. Rerun --stage fence: it reads $WT_MODE_TABLE first and never re-runs blindly" ;;
    esac
  else
    die "the worker transition Job did not finish ($(grep '^ERROR ' <<<"$out" | head -n1 | cut -c7-)): its outcome is unknown, so $WT_PENDING stays. Rerun --stage fence: it reads $WT_MODE_TABLE first and never re-runs blindly"
  fi
}
# --- Erase database blockers (read-only) -------------------------------------------------
# The session-erase runtime (sessions.ingest_operator_runtime_begin) refuses a delete with
# RH013, which the API returns as 503 unsupported_storage, while any of these holds. The API
# stage checks them first, in one read-only psql Job as the HoopDb migration owner (its URL
# stays in the Secret), so it never reports success while every delete would fail.
#   DIGEST_ROLE login|nologin|absent  bulls96_digest_narrative can log in
#   BRIEF_LIVE <n>|absent             live rows of sessions.session_brief_document_control
#   NARRATIVES <n>|absent             rows of sessions.daily_digest_narratives
#   COLLISIONS <n>|absent             session ids under more than one harness in one workspace
# ERASE_ACCEPT_SOURCE_COLLISIONS=yes: only those sessions are refused; enable the API for the rest.
: "${ERASE_ACCEPT_SOURCE_COLLISIONS:=}"
erase_db_job() { # owner-secret key
  local name img script s="" _ out uid
  name="kit-erase-db-$WT_HASH-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
  img="${PSQL_IMAGE:-ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3}"
  script="$(private_tmp)"
  cat > "$script" <<'DBSH'
set -u
command -v why >/dev/null && command -v ans >/dev/null || { echo "ERROR the Job script is incomplete (psql_why_into did not run): nothing was looked up"; echo DONE; exit 0; }
q() { # sql: its answer, or psql's output and 1
  if a="$(psql "$OWNER_URL" -X -A -t -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -c "$1" 2>&1)"; then ans "$a"; return 0; fi
  printf '%s' "$a"; return 1
}
fail() { echo "ERROR $(why "$1")"; echo DONE; exit 0; }
odd() { echo "ERROR the lookup of $1 gave no usable answer"; echo DONE; exit 0; }   # never read as "absent"
r="$(q "SELECT coalesce((SELECT CASE WHEN rolcanlogin THEN 'login' ELSE 'nologin' END FROM pg_catalog.pg_roles WHERE rolname = 'bulls96_digest_narrative'), 'absent')")" || fail "$r"
case "$r" in login|nologin|absent) echo "DIGEST_ROLE $r" ;; *) odd DIGEST_ROLE ;; esac
count() { # label relation sql (the sql runs only when the relation exists)
  e="$(q "SELECT to_regclass('$2') IS NOT NULL")" || fail "$e"
  case "$e" in t) ;; f) echo "$1 absent"; return 0 ;; *) odd "$1" ;; esac
  n="$(q "$3")" || fail "$n"
  case "$n" in ""|*[!0-9]*) odd "$1" ;; esac
  echo "$1 $n"
}
count BRIEF_LIVE sessions.session_brief_document_control "SELECT count(*) FROM sessions.session_brief_document_control WHERE live"
count NARRATIVES sessions.daily_digest_narratives "SELECT count(*) FROM sessions.daily_digest_narratives"
count COLLISIONS sessions.session_index "SELECT count(*) FROM (SELECT i.org_id, i.workspace_id, i.id FROM (SELECT org_id, workspace_id, harness, session_id AS id FROM sessions.session_index UNION ALL SELECT org_id, workspace_id, harness, canonical_session_id FROM sessions.session_index WHERE canonical_session_id IS NOT NULL) i GROUP BY 1, 2, 3 HAVING count(DISTINCT i.harness) > 1) c"
echo DONE
DBSH
  psql_why_into "$script"
  k create cm "$name" --from-file=db.sh="$script" >/dev/null || { echo "ERROR can't create the ConfigMap $name"; return 0; }
  jq -n --arg n "$name" --arg img "$img" --arg s "$1" --arg key "$2" '
   { apiVersion: "batch/v1", kind: "Job", metadata: { name: $n },
     spec: { backoffLimit: 0, activeDeadlineSeconds: 600, ttlSecondsAfterFinished: 300, template: { spec: {
       restartPolicy: "Never", automountServiceAccountToken: false,
       securityContext: { runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: { type: "RuntimeDefault" } },
       volumes: [ { name: "s", configMap: { name: $n } }, { name: "ca", configMap: { name: "rds-ca" } } ],
       containers: [ { name: "psql", image: $img, command: ["bash", "/s/db.sh"],
         env: [ { name: "PGOPTIONS", value: "-c default_transaction_read_only=on" },
           { name: "PGSSLMODE", value: "verify-full" }, { name: "PGSSLROOTCERT", value: "/ca/ca.crt" }, { name: "PGCONNECT_TIMEOUT", value: "15" },
           { name: "OWNER_URL", valueFrom: { secretKeyRef: { name: $s, key: $key } } } ],
         securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
         volumeMounts: [ { name: "s", mountPath: "/s" }, { name: "ca", mountPath: "/ca", readOnly: true } ] } ] } } } }' \
    | k apply -f - >/dev/null || { echo "ERROR can't create the Job $name"; k delete cm "$name" --ignore-not-found >/dev/null 2>&1; return 0; }
  # The Job owns the ConfigMap, so a Ctrl-C or TERM below (this runs in a subshell; the exit trap
  # can't see it) still removes both: the deadline fails a stuck Job, its TTL deletes it, and
  # Kubernetes then deletes the ConfigMap. The normal path below deletes both at once.
  uid="$(k get job "$name" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
  [[ -z "$uid" ]] || k patch cm "$name" --type merge -p "$(jq -cn --arg n "$name" --arg u "$uid" \
    '{metadata: {ownerReferences: [{apiVersion: "batch/v1", kind: "Job", name: $n, uid: $u}]}}')" >/dev/null 2>&1 || true
  for _ in $(seq "${DBCHECK_WAIT_LOOPS:-60}"); do
    s="$(k get job "$name" -o jsonpath='{.status.succeeded}{"/"}{.status.failed}' 2>/dev/null || true)"
    [[ "$s" == 1/* || "$s" == */1 ]] && break; sleep "${DBCHECK_POLL:-3}"
  done
  out="$(k logs "job/$name" 2>/dev/null || true)"
  grep -E '^(DIGEST_ROLE|BRIEF_LIVE|NARRATIVES|COLLISIONS|ERROR) ' <<<"$out" || true
  if [[ "$s" == 1/* ]] && grep -qx DONE <<<"$out"; then echo DONE
  else echo "ERROR the Job $name did not complete (status '$s'; kubectl -n $NAMESPACE logs job/$name)"; fi
  k delete job "$name" --ignore-not-found --wait=false >/dev/null 2>&1; k delete cm "$name" --ignore-not-found >/dev/null 2>&1
}
# OK/NO lines for report(): each blocker with its fix. Nothing here changes the database.
erase_db_prereqs() {
  local owner key out val n
  owner=""; key=""; read -r owner key <<<"$(migration_owner_ref)"
  if [[ -z "$owner" || -z "$key" ]]; then
    echo "NO $MIGRATION_OWNER_UNKNOWN, so the erase database check can't run; then rerun --stage api"; return 0
  fi
  if ! k get cm rds-ca >/dev/null 2>&1; then
    echo "NO ConfigMap rds-ca missing, so the erase database check can't run :: 03-install.sh writes it; the check verifies TLS to RDS (verify-full) and never falls back to plaintext"; return 0
  fi
  if [[ "$(secret_state "$owner" "$key")" != present ]]; then
    echo "NO no HoopDb migration owner URL in Secret $owner ($key), so the erase database check can't run :: recreate it with the release's rds-setup.sh (legacy-admin layout: the short-lived hoopdb-admin-jobs Secret, rds-setup.sh prepare-admin-jobs), then rerun --stage api"; return 0
  fi
  out="$(erase_db_job "$owner" "$key")"
  if grep -q '^ERROR ' <<<"$out" || ! grep -qx DONE <<<"$out"; then
    echo "NO the erase database check did not finish ($(grep '^ERROR ' <<<"$out" | head -n1 | cut -c7-)) :: rerun --stage api once HoopDb answers; it only reads"; return 0
  fi
  val="$(sed -n 's/^DIGEST_ROLE //p' <<<"$out")"
  case "$val" in
    login) echo "NO bulls96_digest_narrative can log in: the erase runtime refuses every delete (503 unsupported_storage) while it can; the digest narrative writer has no erase drain protocol yet :: as the RDS master: ALTER ROLE bulls96_digest_narrative NOLOGIN; and keep sessions-pipeline.sessionReadApi.digest.narrative.model empty" ;;
    nologin|absent) echo "OK bulls96_digest_narrative cannot log in ($val)" ;;
    *) echo "NO the erase database check returned no digest role state :: rerun --stage api" ;;
  esac
  n="$(sed -n 's/^BRIEF_LIVE //p' <<<"$out")"
  if [[ "$n" == absent || "$n" == 0 ]]; then echo "OK no live session brief document writer (sessions.session_brief_document_control)"
  elif [[ "$n" =~ ^[0-9]+$ ]]; then echo "NO the session brief document writer is live (sessions.session_brief_document_control): the erase runtime refuses every delete while it is :: as the HoopDb migration owner: SELECT sessions.set_session_brief_documents_live(false);"
  else echo "NO the erase database check returned no brief document state :: rerun --stage api"; fi
  n="$(sed -n 's/^NARRATIVES //p' <<<"$out")"
  if [[ "$n" == absent || "$n" == 0 ]]; then echo "OK no cached digest narratives (sessions.daily_digest_narratives)"
  elif [[ "$n" =~ ^[0-9]+$ ]]; then echo "NO sessions.daily_digest_narratives holds $n cached narrative(s): the erase runtime refuses every delete in a workspace that has one :: with the narrative writer off (no digest.narrative.model, bulls96_digest_narrative NOLOGIN), as the HoopDb migration owner: DELETE FROM sessions.daily_digest_narratives; (a cache; the digest statistics stay)"
  else echo "NO the erase database check returned no narrative count :: rerun --stage api"; fi
  n="$(sed -n 's/^COLLISIONS //p' <<<"$out")"
  if [[ "$n" == absent || "$n" == 0 ]]; then echo "OK no session id is used by more than one harness in a workspace"
  elif [[ ! "$n" =~ ^[0-9]+$ ]]; then echo "NO the erase database check returned no collision count :: rerun --stage api"
  elif [[ "$ERASE_ACCEPT_SOURCE_COLLISIONS" == yes ]]; then echo "OK $n session id(s) are used by more than one harness in a workspace: those sessions stay refused (ERASE_ACCEPT_SOURCE_COLLISIONS=yes); every other session can be erased"
  else echo "NO $n session id(s) are used by more than one harness in a workspace: the erase runtime refuses those sessions until the pipeline ships scoped analysis support :: if refusing only those sessions is acceptable, rerun with ERASE_ACCEPT_SOURCE_COLLISIONS=yes"; fi
}
# Every delete the released services image makes (fence-aware workers or not) writes the
# summary sentinel objects with a CONDITIONAL PutObject (If-None-Match / If-Match) and reads
# the bucket settings first. S3 authorizes a conditional write only with s3:GetObject as well
# as s3:PutObject: without GetObject every delete fails erase_step_failed/transcriptObjects
# (403 AccessDenied s3:GetObject). The list prefixes the delete reads ($KEYROOT/,
# $KEYROOT/.admission-inbox/, $KEYROOT/.upload-inbox/) all match the $KEYROOT/* condition.
# shellcheck disable=SC2016  # jq variables, bound by the jq calls that use it
FAW_S3_JQ='def faw_s3: [
    { Sid: "WriteSummaryEraseSentinels", Effect: "Allow", Action: [ "s3:PutObject", "s3:GetObject" ], Resource: $sum },
    { Sid: "ReadBucketEraseSettings", Effect: "Allow",
      Action: [ "s3:GetBucketVersioning", "s3:GetLifecycleConfiguration", "s3:GetEncryptionConfiguration" ], Resource: $b } ];'
partition() { case "${LREGION:-$AWS_REGION}" in us-gov-*) echo aws-us-gov ;; cn-*) echo aws-cn ;; *) echo aws ;; esac; }
# An SSE-KMS bucket with a customer managed key: the summary sentinel PutObject every delete
# makes (above) needs kms:GenerateDataKey and the eraser's reads of encrypted objects (the
# conditional write's GetObject, summary reads) kms:Decrypt, on that key and through S3 only.
# Listing and deleting versions need no KMS. Read once, read-only (lib.sh
# sessions_bucket_kms_key): KMS_STATE cmk | none | unknown.
# ERASE_KMS_STRICT=1 (update.sh, before it writes or compares an IAM policy): an undecided key
# fails the print instead of printing a policy without the statement, so a role that already has
# the grant never loses it to a login that can't read the bucket's encryption.
KMS_STATE=""; KMS_ARN=""; KMS_WHY=""
bucket_kms() {
  [[ -z "$KMS_STATE" ]] || return 0
  KMS_STATE=none
  [[ -n "$BUCKET" ]] || return 0
  command -v aws >/dev/null || { KMS_STATE=unknown; KMS_WHY="no aws CLI to read the default encryption of bucket $BUCKET"; return 0; }
  local r; r="$(sessions_bucket_kms_key "$BUCKET" "${LREGION:-${AWS_REGION:-}}")"
  case "$r" in
    CMK\ *) KMS_STATE=cmk; r="${r#CMK }"; KMS_ARN="${r%% *}"; KMS_WHY="${r#* }" ;;
    NONE\ *) KMS_WHY="${r#NONE }" ;;
    *) KMS_STATE=unknown; KMS_WHY="${r#UNKNOWN }" ;;
  esac
}
# kms_statement ARN: the statement, as a JSON list. kms:ViaService names the service with the
# .amazonaws.com suffix in every partition (aws-cn and aws-us-gov included).
kms_statement() {
  local r="${LREGION:-${AWS_REGION:-}}"
  [[ -n "$r" || "$1" != arn:* ]] || r="$(cut -d: -f4 <<<"$1")"
  jq -cn --arg k "$1" --arg via "s3.${r:-<region>}.amazonaws.com" '[ { Sid: "UseSessionBucketKmsKey", Effect: "Allow",
    Action: [ "kms:GenerateDataKey", "kms:Decrypt" ], Resource: $k,
    Condition: { StringEquals: { "kms:ViaService": $via } } } ]'
}
kms_strict() { # fails (and says why on stderr) when ERASE_KMS_STRICT=1 and the key is undecided
  bucket_kms
  [[ "${ERASE_KMS_STRICT:-}" == 1 && "$KMS_STATE" == unknown ]] || return 0
  echo "the KMS statement of the eraser could not be decided: $KMS_WHY. Refusing to print a policy that may drop an existing UseSessionBucketKmsKey grant (ERASE_KMS_STRICT=1): give this login s3:GetEncryptionConfiguration on the bucket (and kms:DescribeKey on an alias), or have the AWS admin apply the policy from 08 --print-iam-policy" >&2
  return 1
}
kms_json() { bucket_kms; if [[ "$KMS_STATE" == cmk ]]; then kms_statement "$KMS_ARN"; else echo '[]'; fi; }
# kms_notes WHO: to stderr, so the policy on stdout stays one JSON document
kms_notes() {
  bucket_kms
  case "$KMS_STATE" in
    cmk) { echo "NOTE bucket $BUCKET default encryption is SSE-KMS with customer managed key $KMS_ARN ($KMS_WHY): the eraser permissions include UseSessionBucketKmsKey (kms:GenerateDataKey for the summary sentinels, kms:Decrypt for encrypted reads, through S3 only)."
           echo "NOTE the key policy of $KMS_ARN must also allow the eraser $1 kms:GenerateDataKey and kms:Decrypt, unless it delegates to IAM (the default key policy statement that allows kms:* to the account root)."; } >&2 ;;
    unknown) { echo "NOTE the KMS statement could not be decided: $KMS_WHY. The policy above has none."
               echo "NOTE if the bucket's default encryption is SSE-KMS with a customer managed key, the AWS admin adds this statement to the eraser $1's permissions by hand (key ARN, not alias), and lets the eraser $1 use the key in its key policy unless that delegates to IAM:"
               kms_statement "arn:$(partition):kms:${LREGION:-${AWS_REGION:-<region>}}:<account>:key/<key id>" | jq '.[0]'; } >&2 ;;
  esac
}
print_s3_policy() {
  [[ -n "$BUCKET" ]] || { echo "(sessions-pipeline.ingestEdge.locker.bucket is empty in the release: no bucket to scope a policy to)"; return 1; }
  local p; p="$(partition)"; kms_strict || return 1   # here, not in the jq argument's subshell: read once
  jq -n --arg b "arn:$p:s3:::$BUCKET" --arg o "arn:$p:s3:::$BUCKET/$KEYROOT/*" --arg pre "$KEYROOT/*" \
     --arg sum "arn:$p:s3:::$BUCKET/$KEYROOT/*/summary/*.json.enc" --argjson kms "$(kms_json)" "$FAW_S3_JQ"'
    { Version: "2012-10-17",
      Statement: ([
        { Sid: "ListSessionObjectVersions", Effect: "Allow", Action: "s3:ListBucketVersions",
          Resource: $b, Condition: { StringLike: { "s3:prefix": [ $pre ] } } },
        { Sid: "DeleteSessionObjectVersions", Effect: "Allow", Action: "s3:DeleteObjectVersion",
          Resource: $o } ] + faw_s3 + $kms) }' || return 1
  kms_notes "IAM user"
}
# --- Role mode (EKS Pod Identity): facts and policies, read-only -------------------------
# The ingest ServiceAccount's Pod Identity role: ERASE_INGEST_ROLE_ARN, else the EKS association.
INGEST_ROLE=""
ingest_role() {
  [[ -n "$INGEST_ROLE" ]] && return 0
  if [[ -n "$ERASE_INGEST_ROLE_ARN" ]]; then INGEST_ROLE="$ERASE_INGEST_ROLE_ARN"; return 0; fi
  [[ -n "$INGEST_SA" ]] && command -v aws >/dev/null && ! placeholder "${EKS_CLUSTER:-}" || return 0
  local id
  id="$(aws eks list-pod-identity-associations --cluster-name "$EKS_CLUSTER" --region "$AWS_REGION" --namespace "$NAMESPACE" \
        --service-account "$INGEST_SA" --query 'associations[0].associationId' --output text 2>/dev/null)" || return 0
  [[ -n "$id" && "$id" != None ]] || return 0
  INGEST_ROLE="$(aws eks describe-pod-identity-association --cluster-name "$EKS_CLUSTER" --region "$AWS_REGION" \
        --association-id "$id" --query 'association.roleArn' --output text 2>/dev/null)" || INGEST_ROLE=""
  [[ "$INGEST_ROLE" =~ $ROLE_ARN_RE ]] || INGEST_ROLE=""
}
# STS and OpenSearch compare roles by name, without the path.
role_key() { sed -E 's#^arn:([^:]+):iam::([0-9]+):role/(.*/)?([^/]+)$#\2/\4#' <<<"$1"; }
# eraser_trust: trusts | no | unknown -- the eraser role's trust policy names the ingest role
# (as given, or without its path) for sts:AssumeRole. Read-only (iam:GetRole).
eraser_trust() {
  [[ -n "$INGEST_ROLE" ]] && command -v aws >/dev/null || { echo unknown; return; }
  local r; r="$(aws iam get-role --role-name "${ROLE_ARN##*/}" --query 'Role.AssumeRolePolicyDocument' --output json 2>/dev/null)" || { echo unknown; return; }
  # some CLI versions return the document URL-encoded
  [[ "$r" == \"%* ]] && r="$(jq -r . <<<"$r" | python3 -c 'import sys, urllib.parse; print(urllib.parse.unquote(sys.stdin.read()))')"
  local short; short="$(sed -E 's#:role/.*/([^/]+)$#:role/\1#' <<<"$INGEST_ROLE")"
  if jq -e --arg a "$INGEST_ROLE" --arg b "$short" '
      [(.Statement | if type == "array" then .[] else . end) | select(.Effect == "Allow")
       | select([.Action] | flatten | any(. == "sts:AssumeRole" or . == "sts:*"))
       | [.Principal.AWS] | flatten | any(. == $a or . == $b)] | any' <<<"$r" >/dev/null 2>&1
  then echo trusts
  # a broader principal (the account root, *) narrowed by a Condition (aws:PrincipalArn, ...):
  # valid, but not evaluated here; the ingest's startup assume probe decides
  elif jq -e --arg a "$INGEST_ROLE" --arg b "$short" --arg acct "$(cut -d: -f5 <<<"$INGEST_ROLE")" \
       --arg root "$(cut -d: -f1-5 <<<"$INGEST_ROLE"):root" '
       [(.Statement | if type == "array" then .[] else . end) | select(.Effect == "Allow")
       | select([.Action] | flatten | any(. == "sts:AssumeRole" or . == "sts:*"))
       | select(.Condition != null)
       | select([.Principal.AWS, .Principal] | flatten | any(. == $a or . == $b or . == $root or . == $acct or . == "*"))]
       | length > 0' <<<"$r" >/dev/null 2>&1
  then echo conditional
  else echo no; fi
}
# The account of the eraser role, or of the ingest role when no eraser role is known yet.
role_account() { local a="${ROLE_ARN:-$INGEST_ROLE}"; [[ -n "$a" ]] && cut -d: -f5 <<<"$a" || echo "<account>"; }
ERASER_FGAC_ROLE='{"cluster_permissions":["indices:data/write/bulk","indices:data/read/scroll*"],"index_permissions":[{"index_patterns":["__PREFIX__-*"],"allowed_actions":["indices:data/write/delete/byquery","indices:data/write/bulk*","indices:data/write/delete","indices:data/read/search*","indices:data/read/scroll*","indices:admin/refresh*"]}]}'
print_iam_policy() {
  [[ -n "$BUCKET" ]] || { echo "(sessions-pipeline.ingestEdge.locker.bucket is empty in the release: no bucket to scope a policy to)"; return 1; }
  local p acct eraser ingest osreg dom s3=1 os=0
  # the stores that sign with the role: the release's modes, or both for an opt-in (ERASE_AWS_ROLE_ARN)
  (( REL_ROLE )) && s3=$S3_ROLE
  [[ "$BACKEND" == opensearch ]] && { (( ! REL_ROLE )) || (( OS_SIGV4 )); } && os=1
  # the role env.sh names counts here even while a static install still has to switch (ROLE_SWITCH)
  [[ -n "$ROLE_ARN" ]] || ROLE_ARN="$ERASE_AWS_ROLE_ARN"
  p="$(partition)"; ingest_role; acct="$(role_account)"; (( ! s3 )) || kms_strict || return 1
  eraser="${ROLE_ARN:-arn:$p:iam::$acct:role/<eraser role>}"
  ingest="${INGEST_ROLE:-arn:$p:iam::$acct:role/<ingest Pod Identity role of ServiceAccount ${INGEST_SA:-<ingestEdge.serviceAccountName>}>}"
  osreg="${OS_REGION:-${AWS_REGION:-<region>}}"; dom="${OPENSEARCH_DOMAIN:-<domain>}"
  placeholder "$dom" && dom="<domain>"
  jq -n --arg b "arn:$p:s3:::$BUCKET" --arg o "arn:$p:s3:::$BUCKET/$KEYROOT/*" --arg pre "$KEYROOT/*" \
     --arg sum "arn:$p:s3:::$BUCKET/$KEYROOT/*/summary/*.json.enc" \
     --arg es "arn:$p:es:$osreg:$acct:domain/$dom/$OS_PREFIX-*/_delete_by_query" --argjson os "$( ((os)) && echo true || echo false)" --argjson s3 "$( ((s3)) && echo true || echo false)" \
     --arg eraser "$eraser" --arg ingest "$ingest" --argjson fgac "${ERASER_FGAC_ROLE//__PREFIX__/$OS_PREFIX}" \
     --argjson kms "$( ((s3)) && kms_json || echo '[]')" "$FAW_S3_JQ"'
    { eraserRolePermissions: { Version: "2012-10-17",
        Statement: ((if $s3 then [
          { Sid: "ListSessionObjectVersions", Effect: "Allow", Action: "s3:ListBucketVersions",
            Resource: $b, Condition: { StringLike: { "s3:prefix": [ $pre ] } } },
          { Sid: "DeleteSessionObjectVersions", Effect: "Allow", Action: "s3:DeleteObjectVersion", Resource: $o } ] + faw_s3 + $kms else [] end)
          + (if $os then [ { Sid: "DeleteSessionSearchDocuments", Effect: "Allow", Action: "es:ESHttpPost", Resource: $es } ] else [] end)) },
      eraserRoleTrust: { Version: "2012-10-17",
        Statement: [ { Sid: "IngestPodIdentityAssumesEraser", Effect: "Allow", Principal: { AWS: $ingest },
                       Action: [ "sts:AssumeRole", "sts:TagSession" ] } ] },
      ingestRoleStatement: { Sid: "AssumeSessionEraser", Effect: "Allow", Action: "sts:AssumeRole", Resource: $eraser } }
    + (if $os then { opensearchFgacRole: { name: "relayhistory_eraser", body: $fgac },
                     opensearchFgacMapping: { role: "relayhistory_eraser", backend_roles: [ $eraser ] } } else {} end)' || return 1
  (( ! s3 )) || kms_notes role
}
role_instructions() {
  info "Role mode: the AWS admin creates the eraser role (never this script) from"
  info "  bash 08-session-erase.sh --print-iam-policy"
  info "(eraserRolePermissions, eraserRoleTrust; ingestRoleStatement goes on the ingest Pod Identity role),"
  if (( OS_SIGV4 )); then
    info "and the OpenSearch admin maps it: ERASER_ROLE_ARN=$ROLE_ARN bash 02-opensearch-roles.sh"
  fi
  info "then set ERASE_AWS_ROLE_ARN in env.sh and rerun."
}
# The ingest runtime logs one probe of the eraser role at startup:
# {"event":"session_erase_aws_role","outcome":"assumed"|"failed","code":...} (codes only).
# The released images' logger (src/shared/log.ts) drops fields off its allowlist, and
# "event" and "code" are off it, so the line they print is
# {...,"message":"session erase","outcome":"assumed"|"failed"}. "outcome":"assumed" is
# logged only by that probe; a "session erase" line with "outcome":"failed" counts as a
# failed probe (fail closed). Both forms are read.
# role_probe_line: that line from EVERY serving ingest pod (each must have one; the first
# failed or missing one wins), empty when a pod has none.
role_probe_line() {
  local d c pod pods line="" worst=""
  for d in $(role_names ingest); do
    # the pods proven to be this rollout's, and the container that serves. Fail closed: no pod list
    # (or no pod) is no evidence, never one replica's log
    pods="$(current_pods "$d")"; c="$(live ".[] | select(.name == \"$d\") | .run.container")"
    [[ -n "$pods" && -n "$c" ]] || { echo ""; return; }
    for pod in $pods; do
      line="$(k logs "pod/$pod" -c "$c" 2>/dev/null | grep -E '"event":"session_erase_aws_role"|"message":"session erase".*"outcome":"(assumed|failed)"' | tail -n1 || true)"
      case "$line" in *'"outcome":"assumed"'*) [[ -n "$worst" ]] || worst="$line" ;; *) printf '%s\n' "$line"; return ;; esac
    done
  done
  printf '%s\n' "$worst"
}
# The serving ingest runs the eraser settings derive resolved: the role ARN and each store's mode.
live_role_settings_match() {
  [[ "$(live '[.[] | select(.role == "ingest") | "\(.roleArn)|\(.s3Auth)|\(.osAuth)"] | unique | join(" ")')" \
    == "$( ((ROLE)) && printf '%s' "$ROLE_ARN")|$( ((S3_ROLE)) && echo role)|$( ((OS_SIGV4)) && echo sigv4)" ]]
}
# role_probe_state: assumed | failed:<code> | none
role_probe_state() {
  local line; line="$(role_probe_line)"
  case "$line" in
    *'"outcome":"assumed"'*) echo assumed ;;
    *'"outcome":"failed"'*) echo "failed:$(jq -r '.code // "unknown"' <<<"$line" 2>/dev/null || echo unknown)" ;;
    *) echo none ;;
  esac
}
# A requirement line: the serving ingest pods assumed the eraser role.
role_probe_req() {
  local st; st="$(role_probe_state)"
  case "$st" in
    assumed) echo "OK the serving ingest pods assumed the eraser role at startup (log session_erase_aws_role assumed)" ;;
    failed:*) echo "NO the ingest could not assume the eraser role (${st#failed:}); nothing is erased until it can :: the AWS admin fixes the eraser role's trust policy or the ingest role's sts:AssumeRole (--print-iam-policy), then restart the ingest Deployment (kubectl -n $NAMESPACE rollout restart deploy/<ingest-edge>) so it probes again, and rerun" ;;
    *) echo "NO no session_erase_aws_role line in the ingest logs (an image without the eraser role, or the startup log is gone) :: check the image, then restart the ingest Deployment (kubectl -n $NAMESPACE rollout restart deploy/<ingest-edge>) and rerun" ;;
  esac
}
role_probe() {
  local r; r="$(role_probe_req)"
  case "$r" in OK\ *) ok "${r#OK }" ;; *) bad "${r#NO }" ;; esac
}
s3_instructions() {
  info "The eraser needs its OWN static S3 key (SESSION_ERASE_S3_ACCESS_KEY_ID / SESSION_ERASE_S3_SECRET_ACCESS_KEY;"
  info "the ingest writer's identity must not be reused; on EKS Pod Identity use role mode instead: ERASE_AWS_ROLE_ARN)."
  info "The AWS admin creates an IAM user with only this policy and one access key:"
  print_s3_policy | sed 's/^/      /' || true
  info "(also: bash 08-session-erase.sh --print-s3-policy). Then give the key to this script: run"
  info "--stage bytes in a terminal (hidden prompt), or pipe two lines (key id, secret) with ERASE_S3_FROM_STDIN=1,"
  info "or create Secret $ERASE_S3_SECRET (keys $S3_ID_KEY, $S3_SK_KEY) from your secret store."
}

# --- Requirements, one line each: "OK <text>" or "NO <text> :: <fix>" ----------
fence_prereqs() {
  local m comps legacy brief="" bm=""
  vt "$SP.ingestEdge.enabled" && echo "OK native ingest edge enabled" \
    || echo "NO sessions-pipeline.ingestEdge.enabled is false :: the erase fence needs the native ingest edge (docs/self-hosted-native-ingest.md)"
  vt "$SP.sessionReadApi.enabled" && echo "OK Sessions read API enabled" \
    || echo "NO sessions-pipeline.sessionReadApi.enabled is false :: every read replica must enforce the fence"
  m="$(v "$SP.ingestEdge.admission.mode // \"sync\"")"
  [[ "$m" == sync ]] && echo "OK ingest admission mode sync" \
    || echo "NO ingestEdge.admission.mode is $m :: drain the async admission work first, then set sessions-pipeline.ingestEdge.admission.mode: sync"
  m="$(v "$SP.ingestEdge.uploadDirect.mode // \"off\"")"
  [[ "$m" == off ]] && echo "OK direct upload off" \
    || echo "NO ingestEdge.uploadDirect.mode is $m :: revoke/drain the outstanding direct-upload grants, then set sessions-pipeline.ingestEdge.uploadDirect.mode: \"off\""
  m="$(v "$RC.historyUpload.mode // \"off\"")"
  [[ "$m" == off ]] && echo "OK Control direct-upload grants off (historyUpload.mode off)" \
    || echo "NO relay-control.historyUpload.mode is $m :: set relay-control.historyUpload.mode: \"off\" (no erase writer-drain protocol for grants)"
  if [[ "$(v "($SP.alleyoop.deployment.enabled != false) and (($SP.alleyoop.ingest.replicas // 1) > 0)")" == true ]]; then
    echo "NO the legacy alleyoop ingest Deployment is on :: set sessions-pipeline.alleyoop.deployment.enabled: false (the native ingest edge is the only writer the fence covers)"
  else echo "OK legacy alleyoop ingest off"; fi
  comps="$(v "[($SP.worker.components // {}) | to_entries[] | select(.value.enabled == true and ((.value.replicas // 1) > 0)) | .key] | join(\" \")")"
  # session-brief: left in the lists below (refused) unless its live state proves every condition
  if [[ " $comps " == *" session-brief "* || -n "$(brief_names)" ]]; then
    bm="$(brief_missing)"
    if [[ -n "$bm" ]]; then brief_refusal "$bm"
    else
      brief="$(brief_names)"
      echo "OK session-brief stays on: $brief is ready, carries the fence and runs the ingest edge's image, listed in fenceCapableBriefDigests"
      comps="$(tr ' ' '\n' <<<"$comps" | grep -vx 'session-brief' | tr '\n' ' ' | sed 's/ *$//' || true)"
      # the worker transition attests the one services image against fenceCapableWorkerDigests: say so before any change
      m="$(live "[.[] | $BRIEF_SEL | .run.image] | unique | join(\" \")")"
      [[ "$(v "(.global.operatorSessionErase.fenceCapableWorkerDigests // []) | index(\"$m\") != null")" == true ]] \
        || echo "NO the services image $m is not in global.operatorSessionErase.fenceCapableWorkerDigests, which the worker transition checks :: upgrade to the release that qualifies it"
    fi
  fi
  if (( FAW )); then
    local kept="" c rest=""
    for c in $comps; do case "$c" in referee|bob-costas) kept="$kept $c" ;; *) rest="$rest $c" ;; esac; done
    [[ -n "$kept" ]] && echo "OK fence-aware workers stay on:$kept (summaries and status keep running)"
    comps="${rest# }"
    [[ "$(v '(.global.operatorSessionErase.fenceCapableWorkerDigests // []) | length')" -gt 0 ]] \
      && echo "OK fence-capable worker images listed" \
      || echo "NO no fence-capable worker image is listed :: upgrade to a release whose chart lists one (global.operatorSessionErase.fenceCapableWorkerDigests)"
    faw_bucket_prereqs
    # The one-time worker transition runs after this stage's rollout (worker_transition_select).
  fi
  if [[ -n "$comps" ]]; then
    echo "NO legacy worker Deployments active: $comps :: set sessions-pipeline.worker.components.<name>.replicas: 0 for each ($(sed 's/ /, /g' <<<"$comps")). They stop running; agree that with the install owner and Agent Relay support first"
  elif (( FAW )); then echo "OK no other legacy worker component running"
  else echo "OK no legacy worker component running"; fi
  vt "$SP.worker.sessionAnalysis.enabled" && echo "NO sessions-pipeline.worker.sessionAnalysis.enabled is true :: set it false (no erase obligation yet)" \
    || echo "OK session analysis off"
  vt "$SP.sessionReadApi.search.clickhouse.enabled" && echo "NO ClickHouse search is on :: set sessions-pipeline.sessionReadApi.search.clickhouse.enabled: false (the eraser covers PostgreSQL or OpenSearch only)" \
    || echo "OK no ClickHouse projection"
  if (( NATIVE + INDEXER == 1 )); then echo "OK exactly one search consumer ($( ((NATIVE)) && echo nativeConsumer || echo searchIndexer), backend $BACKEND)"
  else echo "NO $((NATIVE + INDEXER)) search consumers enabled :: exactly one of sessions-pipeline.nativeConsumer / searchIndexer must be enabled"; fi
  [[ "$PROVIDER" == s3 ]] && echo "OK Locker provider s3" \
    || echo "NO ingestEdge.locker.provider is $PROVIDER :: this recipe's erase path is S3 only"
  if (( FAW )); then
    legacy="$(live '[.[] | select(.role == "legacy" and .replicas > 0)
      | select(.component | test("^(referee|bob-costas|session-status-worker|session-summary-worker)$") | not)
      | .name] | join(" ")')"
  else
    legacy="$(live '[.[] | select(.role == "legacy" and .replicas > 0) | .name] | join(" ")')"
  fi
  # a verified session-brief (only then) is not a Deployment to stop
  if [[ -n "$brief" ]]; then
    for m in $brief; do legacy="$(tr ' ' '\n' <<<"$legacy" | grep -vxF "$m" | tr '\n' ' ' | sed 's/ *$//' || true)"; done
  fi
  [[ -z "$legacy" ]] && echo "OK no $( ((FAW)) && echo "other " )legacy writer Deployment running in the cluster" \
    || echo "NO legacy Deployments still running: $legacy :: they must be scaled to zero through the values above (helm), not by hand"
  # legacy workers at zero means gone: observed scale-down and no pod left. The roles this stage rolls
  # itself: only pods that no rollout would replace.
  settled_line 'legacy?' 'reader?' 'consumer?' 'ingest?'
  m="$(role_unclear reader consumer ingest)"
  [[ -z "$m" ]] || echo "NO the serving container is not clear, so its fence could not be verified: $m :: deploy the release's own template (one serving container with literal settings)"
  if (( FAW )); then
    m="$(fw_unclear)"
    [[ -z "$m" ]] || echo "NO the worker container of a fence-aware worker is not clear: $m :: deploy the release's own template (one worker container with literal settings)"
  fi
}
# The fence counts only once every reader, consumer and ingest pod runs it: a
# template with the fence while old pods still serve is not a fence.
fence_live_ok() {
  local r
  for r in reader consumer ingest; do role_all "$r" fence && role_rolled "$r" || return 1; done
  [[ -z "$(unsettled legacy)" ]] || return 1   # no stopped or replaced legacy worker still draining
  if (( FAW )); then fw_fenced || return 1; fi   # and every active fence-aware worker, old pods gone
  # an active session-brief: every condition, and the worker transition on the ingest edge
  if [[ -n "$(brief_names)" ]]; then [[ -z "$(brief_missing)" ]] && role_all ingest transition || return 1; fi
}
# The erase API is off in what is SERVING: no ingest template with it, no Control
# template with the URL, and both rollouts finished (old API pods gone).
api_live_off() {
  role_none ingest api && role_none control apiUrl \
    && role_rolled ingest && role_rolled control
}
role_scope() {
  if (( S3_ROLE && OS_SIGV4 )); then echo "S3 and OpenSearch"; elif (( S3_ROLE )); then echo "S3; OpenSearch keeps its basic-auth user"
  else echo "OpenSearch; S3 keeps its static key"; fi
}
# Role mode: the role itself (and the S3 endpoint when S3 uses it). Read-only; IAM is only read, never written.
role_prereqs() {
  local t
  echo "OK eraser role $ROLE_ARN ($(role_scope) signed with its session)"
  [[ "$INGEST_CRED_MODE" == podIdentity ]] && echo "OK ingest edge authenticates with EKS Pod Identity (ServiceAccount ${INGEST_SA:-?})" \
    || echo "NO sessions-pipeline.ingestEdge.locker.credentials.mode is $INGEST_CRED_MODE :: role mode assumes the eraser role from the ingest pod's EKS Pod Identity; use a static eraser key instead (unset ERASE_AWS_ROLE_ARN)"
  if (( S3_ROLE )); then
    [[ -z "$LENDPOINT" ]] && echo "OK Locker is AWS S3 (no custom endpoint)" \
      || echo "NO ingestEdge.locker.endpoint is set :: role mode signs for AWS S3 only; use a static eraser key for an S3-compatible endpoint"
  fi
  ingest_role
  if [[ -z "$INGEST_ROLE" ]]; then
    echo "OK ingest Pod Identity role not read (no eks:ListPodIdentityAssociations?); --print-iam-policy shows the trust policy it needs (or set ERASE_INGEST_ROLE_ARN)"
  elif [[ "$(role_key "$INGEST_ROLE")" == "$(role_key "$ROLE_ARN")" ]]; then
    echo "NO the ingest ServiceAccount's Pod Identity role IS the eraser role :: the writer and the eraser must be separate roles (the runtime refuses aws_role_is_ambient); create a dedicated eraser role"
  else
    t="$(eraser_trust)"
    case "$t" in
      trusts) echo "OK eraser role trusts the ingest Pod Identity role $INGEST_ROLE (sts:AssumeRole)" ;;
      conditional) echo "OK eraser role trust policy allows sts:AssumeRole under a Condition this check does not evaluate; the ingest's startup assume probe decides (checked after the stage and before the API stage)" ;;
      no) echo "NO the eraser role's trust policy does not let $INGEST_ROLE assume it :: the AWS admin applies eraserRoleTrust from --print-iam-policy" ;;
      *) echo "OK eraser role trust policy not readable with this login (iam:GetRole); the ingest logs show the assume result after the stage" ;;
    esac
  fi
}
# Role mode, OpenSearch side: FGAC on maps the role (02-opensearch-roles.sh records it); FGAC off is IAM only.
opensearch_role_prereqs() {
  local mark="$STATE_DIR/opensearch-eraser-mapping"
  [[ -n "$OS_REGION" ]] && echo "OK OpenSearch signing region $OS_REGION" \
    || echo "NO sessions-pipeline.searchIndexer.search.opensearch.region is empty :: the SigV4 eraser signs in that region"
  if [[ "$FGAC" == false ]]; then
    echo "OK OpenSearch has no fine-grained access control: the eraser role's es:ESHttpPost on <prefix>-*/_delete_by_query (--print-iam-policy) is its only grant"
  elif [[ "$OS_PREFIX" != relayhistory && "${ERASE_OPENSEARCH_ROLE_MAPPED:-}" != yes ]]; then
    echo "NO the search index prefix is $OS_PREFIX, but 02-opensearch-roles.sh scopes relayhistory_eraser to relayhistory-* :: the OpenSearch admin maps opensearchFgacRole from --print-iam-policy (it uses $OS_PREFIX-*), then rerun with ERASE_OPENSEARCH_ROLE_MAPPED=yes"
  elif [[ -s "$mark" ]] && [[ "$(cat "$mark")" == "${OPENSEARCH_DOMAIN:-} $ROLE_ARN" ]]; then
    echo "OK OpenSearch FGAC role relayhistory_eraser is mapped to the eraser role (verified by 02-opensearch-roles.sh)"
  elif [[ "${ERASE_OPENSEARCH_ROLE_MAPPED:-}" == yes ]]; then
    echo "OK OpenSearch FGAC mapping of the eraser role confirmed by the operator (ERASE_OPENSEARCH_ROLE_MAPPED=yes)"
  else
    echo "NO the eraser role is not known to be mapped in OpenSearch FGAC (FGAC $FGAC) :: the OpenSearch admin runs ERASER_ROLE_ARN=$ROLE_ARN bash 02-opensearch-roles.sh (it verifies and records the mapping), or maps opensearchFgacRole from --print-iam-policy and reruns with ERASE_OPENSEARCH_ROLE_MAPPED=yes"
  fi
}
bytes_prereqs() {
  local st pool
  (( FENCE )) && fence_live_ok && echo "OK fence enforced on every read API, consumer and ingest replica" \
    || echo "NO the fence is not on everywhere yet :: run --stage fence first (and let it verify)"
  if [[ -n "$(brief_names)" ]]; then st="$(brief_missing)"; [[ -z "$st" ]] || brief_refusal "$st"; fi
  settled_line reader consumer ingest legacy
  pool="$(v "$SP.ingestEdge.postgres.poolMax // 4")"
  (( pool >= 2 )) && echo "OK ingest Postgres poolMax $pool (>= 2)" \
    || echo "NO ingestEdge.postgres.poolMax is $pool :: set sessions-pipeline.ingestEdge.postgres.poolMax: 2 or more"
  if (( FAW )); then
    faw_bucket_prereqs skip-versioning
    # the worker transition is not here: --check reads no database, and the stage reads it last
    # (worker_transition_required), once everything else is met
  fi
  if [[ "$VERSIONING" == Enabled ]]; then echo "OK Locker bucket $BUCKET is versioned"
  # ERASE_BUCKET_VERSIONED=yes stands in only for an answer this login could not get,
  # never against a Disabled/Suspended answer AWS did give.
  elif [[ "$VERSIONING" == unknown && "${ERASE_BUCKET_VERSIONED:-}" == yes ]]; then echo "OK Locker bucket versioning confirmed by the operator (ERASE_BUCKET_VERSIONED=yes; this login could not read it)"
  elif [[ "$VERSIONING" == unknown ]]; then echo "NO can't read versioning of bucket ${BUCKET:-?} with this login :: confirm with the AWS admin, then rerun with ERASE_BUCKET_VERSIONED=yes"
  else echo "NO Locker bucket $BUCKET versioning is $VERSIONING :: the eraser supports versioned buckets only; the AWS admin enables versioning"; fi
  if (( ROLE )); then
    role_prereqs
    # already on: the serving pods must have assumed it (a rerun is no way past a failed assume)
    # (only when the serving ingest runs these settings: a stale role is replaced by this stage)
    (( BYTES )) && role_all ingest bytes && live_role_settings_match && role_probe_req
  fi
  if (( ! S3_ROLE )); then
    st="$(secret_state "$ERASE_S3_SECRET" "$S3_ID_KEY" "$S3_SK_KEY")"
    case "$st" in
      present) case "$(s3_key_kind)" in
                 long-lived) echo "OK S3 eraser Secret $ERASE_S3_SECRET has $S3_ID_KEY (a long-lived key) and $S3_SK_KEY" ;;
                 temporary) echo "NO S3 eraser Secret $ERASE_S3_SECRET holds a temporary (ASIA...) key :: it expires and the eraser has no session token; put the eraser user's long-lived key in it, or set ERASE_S3_SECRET to a new name" ;;
                 *) echo "NO S3 eraser Secret $ERASE_S3_SECRET: $S3_ID_KEY is not an access key ID :: put the eraser user's access key ID in it, or set ERASE_S3_SECRET to a new name" ;;
               esac ;;
      missing) if [[ -t 0 || "${ERASE_S3_FROM_STDIN:-}" == 1 ]]; then echo "OK S3 eraser Secret $ERASE_S3_SECRET will be created from the key you type (hidden)"
               else echo "NO S3 eraser Secret $ERASE_S3_SECRET does not exist :: see the IAM policy below; run in a terminal or with ERASE_S3_FROM_STDIN=1"; fi ;;
      *) echo "NO S3 eraser Secret $ERASE_S3_SECRET is $st :: it needs non-empty $S3_ID_KEY and $S3_SK_KEY (fix it, or set ERASE_S3_SECRET to a new name)" ;;
    esac
  fi
  if [[ "$BACKEND" == postgres ]]; then
    st="$(secret_state "$ERASE_PG_SECRET" "$PG_KEY")"
    local layout="" f="$STATE_DIR/secret-files/session-erase-search-runtime/$PG_KEY"
    [[ -s "$STATE_DIR/hoopdb-layout" ]] && layout="$(cat "$STATE_DIR/hoopdb-layout")"
    if [[ "$st" == present ]]; then echo "OK Postgres search eraser Secret $ERASE_PG_SECRET has $PG_KEY"
    elif [[ "$st" == missing && -s "$f" ]]; then echo "OK Postgres search eraser Secret $ERASE_PG_SECRET will be created from $f (written by rds-setup.sh post)"
    elif [[ "$st" != missing ]]; then echo "NO Postgres search eraser Secret $ERASE_PG_SECRET is $st :: it needs a non-empty $PG_KEY"
    elif [[ "$layout" == legacy-admin ]]; then echo "NO no Postgres search eraser login yet :: provision it with the release's rds-setup.sh: PROVISION_ERASE_SEARCH_LOGIN=1 ... rds-setup.sh post (docs/enterprise-aws-install.md, 'Optional operator eraser role'), then rerun"
    else echo "NO no Postgres search eraser login :: this install's HoopDb layout (${layout:-unknown}) leaves bulls96_session_erase_search NOLOGIN and rds-setup.sh has no reviewed activation path for it; leave byte deletion off and contact Agent Relay support"; fi
  elif (( OS_SIGV4 )); then
    opensearch_role_prereqs
  else
    if [[ "$FGAC" == false ]]; then
      echo "NO OpenSearch $OPENSEARCH_DOMAIN has no fine-grained access control (IAM/SigV4 only) :: the eraser needs a dedicated basic-auth user, which an IAM-only domain cannot provide. On EKS Pod Identity use role mode (ERASE_AWS_ROLE_ARN, see --print-iam-policy); otherwise Leave byte deletion off or move search to PostgreSQL"
    elif [[ "$INTERNAL_DB" == false ]]; then
      echo "NO OpenSearch FGAC is on but the internal user database is off :: a basic-auth eraser needs the internal user database; on EKS Pod Identity use role mode instead (ERASE_AWS_ROLE_ARN, see --print-iam-policy and 02-opensearch-roles.sh), or leave byte deletion off"
    elif [[ "$FGAC" != true || "$INTERNAL_DB" != true ]] && [[ "${ERASE_OPENSEARCH_BASIC_AUTH:-}" != yes ]]; then
      # ERASE_OPENSEARCH_BASIC_AUTH=yes stands in only for facts this login could not read,
      # never against a false that AWS did report (the branches above).
      echo "NO can't read OpenSearch ${OPENSEARCH_DOMAIN:-<OPENSEARCH_DOMAIN unset>} access control with this login (FGAC $FGAC, internal user DB $INTERNAL_DB) :: confirm with the OpenSearch admin that fine-grained access control and the internal user database are on, then rerun with ERASE_OPENSEARCH_BASIC_AUTH=yes"
    elif [[ -z "$ERASE_OPENSEARCH_SECRET" ]]; then
      echo "NO no OpenSearch eraser Secret :: the OpenSearch admin creates a dedicated internal user allowed to delete documents only under the session index prefix; store it in a Secret (keys $OS_USER_KEY, $OS_PASS_KEY) and set ERASE_OPENSEARCH_SECRET in env.sh"
    else
      st="$(secret_state "$ERASE_OPENSEARCH_SECRET" "$OS_USER_KEY" "$OS_PASS_KEY")"
      [[ "$st" == present ]] && echo "OK OpenSearch eraser Secret $ERASE_OPENSEARCH_SECRET has $OS_USER_KEY and $OS_PASS_KEY (FGAC $FGAC, internal user DB $INTERNAL_DB$( [[ "$FGAC" == true && "$INTERNAL_DB" == true ]] || echo "; confirmed by the operator: ERASE_OPENSEARCH_BASIC_AUTH=yes"))" \
        || echo "NO OpenSearch eraser Secret $ERASE_OPENSEARCH_SECRET is $st :: it needs non-empty $OS_USER_KEY and $OS_PASS_KEY"
    fi
  fi
  local names; names="$(printf '%s\n' "$( ((S3_ROLE)) || echo "$ERASE_S3_SECRET")" "$( [[ "$BACKEND" == postgres ]] && echo "$ERASE_PG_SECRET" || { ((OS_SIGV4)) || echo "$ERASE_OPENSEARCH_SECRET"; })" "$ERASE_API_SECRET" | grep -v '^$' | sort | uniq -d || true)"
  [[ -z "$names" ]] && echo "OK every erase Secret is separate" || echo "NO the same Secret name is used twice: $names :: API, S3 and search credentials need separate Secrets"
}
api_prereqs() {
  local st
  (( FENCE )) && fence_live_ok && echo "OK fence enforced everywhere" || echo "NO the fence is not on everywhere :: --stage fence first"
  if [[ -n "$(brief_names)" ]]; then st="$(brief_missing)"; [[ -z "$st" ]] || brief_refusal "$st"; fi
  settled_line reader consumer ingest legacy
  (( BYTES )) && role_all ingest bytes && echo "OK byte deletion enabled on the ingest edge" \
    || echo "NO byte deletion is not on :: --stage bytes first (the documented order is fence, bytes, then API)"
  # role mode: bytes "on" is not enough, the serving ingest must have assumed the eraser role,
  # and it must run the role and store modes the release names (the API upgrade does not change them)
  (( ROLE )) && role_probe_req
  if (( BYTES )) && ! live_role_settings_match; then
    echo "NO the serving ingest runs other eraser settings than the release names ($(live '[.[] | select(.role == "ingest") | "role \(.roleArn // "-"), S3 \(.s3Auth // "static"), OpenSearch \(.osAuth // "basic")"] | unique | join("; ")')) :: rerun --stage bytes first so the ingest runs them"
  fi
  if vt "$SP.ingestEdge.networkPolicy.enabled"; then
    local from='.ingressFrom'; vt '.global.relaygate.gateOnly.enabled' && from='.gateOnlyFrom'
    local pl; pl="$(live '[.[] | select(.role == "control") | .podLabels] | first // empty')"
    if [[ -z "$pl" ]]; then
      echo "NO no relay-control Deployment of release $RELEASE to check the ingest NetworkPolicy against :: Control must run before the API stage"
    elif [[ "$(netpol_admits "$from" "$pl" "$(ns_labels)")" == true ]]; then
      echo "OK the ingest NetworkPolicy (${from#.}) admits the relay-control pods (their labels, namespace $NAMESPACE)"
    else
      echo "NO ingestEdge.networkPolicy is on and no ${from#.} peer selects the relay-control pods (labels $(jq -c . <<<"$pl"), namespace $NAMESPACE) :: add to sessions-pipeline.ingestEdge.networkPolicy${from}: - podSelector: { matchLabels: { app.kubernetes.io/name: relay-control } }"
    fi
  else echo "OK no ingest NetworkPolicy to open"; fi
  st="$(secret_state "$ERASE_API_SECRET" "$API_KEY")"
  case "$st" in
    present) if api_secret_ok; then echo "OK API Secret $ERASE_API_SECRET/$API_KEY is 32+ characters without whitespace"
             else echo "NO API Secret $ERASE_API_SECRET/$API_KEY is shorter than 32 characters or has whitespace :: replace it, or set ERASE_API_SECRET to a new name (this script never overwrites a Secret)"; fi ;;
    missing) echo "OK API Secret $ERASE_API_SECRET will be created (64 random hex characters)" ;;
    *) echo "NO API Secret $ERASE_API_SECRET is $st :: it needs a non-empty $API_KEY, or choose another ERASE_API_SECRET" ;;
  esac
}
# Labels of the release namespace. Kubernetes sets kubernetes.io/metadata.name on
# every namespace, so that one is known even when this login can't read the object.
ns_labels() {
  local j; j="$(private_tmp)"
  read_json "Object/$NAMESPACE" "$j" /dev/null kc get namespace "$NAMESPACE" -o json || echo '{}' > "$j"
  jq -c --arg n "$NAMESPACE" '(.metadata.labels // {}) + {"kubernetes.io/metadata.name": $n}' "$j" 2>/dev/null \
    || jq -nc --arg n "$NAMESPACE" '{"kubernetes.io/metadata.name": $n}'
}
# netpol_admits FROM PODLABELS NSLABELS: true when a peer of the ingest
# NetworkPolicy's FROM list (.ingressFrom / .gateOnlyFrom; the policy lives in the
# release namespace) selects a pod with PODLABELS in a namespace with NSLABELS, by
# Kubernetes selector rules: matchLabels and matchExpressions (In, NotIn, Exists,
# DoesNotExist) all hold; an absent podSelector means every pod, an absent
# namespaceSelector the policy's own namespace, both present means both must
# match; an ipBlock peer never selects pods.
netpol_admits() {
  jq -r --argjson pl "$2" --argjson nl "$3" '
    def holds($l): ((.matchLabels // {}) | to_entries | all(. as $e | ($l | has($e.key)) and $l[$e.key] == $e.value))
      and ((.matchExpressions // []) | all(. as $x
        | if $x.operator == "In" then ($l | has($x.key)) and any(($x.values // [])[]; . == $l[$x.key])
          elif $x.operator == "NotIn" then (($l | has($x.key)) | not) or all(($x.values // [])[]; . != $l[$x.key])
          elif $x.operator == "Exists" then $l | has($x.key)
          elif $x.operator == "DoesNotExist" then $l | has($x.key) | not
          else false end));
    def selects: if type != "object" or .ipBlock != null or (.podSelector == null and .namespaceSelector == null) then false
      else (if .podSelector == null then true else (.podSelector | holds($pl)) end)
       and (if .namespaceSelector == null then true else (.namespaceSelector | holds($nl)) end) end;
    [(.["sessions-pipeline"].ingestEdge.networkPolicy'"$1"' // [])[] | selects] | any' "$VALS_ALL"
}
report() { # bad|pend : print the requirement lines; NO lines count as FAIL/TODO
  local how="$1" line
  while IFS= read -r line; do
    case "$line" in
      OK\ *) ok "${line#OK }" ;;
      UNKNOWN\ *) line="${line#UNKNOWN }"; warn "UNKNOWN ${line%% :: *}"   # this login can't read it: not counted
             if [[ "$line" == *" :: "* ]]; then info "      to do: ${line#* :: }"; fi ;;
      NO\ *) line="${line#NO }"; "$how" "${line%% :: *}"
             if [[ "$line" == *" :: "* ]]; then info "      fix: ${line#* :: }"; fi ;;
    esac
  done
  return 0
}

# --- Render (no cluster change) --------------------------------------------------
# summary of every rendered workload: "<Kind> <name> <component> <SESSION_ERASE_* names>"
render_summary() {
  python3 - "$1" <<'PY'
import re, sys
for doc in re.split(r'(?m)^---\s*$', open(sys.argv[1]).read()):
    kind = re.search(r'(?m)^kind:\s*(\S+)', doc)
    if not kind or kind.group(1) not in ("Deployment", "StatefulSet", "Job", "CronJob"):
        continue
    name = re.search(r'(?m)^metadata:\s*\n(?:[ \t]+.*\n)*?[ \t]{2}name:\s*["\']?([^"\'\s]+)', doc)
    comp = re.search(r'app\.kubernetes\.io/component:\s*["\']?([^"\'\s]+)', doc)
    env = sorted(set(re.findall(r'name:\s*["\']?(SESSION_ERASE_[A-Z0-9_]+)', doc)))
    print(kind.group(1), name.group(1) if name else "?", comp.group(1) if comp else "-", ",".join(env) or "-")
PY
}
# The chart the release runs (env.sh must pin the same version), pulled once.
try_pull_chart() {
  [[ -n "$CHART_DIR" ]] && return 0
  [[ "$RCHART" == "${CHART_VERSION:-}" ]] || return 1
  local d; d="$(mktemp -d)"; on_exit "rm -rf '$d'"
  helm pull "$HELM_CHART" --version "$CHART_VERSION" --untar --untardir "$d" >/dev/null 2>&1 || return 1
  CHART_DIR="$d/agent-relay"
}
# render_reuse OVERLAY OUT: what --reuse-values -f OVERLAY would deploy.
render_reuse() {
  helm template "$RELEASE" "$CHART_DIR" -n "$NAMESPACE" -f "$VALS_USER" -f "$1" ${CAPS[@]+"${CAPS[@]}"} > "$2" 2> "$2.err"
}
# render_values VALUESFILE OUT: what a later 03/06 (VALUES + the same -f files) would deploy.
render_values() {
  ( VALUES="$1"; helm_args
    helm --kube-context "$KUBE_CONTEXT" template "$RELEASE" "$CHART_DIR" -n "$NAMESPACE" "${HELM_ARGS[@]}" ${CAPS[@]+"${CAPS[@]}"} ) > "$2" 2> "$2.err"
}
# Expected rendered workloads for the stage that was rendered into $1.
render_expect() { # summary-file stage
  ERASE_EXPECT_S3_ROLE="$S3_ROLE" ERASE_EXPECT_OS_SIGV4="$OS_SIGV4" python3 - "$1" "$2" <<'PY'
import os, re, sys
lines = [l.split(" ") for l in open(sys.argv[1]).read().splitlines() if l.strip()]
stage = sys.argv[2]
def role(kind, name, comp):
    if kind != "Deployment": return ""
    if comp == "read-api" or name.endswith("read-api"): return "reader"
    if comp in ("search-indexer", "native-consumer") or re.search(r"(search-indexer|native-consumer)$", name): return "consumer"
    if comp == "ingest-edge" or name.endswith("ingest-edge"): return "ingest"
    if re.search(r"(^|-)relay-control$", name): return "control"
    return ""
rows = [(k, n, c, set(e.split(",")) - {"-"}, role(k, n, c)) for k, n, c, e in lines]
errs = []
def need(r, var, present=True):
    sel = [x for x in rows if x[4] == r]
    if not sel: errs.append("no rendered %s Deployment" % r); return
    for k, n, c, env, _ in sel:
        if (var in env) != present:
            errs.append("%s %s %s" % (n, "lacks" if present else "still has", var))
for r in ("reader", "consumer", "ingest"):
    need(r, "SESSION_ERASE_FENCE_ENFORCED")
for k, n, c, env, _ in rows:
    if k in ("Job", "CronJob") and "SESSION_ERASE_FENCE_ENFORCED" in env:
        errs.append("%s %s carries the fence (bootstrap/migration Jobs must not)" % (k, n))
s3_role = os.environ.get("ERASE_EXPECT_S3_ROLE") == "1"
os_sigv4 = os.environ.get("ERASE_EXPECT_OS_SIGV4") == "1"
if stage in ("bytes", "api"):
    need("ingest", "SESSION_ERASE_BYTES_ENABLED")
    # each store on its own mode: the role (and no static key) or the static key
    need("ingest", "SESSION_ERASE_AWS_ROLE_ARN", s3_role or os_sigv4)
    need("ingest", "SESSION_ERASE_S3_AUTH", s3_role); need("ingest", "SESSION_ERASE_S3_ACCESS_KEY_ID", not s3_role)
    if os_sigv4:
        need("ingest", "SESSION_ERASE_OPENSEARCH_AUTH"); need("ingest", "SESSION_ERASE_OPENSEARCH_USERNAME", False)
if stage == "api":
    need("ingest", "SESSION_ERASE_API_ENABLED"); need("ingest", "SESSION_ERASE_API_SECRET")
    need("control", "SESSION_ERASE_API_URL"); need("control", "SESSION_ERASE_API_SECRET")
if stage in ("api-off", "bytes-off"):
    need("ingest", "SESSION_ERASE_API_ENABLED", False); need("control", "SESSION_ERASE_API_URL", False)
if stage == "bytes-off":
    need("ingest", "SESSION_ERASE_BYTES_ENABLED", False)
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
}

# Settings each stage writes (set_values format: [path[], value, raw]).
stage_settings() {
  case "$1" in
    fence)
      # Fence-aware workers: their fence goes on with the install fence, and every receipt is
      # erased_unverified. The release that lists fence-capable worker images ships
      # relay-control/relay-web that read erased_unverified, which compatibleReceiptReaders attests.
      # The chart also requires workerTransition.enabled while fenced workers are active.
      if (( FAW )); then
        jq -nc '[[["global","operatorSessionErase","fenceEnforced"], true, false],
                 [["sessions-pipeline","worker","components","bob-costas","eraseFence","enforced"], true, false],
                 [["sessions-pipeline","worker","components","referee","eraseFence","enforced"], true, false],
                 [["global","operatorSessionErase","unverifiedOutcome","enabled"], true, false],
                 [["global","operatorSessionErase","compatibleReceiptReaders"], true, false],
                 [["global","operatorSessionErase","workerTransition","enabled"], true, false]]'
      else jq -nc '[[["global","operatorSessionErase","fenceEnforced"], true, false]]'; fi ;;
    bytes)
      # each store on its own mode (derive): S3 by role or Secret, search by SigV4, Secret or PostgreSQL
      jq -nc --arg r "$ROLE_ARN" --arg s3 "$ERASE_S3_SECRET" --arg pg "$ERASE_PG_SECRET" --arg os "$ERASE_OPENSEARCH_SECRET" \
         --argjson role "$ROLE" --argjson s3role "$S3_ROLE" --argjson sigv4 "$OS_SIGV4" --arg backend "$BACKEND" '
        def b(p; x): [["sessions-pipeline","operatorSessionErase","bytes"] + p, x, false];
        [b(["enabled"]; true)]
        + (if $role == 1 then [b(["aws","roleArn"]; $r)] else [] end)
        + (if $s3role == 1 then [b(["s3Credentials","mode"]; "role"), b(["s3Credentials","existingSecret"]; "")]
           elif $role == 1 then [b(["s3Credentials","mode"]; "secret"), b(["s3Credentials","existingSecret"]; $s3)]
           else [b(["s3Credentials","existingSecret"]; $s3)] end)
        + (if $backend == "postgres" then [b(["postgresSearch","existingSecret"]; $pg)]
           elif $sigv4 == 1 then [b(["opensearch","auth"]; "sigv4"), b(["opensearch","existingSecret"]; "")]
           elif $role == 1 then [b(["opensearch","auth"]; "basic"), b(["opensearch","existingSecret"]; $os)]
           else [b(["opensearch","existingSecret"]; $os)] end)' ;;
    api) jq -nc --arg s "$ERASE_API_SECRET" --arg k "$API_KEY" --arg u "$API_URL" '
        [[["sessions-pipeline","operatorSessionErase","api","enabled"], true, false],
         [["sessions-pipeline","operatorSessionErase","api","existingSecret"], $s, false],
         [["sessions-pipeline","operatorSessionErase","api","secretKey"], $k, false],
         [["relay-control","sessionErasureApi","enabled"], true, false],
         [["relay-control","sessionErasureApi","url"], $u, false],
         [["relay-control","sessionErasureApi","existingSecret"], $s, false],
         [["relay-control","sessionErasureApi","secretKey"], $k, false]]' ;;
    api-off) jq -nc '
        [[["sessions-pipeline","operatorSessionErase","api","enabled"], false, false],
         [["sessions-pipeline","operatorSessionErase","api","ownerEnabled"], false, false],
         [["relay-control","sessionErasureApi","enabled"], false, false],
         [["relay-control","sessionErasureApi","url"], "", false],
         [["relay-control","sessionErasureApi","existingSecret"], "", false]]' ;;
    bytes-off) jq -nc '[[["sessions-pipeline","operatorSessionErase","bytes","enabled"], false, false]]' ;;
  esac
}
overlay_from() { jq 'reduce .[] as $s ({}; setpath($s[0]; $s[1]))' <<<"$1"; }
# The keys VALUES must carry once STAGE is done: every switch that is on then
# (the fence always; bytes and the API with their Secret names), then the
# stage's own keys. A later 03/06 upgrades from VALUES without --reuse-values,
# so a VALUES that lacks one (an install enabled by hand, an older VALUES) would
# turn it off there; for the fence that is the unsupported fence removal.
values_settings() { # stage
  local stage="$1" b=0 a=0 out
  { (( BYTES )) && [[ "$stage" != bytes-off ]]; } || [[ "$stage" == bytes ]] && b=1
  { (( API && HANDOFF )) && [[ "$stage" != api-off && "$stage" != bytes-off ]]; } || [[ "$stage" == api ]] && a=1
  out="$(stage_settings fence)"
  if (( b )); then
    out="$(jq -c --argjson x "$(stage_settings bytes)" '. + $x' <<<"$out")"
    # and the Secret data keys the release reads them with: a release on custom
    # keys would otherwise fall back to the chart defaults on a later 03/06
    local keys
    if [[ "$BACKEND" == postgres ]]; then
      keys="$(jq -nc --arg k "$PG_KEY" '[[["sessions-pipeline","operatorSessionErase","bytes","postgresSearch","urlKey"], $k, false]]')"
    elif (( OS_SIGV4 )); then
      keys='[]'
    else
      keys="$(jq -nc --arg u "$OS_USER_KEY" --arg p "$OS_PASS_KEY" '[[["sessions-pipeline","operatorSessionErase","bytes","opensearch","usernameKey"], $u, false],
        [["sessions-pipeline","operatorSessionErase","bytes","opensearch","passwordKey"], $p, false]]')"
    fi
    (( S3_ROLE )) || keys="$(jq -c --arg i "$S3_ID_KEY" --arg s "$S3_SK_KEY" '[[["sessions-pipeline","operatorSessionErase","bytes","s3Credentials","accessKeyIdKey"], $i, false],
      [["sessions-pipeline","operatorSessionErase","bytes","s3Credentials","secretAccessKeyKey"], $s, false]] + .' <<<"$keys")"
    out="$(jq -c --argjson x "$keys" '. + $x' <<<"$out")"
  fi
  if (( a )); then
    local url="$API_URL" live_url; live_url="$(v "$RC.sessionErasureApi.url // \"\"")"
    # an install already on keeps the URL it runs with (--check flags a mismatch)
    [[ "$stage" == api || -z "$live_url" ]] || url="$live_url"
    out="$(jq -c --argjson x "$(API_URL="$url" stage_settings api)" '. + $x' <<<"$out")"
  fi
  [[ "$stage" == fence ]] || out="$(jq -c --argjson x "$(stage_settings "$stage")" '. + $x' <<<"$out")"
  printf '%s\n' "$out"
}
# values_need VALUESFILE SETTINGS: 0 when writing SETTINGS would change the file.
values_need() {
  local copy; copy="$(private_tmp)"; cp "$1" "$copy"
  ( VALUES="$copy"; set_values "$2" ) 2>/dev/null || return 0
  ! cmp -s "$1" "$copy"
}
# check_values_render STAGE VALUESFILE: VALUESFILE renders with the workloads STAGE needs.
check_values_render() {
  local stage="$1" out sum bad_; out="$(private_tmp)"; sum="$(private_tmp)"
  if ! render_values "$2" "$out"; then
    redact < "$out.err" > "$EVID/render-values.err"; grep -v "^Use --debug" "$EVID/render-values.err" | head -n 24 | sed "s/^/    /" || true
    die "VALUES + the $stage keys does not render (above): VALUES has drifted from the release; a later 03 would fail or undo this. Bring VALUES in line first; nothing changed"
  fi
  render_summary "$out" > "$sum"; cp "$sum" "$EVID/render-values-$stage.txt"
  if ! bad_="$(render_expect "$sum" "$stage")"; then
    printf '%s\n' "$bad_" | sed 's/^/    /'
    die "VALUES + the $stage keys renders workloads without what stage $stage needs (above): a later 03/06 from VALUES would undo it. Bring VALUES in line first; nothing changed"
  fi
}

# Render both ways; any refusal stops here (nothing changed yet).
render_checks() { # stage settings overlay
  local stage="$1" settings="$2" overlay="$3" out sum bad_ copy
  [[ "$RCHART" == "$CHART_VERSION" ]] || die "the release runs chart $RCHART but env.sh pins CHART_VERSION $CHART_VERSION: finish that upgrade (03-install.sh) first; this script only adds erase keys to the chart that is running"
  try_pull_chart || die "helm pull $HELM_CHART --version $CHART_VERSION failed"
  collect_caps || die "can't read the cluster's Kubernetes version and API versions (kubectl version, kubectl api-versions): the render check would not see what helm upgrade sees; nothing changed"
  out="$(private_tmp)"; sum="$(private_tmp)"
  if ! render_reuse "$overlay" "$out"; then
    redact < "$out.err" > "$EVID/render-reuse.err"
    grep -v "^Use --debug" "$EVID/render-reuse.err" | head -n 24 | sed "s/^/    /" || true
    die "the chart refuses the deployed values + the $stage keys (above); nothing changed"
  fi
  render_summary "$out" > "$sum"; cp "$sum" "$EVID/render-$stage.txt"
  if ! bad_="$(render_expect "$sum" "$stage")"; then
    printf '%s\n' "$bad_" | sed 's/^/    /'
    die "the rendered workloads are not what stage $stage needs (above); is chart $RCHART too old for operator session erase? nothing changed"
  fi
  ok "chart $RCHART renders the deployed values + the $stage keys, with the expected erase settings per workload"
  # VALUES + every key that is on after this stage must render with the same
  # workloads, or a later 03/06 run would fail, or drop them (the fence included).
  copy="$(private_tmp)"; cp "$VALUES" "$copy"
  ( VALUES="$copy"; set_values "$settings" ) 2>"$out.err" || die "could not write the $stage keys into a copy of VALUES ($(head -c 200 "$out.err")); edit VALUES by hand, nothing changed"
  check_values_render "$stage" "$copy"
  ok "VALUES + the erase keys renders with the same files as 03, with the expected erase settings (a later 03/06 keeps them)"
}

# A stage with nothing to change in the cluster still makes VALUES carry its keys
# (an install enabled by hand, or an older VALUES): render-checked, backup kept.
sync_values() { # stage
  local stage="$1" settings copy bak
  settings="$(values_settings "$stage")"
  if ! values_need "$VALUES" "$settings"; then ok "VALUES already carries the erase keys (a later 03/06 keeps them)"; finish; fi
  log "VALUES lacks erase keys the cluster runs with: writing them (no cluster change)"
  [[ "$RCHART" == "$CHART_VERSION" ]] || die "the release runs chart $RCHART but env.sh pins CHART_VERSION $CHART_VERSION: finish that upgrade (03-install.sh) first"
  try_pull_chart || die "helm pull $HELM_CHART --version $CHART_VERSION failed"
  collect_caps || die "can't read the cluster's Kubernetes version and API versions; VALUES not changed"
  copy="$(private_tmp)"; cp "$VALUES" "$copy"
  ( VALUES="$copy"; set_values "$settings" ) || die "could not write the erase keys into a copy of VALUES; edit VALUES by hand"
  check_values_render "$stage" "$copy"
  bak="$VALUES.erase.$RUN_TS-$$.bak"
  cp "$VALUES" "$bak" && cmp -s "$VALUES" "$bak" || die "could not back up $VALUES; VALUES not changed"
  cp "$copy" "$VALUES" || { cp "$bak" "$VALUES"; die "could not write $VALUES; restored from $bak"; }
  ok "VALUES now carries the erase keys the cluster runs with (backup $bak): a later 03/06 keeps them"
  finish
}

# The deployed receipt readers, from the Deployment summary: prints "OK <what runs>" when every
# relay-control and relay-webapp Deployment of this release finished its rollout and each of
# their images is pinned to a listed digest, else "NO <why>".
receipt_readers_live() {
  jq -r --arg c "$RECEIPT_READERS_CONTROL_DIGESTS" --arg w "$RECEIPT_READERS_WEBAPP_DIGESTS" --arg left "$(unsettled control webapp)" '
    def ok_digests($kind): (if $kind == "control" then $c else $w end) | split(" ") | map(select(. != ""));
    def digest: (capture("@(?<d>sha256:[0-9a-f]{64})$").d) // "";
    [ "control", "webapp" ] as $kinds
    | [ $kinds[] as $k | [ .[] | select(.rr == $k) ] as $ds
        | if ($ds | length) == 0 then "no relay-\(if $k == "control" then "control" else "webapp" end) Deployment in this release"
          else ($ds[] | . as $d
            | if ((.replicas // 0) < 1 or (.available // 0) < 1) then "\(.name) runs no available pod (replicas \(.replicas), available \(.available))"
              elif (.rolled | not) then "\(.name) has not finished its rollout"
              elif $left != "" then "relay-control and relay-webapp do not run only their current rollout (\($left))"
              elif ((.images | length) == 0) then "\(.name) lists no image"
              else (.images[] | select((digest) as $g | ok_digests($k) | index($g) | not)
                    | "\($d.name) runs \(.) (not a listed receipt-reader digest)")
              end)
          end ] as $bad
    | if ($bad | length) == 0
      then "OK " + ([ .[] | select(.rr != "") | "\(.name)=\(.images | unique | join(","))" ] | join(" "))
      else "NO " + ($bad | join("; ")) end' "$DSUM"
}

# compatibleReceiptReaders is never written true silently: the deployed relay-control and
# relay-webapp run the listed receipt-reader digests (receipt_readers_live), or the operator
# confirms (ERASE_RECEIPT_READERS_CONFIRMED=yes or a typed yes; ERASE_CONFIRM=yes does not answer
# this one). Already true in the release: nothing to ask.
receipt_readers_gate() {
  local q="relay-control (with #434, $RECEIPT_READERS_RELAY_CONTROL_COMMIT) and relay-web (with #199, $RECEIPT_READERS_RELAY_WEB_COMMIT) read the cut-1 erasure receipts"
  if vt '.global.operatorSessionErase.compatibleReceiptReaders'; then ok "compatibleReceiptReaders is already true in the release"; return 0; fi
  local got; got="$(receipt_readers_live)" || got="NO can't read the deployed receipt readers"
  if [[ "$got" == OK\ * ]]; then
    ok "the cluster runs the receipt-reader images (${got#OK }): $q; compatibleReceiptReaders: true"; return 0
  fi
  local why="${got#NO }"
  if [[ "${ERASE_RECEIPT_READERS_CONFIRMED:-}" == yes ]]; then info "confirmed by ERASE_RECEIPT_READERS_CONFIRMED=yes ($why): $q"; return 0; fi
  [[ -t 0 ]] || die "compatibleReceiptReaders needs a confirmation ($why): check that $q, then rerun with ERASE_RECEIPT_READERS_CONFIRMED=yes; nothing changed"
  local a; read -r -p "    $why. Do $q? Type yes: " a
  [[ "$a" == yes ]] || die "compatibleReceiptReaders not confirmed; nothing changed"
}
confirm() { # question
  [[ "${ERASE_CONFIRM:-}" == yes ]] && { info "confirmed by ERASE_CONFIRM=yes: $1"; return 0; }
  [[ -t 0 ]] || die "not a terminal: confirm with ERASE_CONFIRM=yes ($1)"
  local a; read -r -p "    $1 Type yes: " a; [[ "$a" == yes ]] || die "not confirmed; nothing changed"
}

record_before() { # stage : Helm revision, chart, configured images and running image IDs (private + evidence)
  local d="$STATE_DIR/session-erase/$RUN_TS-$1-$$"; mkdir -p "$d"; chmod 700 "$STATE_DIR/session-erase" "$d"
  record_release_state "$d/before.txt" "$REV" "$RCHART" "$RSTATUS"
  cp "$d/before.txt" "$EVID/before.txt"
  info "recorded $RECORDED: $d/before.txt"
}

create_api_secret() {
  local f; f="$(private_tmp)"
  openssl rand -hex 32 | tr -d '\n' > "$f"
  [[ "$(wc -c < "$f" | tr -d ' ')" == 64 ]] || die "openssl produced no API secret; nothing created"
  k create secret generic "$ERASE_API_SECRET" --from-file="$API_KEY=$f" >/dev/null || die "could not create Secret $ERASE_API_SECRET"
  : > "$f"
  ok "created Secret $ERASE_API_SECRET ($API_KEY: 64 random hex characters; never printed)"
}
create_s3_secret() {
  local id sk a="" b=""; id="$(private_tmp)"; sk="$(private_tmp)"
  if [[ -t 0 ]]; then
    read -r -p "    Eraser S3 access key ID: " a
    read -r -s -p "    Eraser S3 secret access key (hidden): " b; echo
  else
    IFS= read -r a || true; IFS= read -r b || true
  fi
  [[ "$a" =~ ^[A-Z0-9]{16,128}$ ]] || die "that is not an access key ID; nothing created"
  [[ "$a" == ASIA* ]] && die "that is a temporary (ASIA...) key: it expires and the eraser has no session token. Use the eraser user's long-lived key"
  [[ ${#b} -ge 20 && ! "$b" =~ [[:space:]] ]] || die "the secret access key is empty, too short or has whitespace; nothing created"
  printf '%s' "$a" > "$id"; printf '%s' "$b" > "$sk"; a=""; b=""
  k create secret generic "$ERASE_S3_SECRET" --from-file="$S3_ID_KEY=$id" --from-file="$S3_SK_KEY=$sk" >/dev/null \
    || { : > "$id"; : > "$sk"; die "could not create Secret $ERASE_S3_SECRET"; }
  : > "$id"; : > "$sk"
  ok "created Secret $ERASE_S3_SECRET ($S3_ID_KEY, $S3_SK_KEY; never printed)"
}
create_pg_secret() {
  local f="$STATE_DIR/secret-files/session-erase-search-runtime/$PG_KEY"
  k create secret generic "$ERASE_PG_SECRET" --from-file="$PG_KEY=$f" >/dev/null || die "could not create Secret $ERASE_PG_SECRET"
  ok "created Secret $ERASE_PG_SECRET from $f"
}

# Unauthenticated GET from a Control pod to the ingest erase route: 401 = on and
# authenticating; 501 = the route is off. Proves Control's network path too.
api_probe() {
  local ctrl c pod; ctrl="$(live '[.[] | select(.role == "control") | .name] | first // ""')"
  [[ -n "$ctrl" ]] || { echo "ERROR no relay-control Deployment"; return 0; }
  # a pod proven to be the current rollout's, and its api container
  pod="$(current_pods "$ctrl")"; pod="${pod%% *}"; c="$(live ".[] | select(.name == \"$ctrl\") | .run.container")"
  [[ -n "$pod" && -n "$c" ]] || { echo "ERROR no current relay-control pod with an api container"; return 0; }
  k exec "pod/$pod" -c "$c" -- node -e '
const u = process.env.SESSION_ERASE_API_URL;
if (!u) { console.log("ERROR no SESSION_ERASE_API_URL in this pod"); process.exit(0); }
fetch(u.replace(/\/$/, "") + "/internal/v1/session-erase/organizations/kit-probe/workspaces/kit-probe/sources/kit-probe/sessions/kit-probe", { signal: AbortSignal.timeout(10000) })
  .then(r => console.log("STATUS " + r.status)).catch(e => console.log("ERROR " + String(e).slice(0, 160)));
' 2>&1 | tail -n1
}

# =============================================================================
if [[ "$MODE" == policy ]]; then
  load_release; derive
  print_s3_policy || exit 1
  exit 0
fi
if [[ "$MODE" == iam-policy ]]; then
  load_release; derive
  print_iam_policy || exit 1
  exit 0
fi

load_release; load_live; derive
opensearch_facts; bucket_versioning

if [[ "$MODE" == check ]]; then
  log "Release"
  info "$RELEASE in $NAMESPACE: revision $REV, chart $RCHART, status $RSTATUS"
  [[ "$RSTATUS" == deployed ]] && ok "release status deployed" || bad "release status $RSTATUS: finish or roll back that Helm operation first"
  if [[ "$RCHART" == "${CHART_VERSION:-}" ]]; then ok "chart $RCHART is the one env.sh pins"; else warn "release chart $RCHART, env.sh CHART_VERSION ${CHART_VERSION:-unset}: stages refuse until they match"; fi

  log "Switches (Helm values)"
  info "fence: $( ((FENCE)) && echo ON || echo off)   bytes: $( ((BYTES)) && echo ON || echo off)   ingest API: $( ((API)) && echo ON || echo off)   Control handoff: $( ((HANDOFF)) && echo ON || echo off)"
  info "search backend: $BACKEND ($( ((NATIVE)) && echo nativeConsumer || echo searchIndexer))   Locker: $PROVIDER ${BUCKET:-?} key root $KEYROOT"
  (( API == HANDOFF )) || bad "the ingest API and the Control handoff disagree (one on, one off): the chart needs them together; --stage api or --stage api-off"
  if (( API || HANDOFF || BYTES )) && (( ! FENCE )); then bad "API/bytes on without the fence"; fi
  if (( API )) && (( ! BYTES )); then warn "the API is on without byte deletion: erases fence sessions but do not remove bytes"; fi
  if (( HANDOFF )); then
    [[ "$(v "$RC.sessionErasureApi.url")" == "$API_URL" ]] && ok "Control handoff URL is $API_URL" || bad "Control handoff URL is '$(v "$RC.sessionErasureApi.url")', expected $API_URL"
  fi

  log "Runtime Deployments (env as running)"
  live '.[] | select(.role != "") | "\(.role)\t\(.name)\treplicas \(.replicas) ready \(.ready)\tfence=\(.fence // "")\tapi=\(.api)\tbytes=\(.bytes)\tapiUrl=\(if .apiUrl == "" then "" else "set" end)"' \
    | while IFS= read -r l; do info "$l"; done
  for r in reader consumer ingest control; do
    n="$(role_unrolled "$r")"
    [[ -z "$n" ]] || warn "$r rollout not finished: $n (old pods may still serve the previous settings; a stage counts only finished rollouts)"
  done
  for r in reader consumer ingest; do
    n="$(role_names "$r")"
    if [[ -z "$n" ]]; then (( FENCE )) && bad "no $r Deployment found" || pend "no $r Deployment found (the fence needs one)"; continue; fi
    if role_all "$r" fence; then
      (( FENCE )) && ok "$r ($n) carries SESSION_ERASE_FENCE_ENFORCED=1" || bad "$r ($n) has the fence but the values say off: drift; rerun --stage fence"
    else
      (( FENCE )) && bad "$r ($n) lacks SESSION_ERASE_FENCE_ENFORCED=1 although the values enable it (rollout not finished, or drift)" \
                  || info "$r ($n): no fence yet"
    fi
  done
  n="$(role_unclear reader consumer ingest control)"
  if [[ -n "$n" ]]; then (( FENCE )) && bad "the serving container is not clear, so its settings do not count: $n" || info "the serving container is not clear: $n"; fi
  n="$(unsettled reader consumer ingest control legacy)"   # at zero means gone, terminating pods included
  if [[ -z "$n" ]]; then ok "only pods of the current rollouts run (none terminating, orphaned or left over)"
  elif (( FENCE )); then report bad < <(settled_line reader consumer ingest control legacy)
  else info "not only the current rollouts run: $n"; fi
  if (( FAW )) && [[ -n "$(fw_names)" ]]; then   # the fence counts on the active fence-aware workers too
    n="$(fw_unrolled)"; [[ -z "$n" ]] || warn "fence-aware worker rollout not finished: $n (old, unfenced pods may still write; the fence counts only finished rollouts)"
    n="$(fw_unclear)"; [[ -z "$n" ]] || warn "the worker container of a fence-aware worker is not clear, so its fence does not count: $n"
    n="$(fw_unfenced)"
    if [[ -z "$n" ]]; then ok "fence-aware workers ($(fw_names)) carry SESSION_ERASE_FENCE_ENFORCED=1"
    elif (( FENCE )); then pend "fence-aware workers without SESSION_ERASE_FENCE_ENFORCED=1: $n (--stage fence turns it on: eraseFence.enforced)"
    else info "fence-aware workers ($n): no fence yet"; fi
  fi
  if [[ -n "$(brief_names)" ]]; then   # session-brief: verified from its live state, never assumed
    n="$(brief_missing)"
    if [[ -z "$n" ]]; then ok "session-brief ($(brief_names)) is fenced, qualified and ready"
    elif (( FENCE )); then bad "session-brief ($(brief_names)) runs beside the erase fence without being verified. Missing: $n"
    else info "session-brief ($(brief_names)): not verified to run beside the erase. Missing: $n"; fi
  fi
  if (( BYTES )); then role_all ingest bytes && ok "ingest carries SESSION_ERASE_BYTES_ENABLED=1" || bad "ingest lacks SESSION_ERASE_BYTES_ENABLED although the values enable it"
  else role_none ingest bytes && info "ingest: no byte deletion" || bad "ingest has SESSION_ERASE_BYTES_ENABLED but the values say off: drift"; fi
  if (( API )); then role_all ingest api && ok "ingest carries SESSION_ERASE_API_ENABLED=1" || bad "ingest lacks SESSION_ERASE_API_ENABLED although the values enable it"
  else role_none ingest api && info "ingest: erase API off" || bad "ingest has SESSION_ERASE_API_ENABLED but the values say off: drift"; fi
  cu="$(role_value control apiUrl)"
  if (( HANDOFF )); then [[ -n "$cu" ]] && ok "relay-control carries SESSION_ERASE_API_URL" || bad "relay-control lacks SESSION_ERASE_API_URL although the values enable the handoff"
  else role_none control apiUrl && info "relay-control: no erase handoff" || bad "relay-control has SESSION_ERASE_API_URL but the values say off: drift"; fi
  jobs="$(jq -r 'join(" ")' "$JSUM")"
  [[ -z "$jobs" ]] && ok "no Job carries the fence" || bad "Jobs carry SESSION_ERASE_FENCE_ENFORCED (bootstrap/migration Jobs must not): $jobs"
  if (( API && HANDOFF )); then
    p="$(api_probe)"
    case "$p" in "STATUS 401") ok "unauthenticated call from Control to the erase route is refused (401)" ;;
      *) bad "erase route probe from Control: $p (want STATUS 401)" ;; esac
  fi

  log "Secrets (names and keys only)"
  (( ROLE_SWITCH )) && warn "ERASE_AWS_ROLE_ARN is set but byte deletion is already on with the static S3 key: to move to the eraser role run --stage api-off (if on), --stage bytes-off, then --stage bytes"
  if (( ROLE )); then
    info "eraser role: $ROLE_ARN ($(role_scope))"
    if (( BYTES )); then
      live_role_settings_match && ok "ingest carries SESSION_ERASE_AWS_ROLE_ARN and the release's S3/OpenSearch modes" \
        || bad "byte deletion is on in role mode but the ingest does not run SESSION_ERASE_AWS_ROLE_ARN=$ROLE_ARN with the release's S3/OpenSearch modes (rerun --stage bytes)"
      role_probe
    fi
  fi
  for s in "API:$ERASE_API_SECRET:$API_KEY" "$( ((S3_ROLE)) || echo "S3:$ERASE_S3_SECRET:$S3_ID_KEY $S3_SK_KEY")" \
           "$( [[ "$BACKEND" == postgres ]] && echo "Postgres search:$ERASE_PG_SECRET:$PG_KEY" || { ((OS_SIGV4)) || echo "OpenSearch:${ERASE_OPENSEARCH_SECRET:-<unset>}:$OS_USER_KEY $OS_PASS_KEY"; })"; do
    [[ -n "$s" ]] || continue
    what="${s%%:*}"; rest="${s#*:}"; name="${rest%%:*}"; keys="${rest#*:}"
    if [[ "$name" == "<unset>" ]]; then st="unset"; else
      # shellcheck disable=SC2086
      st="$(secret_state "$name" $keys)"; fi
    info "$what Secret $name ($keys): $st"
    case "$what:$st" in
      API:present) api_secret_ok && ok "API Secret value is 32+ characters, no whitespace" || bad "API Secret value is shorter than 32 characters or has whitespace" ;;
      API:missing) if (( API || HANDOFF )); then bad "the API is on but Secret $name is missing"; fi ;;
      S3:present) if (( BYTES )); then
                    case "$(s3_key_kind)" in
                      long-lived) ok "S3 eraser Secret holds a long-lived access key ID" ;;
                      temporary) bad "byte deletion is on but the S3 eraser Secret holds a temporary (ASIA...) key: it expires and the eraser has no session token" ;;
                      *) bad "byte deletion is on but $S3_ID_KEY in the S3 eraser Secret is not an access key ID" ;;
                    esac
                  fi ;;
      S3:*) if (( BYTES )); then bad "byte deletion is on but the S3 eraser Secret is $st"; fi ;;
      "Postgres search:present"|"OpenSearch:present") ;;
      "Postgres search:"*|"OpenSearch:"*) if (( BYTES )); then bad "byte deletion is on but the $what eraser Secret is $st: the next ingest restart can't load it"; fi ;;
    esac
  done
  if [[ "$BACKEND" == opensearch ]]; then
    info "OpenSearch FGAC: $FGAC, internal user DB: $INTERNAL_DB"
    if [[ "$FGAC" == false ]] && (( ! OS_SIGV4 )); then warn "IAM/SigV4-only OpenSearch: no basic-auth eraser user is possible; on EKS Pod Identity use role mode (ERASE_AWS_ROLE_ARN, --print-iam-policy), otherwise erase stays off on this install"; fi
  fi
  info "Locker bucket versioning: $VERSIONING"
  if (( FAW )); then
    # this check does not read the live eraser IAM policy (update.sh --check compares the role);
    # outside FAW it reads no bucket settings at all (--print-iam-policy/--print-s3-policy do)
    bucket_kms
    case "$KMS_STATE" in
      cmk) warn "Locker bucket default encryption is SSE-KMS with customer managed key $KMS_ARN: the eraser $( ((S3_ROLE)) && echo role || echo "IAM user") needs kms:GenerateDataKey and kms:Decrypt on it (UseSessionBucketKmsKey in --print-$( ((S3_ROLE)) && echo iam || echo s3)-policy), and the key policy must allow it unless it delegates to IAM. Not compared with the live policy here" ;;
      unknown) warn "KMS key of the Locker bucket not decided ($KMS_WHY): with SSE-KMS and a customer managed key the eraser needs kms:GenerateDataKey and kms:Decrypt on it (--print-iam-policy or --print-s3-policy shows the statement to add by hand)" ;;
    esac
    if [[ "$KMS_STATE" == cmk ]]; then warn "with the fence-aware workers the fence and bytes stages still refuse an aws:kms bucket (infra#730): the KMS grant serves erase without them"; fi
  fi
  if (( FAW )); then   # --check reads no database, so it can't say: a local record is a hint, none is not a "no"
    if [[ -f "$WT_DONE" ]]; then n="this machine recorded it as selected ($WT_DONE: $(head -n1 "$WT_DONE")), but a database restore since then would undo it"
    else n="this machine has no record of it ($WT_DONE), which does not mean it is not selected: another machine may have done it"; fi
    report pend <<<"UNKNOWN worker transition (one-time owner operation): $n. --check does not read the database :: to prove it, run bash 08-session-erase.sh --stage fence: with the fence on, it reads the database in a read-only Job, changes nothing if the transition is selected, and asks before it selects one. --stage bytes and --stage api read it too and refuse without it"
  fi

  log "VALUES (what a later 03/06 deploys)"
  if placeholder "${VALUES:-}" || [[ ! -f "${VALUES:-}" ]]; then
    if (( FENCE )); then warn "VALUES not set or not found: can't check that a later 03/06 keeps the erase keys"; else info "VALUES not checked (nothing is on)"; fi
  elif (( FENCE )); then
    cur=fence; (( BYTES )) && cur=bytes; (( API && HANDOFF )) && cur=api
    if values_need "$VALUES" "$(values_settings "$cur")"; then
      bad "VALUES lacks erase keys the release runs with: a later 03/06 (no --reuse-values) would turn them off, the fence included :: rerun bash 08-session-erase.sh --stage $cur (it writes them into VALUES, no cluster change)"
    else ok "VALUES carries every erase key that is on (a later 03/06 keeps them)"; fi
  else info "nothing is on; VALUES needs no erase keys"; fi

  log "Next stage"
  NEXT=""
  if (( ! FENCE )) || ! fence_live_ok; then NEXT=fence
  elif (( ! BYTES )); then NEXT=bytes
  elif (( ! API || ! HANDOFF )); then NEXT=api; fi
  if [[ -z "$NEXT" ]]; then ok "all three stages are on"
  else
    info "next: bash 08-session-erase.sh --stage $NEXT"
    REQ="$(private_tmp)"
    case "$NEXT" in
      fence) fence_prereqs > "$REQ" ;;
      bytes) bytes_prereqs > "$REQ" ;;
      api)   api_prereqs > "$REQ" ;;
    esac
    report pend < "$REQ"
    if [[ "$NEXT" == bytes ]] && (( ROLE )) && grep -q "^NO " "$REQ"; then role_instructions; fi
    if [[ "$NEXT" == bytes ]] && (( ! S3_ROLE )) && [[ "$(secret_state "$ERASE_S3_SECRET" "$S3_ID_KEY" "$S3_SK_KEY")" != present ]]; then s3_instructions; fi
    if try_pull_chart && collect_caps; then
      ov="$(private_tmp)"; o="$(private_tmp)"
      overlay_from "$(stage_settings "$NEXT")" > "$ov"
      if render_reuse "$ov" "$o"; then ok "the chart accepts the deployed values + the $NEXT keys"
      else pend "the chart refuses the $NEXT keys with the deployed values (it lists every problem):"; redact < "$o.err" | grep -v '^Use --debug' | head -n 24 | sed 's/^/          /' || true; fi
    else warn "render check skipped (chart $CHART_VERSION not pullable or not the running chart, or the cluster's version/API versions unreadable)"; fi
  fi
  info "Rollback: --stage api-off, then --stage bytes-off. Never remove the fence once an erase exists."
  finish
fi

# ============================== stages =======================================
log "Stage $STAGE: preflight (read-only)"
state_dir_private
[[ "$RSTATUS" == deployed ]] || die "release $RELEASE is $RSTATUS: finish or roll back that Helm operation first"
# (jq's // treats false as missing, so compare with false explicitly)
[[ "$(v '.components.sessionsPipeline != false')" == true && "$(v '.components.control != false')" == true ]] \
  || die "operator session erase needs components.sessionsPipeline and components.control"
REQ="$(private_tmp)"
# The live Jobs come first: also before an "already on" answer, and before any Job of this script.
# A rollback never waits for them.
jobs_line > "$REQ"
case "$STAGE" in
  *-off) if grep -q '^NO ' "$REQ"; then line="$(sed -n 's/^NO //p' "$REQ")"; warn "${line%% :: *} (the rollback goes on)"; fi ;;
  *) report bad < "$REQ"
     (( FAILS == 0 )) || die "stage $STAGE refused: the live Jobs are not shown to be free of the fence (above); nothing changed" ;;
esac
# "Already done" means done in the serving pods (finished rollouts), and even then
# the run still makes VALUES carry the keys (sync_values), so a later 03/06 can't
# drop them. A half-finished rollout is not "done": the stage runs again (the
# upgrade is idempotent) and waits for it.
case "$STAGE" in
  fence)
    # FAW: "already on" also needs the fence-aware keys live (the ingest carries the worker
    # transition env); otherwise the upgrade below applies them first, then selects.
    if (( FENCE )) && fence_live_ok && { (( ! FAW )) || role_all ingest transition; }; then
      ok "the fence is already on everywhere (every rollout finished); no cluster change"
      if (( FAW )); then worker_transition_select; fi   # once, if an earlier fence run could not
      sync_values fence
    fi
    (( ! API && ! BYTES && ! HANDOFF )) || die "API or bytes is on without a verified fence: send the output of --check to Agent Relay support"
    fence_prereqs > "$REQ" ;;
  bytes)
    (( ROLE_SWITCH )) && die "byte deletion is already on with the static S3 key and ERASE_AWS_ROLE_ARN is set: switch with --stage api-off (if on), --stage bytes-off, then --stage bytes; nothing changed"
    if (( FENCE && BYTES )) && fence_live_ok && role_all ingest bytes && live_role_settings_match \
      && { (( ! ROLE )) || [[ "$(role_probe_state)" == assumed ]]; }; then worker_transition_required; ok "byte deletion is already on (every rollout finished); no cluster change"; sync_values bytes; fi
    bytes_prereqs > "$REQ" ;;
  api)
    # The database blockers first: "already on" is not success while every delete would fail.
    DBREQ="$(private_tmp)"; erase_db_prereqs > "$DBREQ"
    if (( FENCE && BYTES && API && HANDOFF )) && fence_live_ok && role_all ingest api && role_rolled control \
      && [[ "$(role_value control apiUrl)" == "$API_URL" ]] \
      && live_role_settings_match && { (( ! ROLE )) || [[ "$(role_probe_state)" == assumed ]]; }; then
      report bad < "$DBREQ"
      (( FAILS == 0 )) || die "the API and the Control handoff are on, but the erase runtime refuses deletes: $FAILS database blocker(s) above. Fix them (each has its fix line), then rerun --stage api"
      worker_transition_required
      ok "the API and the Control handoff are already on (every rollout finished); no cluster change"; sync_values api
    fi
    { api_prereqs; cat "$DBREQ"; } > "$REQ" ;;
  api-off)
    if (( ! API && ! HANDOFF )) && api_live_off; then ok "the API and the handoff are already off in every serving pod; no cluster change"; sync_values api-off; fi
    echo "OK the fence stays on; byte deletion stays $( ((BYTES)) && echo on || echo off)" > "$REQ" ;;
  bytes-off)
    if (( ! BYTES )) && role_none ingest bytes && role_rolled ingest; then ok "byte deletion is already off in every serving pod; no cluster change"; sync_values bytes-off; fi
    { if (( API || HANDOFF )); then echo "NO the API/handoff is still on in the values :: run --stage api-off first (the rollback order is API, then bytes)"
      elif ! api_live_off; then
        echo "NO the erase API is still served: an ingest or relay-control pod still runs it, or their rollout has not finished ($(role_unrolled ingest) $(role_unrolled control) $(unsettled ingest control)) :: rerun --stage api-off and let it finish (kubectl -n $NAMESPACE rollout status deploy/<name>), then bytes-off"
      else echo "OK the API and the handoff are off in every serving pod; the fence stays on"; fi; } > "$REQ" ;;
esac
report bad < "$REQ"
if [[ "$STAGE" == bytes ]] && grep -q "^NO S3 eraser Secret" "$REQ"; then s3_instructions; fi
if [[ "$STAGE" == bytes ]] && (( ROLE )) && grep -q "^NO " "$REQ"; then role_instructions; fi
(( FAILS == 0 )) || die "stage $STAGE refused: $FAILS unmet requirement(s) above; nothing changed"
case "$STAGE" in bytes|api) worker_transition_required ;; esac

SETTINGS="$(stage_settings "$STAGE")"; VSETTINGS="$(values_settings "$STAGE")"
OVERLAY="$EVID/erase-$STAGE-values.json"
overlay_from "$SETTINGS" > "$OVERLAY"
info "keys this stage sets (no secret values): $(jq -c . "$OVERLAY")"
render_checks "$STAGE" "$VSETTINGS" "$OVERLAY"

if [[ "$STAGE" == fence ]] && (( FAW )); then receipt_readers_gate; fi
case "$STAGE" in
  fence) confirm "PostgreSQL (RDS) has a fresh snapshot (its identifier written down; this script does not record it), the Locker bucket is versioned, and async admission work and direct-upload grants are drained?" ;;
  bytes) confirm "PostgreSQL has a fresh snapshot (identifier written down)? From now on an erase removes Locker object versions and search rows for good." ;;
  api)   confirm "Enable the operator erase API and the Control handoff? Workspace owners can then hard-delete sessions." ;;
  *)     confirm "Roll back ($STAGE)? The fence stays on." ;;
esac

log "Backups (private)"
set +e; backup_secrets "before-08-$STAGE"; brc=$?; set -e
(( brc == 0 )) || die "no verified backup of the install Secrets: not changing anything"
record_before "$STAGE"

if [[ "$STAGE" == bytes ]]; then
  (( S3_ROLE )) || [[ "$(secret_state "$ERASE_S3_SECRET" "$S3_ID_KEY" "$S3_SK_KEY")" == present ]] || create_s3_secret
  if [[ "$BACKEND" == postgres && "$(secret_state "$ERASE_PG_SECRET" "$PG_KEY")" == missing ]]; then create_pg_secret; fi
fi
if [[ "$STAGE" == api && "$(secret_state "$ERASE_API_SECRET" "$API_KEY")" == missing ]]; then
  need openssl; create_api_secret
  api_secret_ok || die "the new API Secret does not read back as 32+ characters"
fi

log "helm upgrade --reuse-values (chart $RCHART, only the $STAGE keys)"
RUNBAK="$VALUES.erase.$RUN_TS-$$.bak"
cp "$VALUES" "$RUNBAK.part" && cmp -s "$VALUES" "$RUNBAK.part" && mv -f "$RUNBAK.part" "$RUNBAK" \
  || { rm -f "$RUNBAK.part"; die "could not back up $VALUES; nothing changed"; }
# Until helm succeeds, any exit puts VALUES back; afterwards VALUES keeps the keys.
# A failed upgrade that may have changed workloads keeps them too (below).
on_exit '[[ "${ERASE_APPLIED:-0}" == 1 || ! -f "$RUNBAK" ]] || cp "$RUNBAK" "$VALUES"'
set_values "$VSETTINGS" || die "could not write the keys into VALUES; nothing changed"
RAW="$(private_tmp)"
set +e
helm --kube-context "$KUBE_CONTEXT" upgrade "$RELEASE" "$CHART_DIR" -n "$NAMESPACE" --reuse-values -f "$OVERLAY" > "$RAW" 2>&1; urc=$?
set -e
# shellcheck disable=SC2034  # read by the on_exit handler above
(( urc != 0 )) || ERASE_APPLIED=1
redact < "$RAW" > "$EVID/helm-upgrade.txt" || true
if (( urc != 0 )); then
  tail -n 8 "$EVID/helm-upgrade.txt" | sed 's/^/    /'
  # Helm can fail after it applied the new manifests (a failed hook, a timeout):
  # put VALUES back only when Helm confirms no new revision exists. Otherwise the
  # cluster may already run the stage's keys (for the fence: may already protect
  # an erase), so VALUES keeps them and the operator reconciles first.
  now="$(private_tmp)"; nrev=""; nst=""
  if read_json History "$now" /dev/null helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" history "$RELEASE" --max 1 -o json; then
    nrev="$(jq -r '.[0].revision' "$now")"; nst="$(jq -r '.[0].status' "$now")"
  fi
  if [[ "$nrev" == "$REV" ]]; then die "helm upgrade failed before any new revision (still revision $REV); VALUES restored from $RUNBAK"; fi
  # shellcheck disable=SC2034  # read by the on_exit handler above
  ERASE_APPLIED=1
  die "helm upgrade failed, and the release is now at revision ${nrev:-unknown} (${nst:-status unreadable}; was $REV): workloads may already run the $STAGE keys. VALUES KEEPS them (previous VALUES: $RUNBAK). Run bash 08-session-erase.sh --check, reconcile the release and VALUES (rerun --stage $STAGE once the cause is fixed) before any 03/06 run; never roll back the fence"
fi
ok "helm upgrade done (was revision $REV; VALUES keeps the keys, backup $RUNBAK)"

log "Verify"
TIMEOUT="${ERASE_ROLLOUT_TIMEOUT:-10m}"
ORDER="reader consumer ingest"
case "$STAGE" in api|api-off) ORDER="$ORDER control" ;; esac
for r in $ORDER; do
  for d in $(role_names "$r"); do
    if k rollout status "deploy/$d" --timeout="$TIMEOUT" >/dev/null 2>&1; then ok "$r $d rolled out"
    else bad "$r $d did not finish rolling out in $TIMEOUT (kubectl -n $NAMESPACE describe deploy/$d)"; fi
  done
done
if (( FAW )); then   # the fenced bob-costas/referee too: no old, unfenced worker pod may still write
  for d in $(fw_names); do
    if k rollout status "deploy/$d" --timeout="$TIMEOUT" >/dev/null 2>&1; then ok "fence-aware worker $d rolled out"
    else bad "fence-aware worker $d did not finish rolling out in $TIMEOUT (kubectl -n $NAMESPACE describe deploy/$d)"; fi
  done
fi
BRIEFS="$(brief_names)"
for d in $BRIEFS; do
  k rollout status "deploy/$d" --timeout="$TIMEOUT" >/dev/null 2>&1 || true   # judged by brief_missing below
done
load_live
# What this stage needs settled, and what it only reports (a rollback does its work regardless).
case "$STAGE" in fence|bytes) NEED="reader consumer ingest legacy" ;; api) NEED="reader consumer ingest control legacy" ;;
  api-off) NEED="ingest control" ;; *) NEED="ingest" ;; esac
# A replaced pod terminates after its rollout is done: let it finish (a read-only wait), then look again.
LEFT="$(jq -r --arg want "$NEED" '($want | split(" ")) as $w | [.items[] | . as $i | select(.kind == "terminating" and ($w | index($i.role)) != null) | "pod/" + .pod] | join(" ")' "$SETTLE")"
if [[ -n "$LEFT" ]]; then
  info "waiting for replaced pods to finish: $LEFT"
  for d in $LEFT; do k wait --for=delete "$d" --timeout="$TIMEOUT" >/dev/null 2>&1 || true; done   # judged by settled_line below
  load_live
fi
for r in reader consumer ingest; do
  role_all "$r" fence && ok "$r carries SESSION_ERASE_FENCE_ENFORCED=1" || bad "$r lacks SESSION_ERASE_FENCE_ENFORCED=1"
done
n="$(role_unclear reader consumer ingest control)"
[[ -z "$n" ]] || bad "the serving container is not clear, so its settings do not count: $n"
for r in $NEED; do
  [[ "$r" != legacy ]] || continue
  n="$(role_unrolled "$r")"; [[ -z "$n" ]] || bad "$r rollout not finished: $n"
done
# shellcheck disable=SC2086  # one role per word
report bad < <(settled_line $NEED)
case "$STAGE" in *-off) n="$(unsettled reader consumer legacy)"; [[ -z "$n" ]] || warn "not only the current rollouts run: $n" ;; esac
if (( FAW )) && [[ -n "$(fw_names)" ]]; then
  n="$(fw_unclear)"; [[ -z "$n" ]] || bad "the worker container of a fence-aware worker is not clear: $n"
  n="$(fw_unfenced)"; u="$(fw_unrolled)"
  if [[ -z "$n" ]]; then ok "fence-aware workers ($(fw_names)) carry SESSION_ERASE_FENCE_ENFORCED=1"; else bad "fence-aware workers lack SESSION_ERASE_FENCE_ENFORCED=1: $n"; fi
  [[ -z "$u" ]] || bad "fence-aware worker rollout not finished (old pods still run): $u"
fi
if [[ -n "$BRIEFS$(brief_names)" ]]; then   # still every condition after the upgrade
  n="$(brief_missing)"
  if [[ -z "$n" ]]; then ok "session-brief ($(brief_names)) is fenced, qualified and ready"
  else
    # a rollback stage did its work; the brief worker is still reported
    case "$STAGE" in *-off) warn "session-brief is not verified to run beside the erase fence. Missing: $n" ;;
      *) bad "session-brief is not verified to run beside the erase. Missing: $n" ;; esac
  fi
fi
if [[ "$(jq 'length' "$JSUM")" == 0 ]]; then ok "no Job carries the fence"
else
  n="Jobs carry the fence: $(jq -r 'join(" ")' "$JSUM")"
  case "$STAGE" in *-off) warn "$n" ;; *) bad "$n" ;; esac   # a rollback stage did its work
fi
case "$STAGE" in
  bytes)
    role_all ingest bytes && ok "ingest carries SESSION_ERASE_BYTES_ENABLED=1" || bad "ingest lacks SESSION_ERASE_BYTES_ENABLED=1"
    if (( ROLE )); then
      [[ "$(live '[.[] | select(.role == "ingest") | .roleArn] | unique | join(" ")')" == "$ROLE_ARN" ]] \
        && ok "ingest carries the eraser role $ROLE_ARN" || bad "ingest does not carry SESSION_ERASE_AWS_ROLE_ARN=$ROLE_ARN"
    fi
    if (( S3_ROLE )); then
      [[ "$(live '[.[] | select(.role == "ingest") | "\(.s3Auth) \(.s3Secret)"] | unique | join(",")')" == "role " ]] \
        && ok "ingest signs S3 with the eraser role (no static key)" || bad "ingest does not carry SESSION_ERASE_S3_AUTH=role without a static key"
    else
      [[ "$(live '[.[] | select(.role == "ingest") | .s3Secret] | unique | join(" ")')" == "$ERASE_S3_SECRET" ]] \
        && ok "ingest reads the S3 key from Secret $ERASE_S3_SECRET" || bad "ingest does not reference Secret $ERASE_S3_SECRET for the S3 key"
    fi
    if (( OS_SIGV4 )); then
      [[ "$(live '[.[] | select(.role == "ingest") | "\(.osAuth) \(.osSecret)"] | unique | join(",")')" == "sigv4 " ]] \
        && ok "ingest signs OpenSearch with the eraser role (SigV4, no basic-auth user)" || bad "ingest does not carry SESSION_ERASE_OPENSEARCH_AUTH=sigv4"
    fi
    (( ROLE )) && role_probe
    info "Prove it on a test session: erase one through the API (after --stage api) and check its Locker versions"
    info "and search rows are gone while the erase receipt stays (docs/operator-session-erase-upgrade.md, Roll out 4)." ;;
  api)
    role_all ingest api && ok "ingest carries SESSION_ERASE_API_ENABLED=1" || bad "ingest lacks SESSION_ERASE_API_ENABLED=1"
    [[ "$(role_value control apiUrl)" == "$API_URL" ]] \
      && ok "relay-control calls $API_URL" || bad "relay-control does not carry SESSION_ERASE_API_URL=$API_URL"
    # the API rollout replaced the ingest pods: they run the release's eraser settings and assume the role
    live_role_settings_match && ok "ingest runs the release's eraser role and store modes" \
      || bad "ingest does not run the release's eraser role and store modes (rerun --stage bytes)"
    (( ROLE )) && role_probe
    p="$(api_probe)"
    [[ "$p" == "STATUS 401" ]] && ok "an unauthenticated erase call from Control is refused (401): the route is on and authenticating" \
      || bad "erase route probe from Control: $p (want STATUS 401)" ;;
  api-off)
    role_none ingest api && ok "ingest: erase API off" || bad "ingest still carries SESSION_ERASE_API_ENABLED"
    role_none control apiUrl && ok "relay-control: handoff off" || bad "relay-control still carries SESSION_ERASE_API_URL" ;;
  bytes-off)
    role_none ingest bytes && ok "ingest: byte deletion off" || bad "ingest still carries SESSION_ERASE_BYTES_ENABLED" ;;
esac
# Fence-aware workers: the one-time worker transition, now that the fence and the ingest env are live.
if [[ "$STAGE" == fence ]] && (( FAW && FAILS == 0 )); then worker_transition_select; fi
case "$STAGE" in
  fence) info "Next (when ready): bash 08-session-erase.sh --stage bytes" ;;
  bytes) info "Next (when ready): bash 08-session-erase.sh --stage api" ;;
  api) info "Done. Rollback order if ever needed: --stage api-off, then --stage bytes-off (the fence stays)." ;;
esac
finish
