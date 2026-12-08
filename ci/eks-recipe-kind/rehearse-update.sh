#!/usr/bin/env bash
# DRAFT (prestage, never run yet: Docker was not running when it was written).
#
# Rehearse the EKS recipe's one-command path on a local kind cluster:
#
#   bash update.sh <version> --create-eraser-role
#
# with every AWS call answered by a local, logging stub and every GitHub
# download served from this checkout. Nothing here reaches AWS or GitHub:
#   - `aws` is a PATH shim (fail closed: an unknown subcommand exits 99), and
#     AWS_CONFIG_FILE / AWS_SHARED_CREDENTIALS_FILE point at /dev/null with no
#     AWS_* credentials, so even a real aws binary would have no identity;
#   - `curl` is a PATH shim that maps raw.githubusercontent.com and the GitHub
#     release-download URLs to files under $WORK and refuses everything else;
#   - the chart is packaged from this checkout and pushed to a local OCI
#     registry (localhost:5001) that the kind node also pulls from.
#
# What it proves (asserted at the end): the chart renders and installs with the
# release defaults; 09 upgrades; update.sh picks the fence-aware path from
# `helm show values` (fenceCapableWorkerDigests); hoopdb-indexer goes to 0 while
# bob-costas and referee keep running with SESSION_ERASE_FENCE_ENFORCED=1; the
# ingest edge gets SESSION_ERASE_WORKER_TRANSITION=1 and
# SESSION_ERASE_UNVERIFIED_OUTCOME=1; 08 runs fence, bytes and api in order and
# --check ends "all three stages are on"; 07 passes with --no-edge; the IAM
# calls --create-eraser-role makes (logged by the stub) are the expected ones.
# What it cannot prove: real IAM (trust, policies, Pod Identity), S3 bucket
# versioning/lifecycle/encryption, the RDS snapshot, OpenSearch FGAC, and that
# the services image really honours the fence (see RELEASE_PRESTAGE.md).
#
#   bash ci/eks-recipe-kind/rehearse-update.sh                 # create, run, delete
#   KEEP_CLUSTER=1 bash ci/eks-recipe-kind/rehearse-update.sh  # keep for inspection
#   SERVICES_IMAGE=<repo>@sha256:<digest> ...                  # the services image to run
#
# SERVICES_IMAGE defaults to the release's placeholder replaced by the current
# public services image (ghcr.io/agentworkforce/sessions-pipeline@sha256:459104bc...),
# which runs migrations but is NOT fence-capable: with it the rehearsal proves the
# install and recipe mechanics only. Set it to the fence-capable build once it exists.
#
# Needs docker, kind, kubectl, helm, jq, yq, python3, openssl, crane (or skopeo).
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO="$(pwd)"
CLUSTER="${CLUSTER:-ar-erase-rehearsal}"
CTX="kind-$CLUSTER"
NS=agent-relay
# shellcheck disable=SC2034  # read by the env.sh step 5 writes
RELEASE=agent-relay
REG_NAME="${REG_NAME:-kind-registry}"; REG_PORT="${REG_PORT:-5001}"; REG="localhost:$REG_PORT"
TO="${TO:-2026.12.9}"                 # the target release version (the placeholder release)
FROM_VERSION="${FROM_VERSION:-2026.12.8}"
PLACEHOLDER_SVC="sha256:feedfeedfeedfeedfeedfeedfeedfeedfeedfeedfeedfeedfeedfeedfeedfeed"
PLACEHOLDER_RC="sha256:c0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0dec0de"
PLACEHOLDER_RW="sha256:beefbeefbeefbeefbeefbeefbeefbeefbeefbeefbeefbeefbeefbeefbeefbeef"
SERVICES_IMAGE="${SERVICES_IMAGE:-ghcr.io/agentworkforce/sessions-pipeline@sha256:459104bc432c96e475352e5147e0aaeabd53f51681d4ed8e05119e8406feda7f}"
RELAY_CONTROL_IMAGE="${RELAY_CONTROL_IMAGE:-ghcr.io/agentworkforce/relay-control@sha256:19f50008914e4d00a0db4665be6042ecf791356818148ac25dd00810ab48b886}"
RELAY_WEBAPP_IMAGE="${RELAY_WEBAPP_IMAGE:-ghcr.io/agentworkforce/relay-webapp@sha256:da0cc80476eac734299c0c6ceb94e2bca7dae7913cce56a8ca8592cf086dd02e}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ar-erase-rehearsal.XXXXXX")"; chmod 700 "$WORK"
KIT="$REPO/scripts/selfhost/recipes/eks-rds-okta"
pass=0
ok()   { pass=$((pass + 1)); printf 'ok %d - %s\n' "$pass" "$*"; }
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
k()    { kubectl --context "$CTX" -n "$NS" "$@"; }
cleanup() {
  docker rm -fv ar-rehearsal-pg >/dev/null 2>&1 || true
  if [[ "${KEEP_CLUSTER:-0}" != 1 ]]; then kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true; fi
  [[ "${KEEP_WORK:-0}" == 1 ]] && echo "work dir kept: $WORK" || rm -rf "$WORK"
}
trap cleanup EXIT
for t in docker kind kubectl helm jq yq python3 openssl; do command -v "$t" >/dev/null || fail "$t is not installed"; done
command -v crane >/dev/null || command -v skopeo >/dev/null || fail "crane or skopeo is needed to copy images by digest"
docker info >/dev/null 2>&1 || fail "docker is not running"

# --- 0. No cloud: credentials off, aws and curl shims first on PATH ------------------
unset AWS_PROFILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE
export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_EC2_METADATA_DISABLED=true
SHIM="$WORK/bin"; mkdir -p "$SHIM" "$WORK/aws" "$WORK/raw" "$WORK/releases"
REAL_CURL="$(command -v curl)"
cat > "$SHIM/aws" <<'PY'
#!/usr/bin/env python3
"""Stub AWS CLI for the kind rehearsal: canned answers, every call logged, unknown calls refused."""
import json, os, sys
st = os.environ["AWS_STUB_DIR"]; args = sys.argv[1:]
open(os.path.join(st, "calls.log"), "a").write(" ".join(args) + "\n")
acct = "111122223333"
def arg(name, default=""):
    return args[args.index(name) + 1] if name in args else default
def out(obj): print(json.dumps(obj) if not isinstance(obj, str) else obj); sys.exit(0)
roles_f = os.path.join(st, "roles.json")
roles = json.load(open(roles_f)) if os.path.exists(roles_f) else {}
def save(): json.dump(roles, open(roles_f, "w"))
cmd = tuple(a for a in args[:2])
if cmd == ("sts", "get-caller-identity"): out({"Account": acct, "Arn": f"arn:aws:iam::{acct}:role/rehearsal-admin", "UserId": "AROAREHEARSAL"})
if cmd == ("rds", "describe-db-snapshots"):
    out("available\trehearsal-db" if "--output" in args and arg("--output") == "text" else {"DBSnapshots": [{"Status": "available", "DBInstanceIdentifier": "rehearsal-db"}]})
if cmd == ("rds", "describe-db-instances"): out("rehearsal-db")
if cmd in (("rds", "describe-db-cluster-snapshots"), ("rds", "describe-db-clusters")): out("None")
if cmd == ("eks", "list-pod-identity-associations"):
    out({"associations": [{"serviceAccount": "agent-relay-ingest-edge", "associationId": "a-ingest"}]})
if cmd == ("eks", "describe-pod-identity-association"):
    out({"association": {"roleArn": f"arn:aws:iam::{acct}:role/agent-relay-ingest"}})
if cmd == ("opensearch", "describe-domain"):
    out({"DomainStatus": {"AdvancedSecurityOptions": {"Enabled": False}, "Endpoint": "search.invalid"}})
if cmd[0] == "s3api" and cmd[1].startswith("get-bucket-"):
    if cmd[1] == "get-bucket-versioning": out({"Status": "Enabled"})
    if cmd[1] == "get-bucket-lifecycle-configuration": out({"Rules": [{"ID": "rehearsal", "Status": "Enabled", "Filter": {"Prefix": ""}, "NoncurrentVersionExpiration": {"NoncurrentDays": 1}}]})
    if cmd[1] == "get-bucket-encryption": out({"ServerSideEncryptionConfiguration": {"Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]}})
if cmd[0] == "iam":
    name = arg("--role-name")
    if cmd[1] == "get-role":
        if name not in roles: print("An error occurred (NoSuchEntity) when calling the GetRole operation", file=sys.stderr); sys.exit(254)
        out({"Role": roles[name]["role"]})
    if cmd[1] == "create-role":
        doc = arg("--assume-role-policy-document")
        roles[name] = {"role": {"RoleName": name, "Arn": f"arn:aws:iam::{acct}:role/{name}", "AssumeRolePolicyDocument": json.loads(doc) if doc.startswith("{") else {}}, "inline": {}}
        save(); out({"Role": roles[name]["role"]})
    if cmd[1] == "update-assume-role-policy": roles[name]["role"]["AssumeRolePolicyDocument"] = json.loads(arg("--policy-document")); save(); sys.exit(0)
    if cmd[1] == "put-role-policy":
        roles.setdefault(name, {"role": {"RoleName": name, "Arn": f"arn:aws:iam::{acct}:role/{name}"}, "inline": {}})
        roles[name]["inline"][arg("--policy-name")] = json.loads(arg("--policy-document")); save(); sys.exit(0)
    if cmd[1] == "list-role-policies": out({"PolicyNames": sorted(roles.get(name, {}).get("inline", {}))})
    if cmd[1] == "get-role-policy": out({"PolicyDocument": roles[name]["inline"][arg("--policy-name")]})
    if cmd[1] == "list-attached-role-policies": out({"AttachedPolicies": []})
    if cmd[1] == "tag-role": sys.exit(0)
print(f"aws stub: refusing unexpected call: aws {' '.join(args)}", file=sys.stderr); sys.exit(99)
PY
cat > "$SHIM/curl" <<SH
#!/usr/bin/env bash
# curl shim: GitHub raw and release-download URLs come from \$WORK; anything else is refused.
args=(); for a in "\$@"; do
  case "\$a" in
    https://raw.githubusercontent.com/AgentWorkforce/infra/*) a="file://$WORK/raw/\${a#https://raw.githubusercontent.com/AgentWorkforce/infra/}" ;;
    https://github.com/AgentWorkforce/infra/releases/download/*) a="file://$WORK/releases/\${a#https://github.com/AgentWorkforce/infra/releases/download/}" ;;
    http://*|https://*) echo "curl shim: refusing \$a" >&2; exit 7 ;;
  esac; args+=("\$a"); done
exec "$REAL_CURL" "\${args[@]}"
SH
chmod +x "$SHIM/aws" "$SHIM/curl"
export PATH="$SHIM:$PATH" AWS_STUB_DIR="$WORK/aws"
ok "aws and curl shims installed; no AWS credentials in this environment"

# --- 1. kind + local registry ------------------------------------------------------------
if ! docker inspect "$REG_NAME" >/dev/null 2>&1; then
  docker run -d --restart=always -p "127.0.0.1:$REG_PORT:5000" --network bridge --name "$REG_NAME" registry:2 >/dev/null
fi
if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
  cat > "$WORK/kind.yaml" <<Y
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
containerdConfigPatches:
  - |-
    [plugins."io.containerd.grpc.v1.cri".registry]
      config_path = "/etc/containerd/certs.d"
Y
  kind create cluster --name "$CLUSTER" --config "$WORK/kind.yaml" --wait 180s >/dev/null
fi
for node in $(kind get nodes --name "$CLUSTER"); do
  docker exec "$node" mkdir -p "/etc/containerd/certs.d/$REG"
  printf '[host."http://%s:5000"]\n' "$REG_NAME" | docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/$REG/hosts.toml"
done
docker network connect kind "$REG_NAME" >/dev/null 2>&1 || true
ok "kind cluster $CLUSTER with registry $REG"

# --- 2. images: copy by digest into the local registry (digests are preserved) -----------
copy() { if command -v crane >/dev/null; then crane copy --insecure "$1" "$2" >/dev/null; else skopeo copy --all --dest-tls-verify=false "docker://$1" "docker://$2" >/dev/null; fi; }
SVC_DIGEST="${SERVICES_IMAGE#*@}"; RC_DIGEST="${RELAY_CONTROL_IMAGE#*@}"; RW_DIGEST="${RELAY_WEBAPP_IMAGE#*@}"
copy "$SERVICES_IMAGE" "$REG/agentworkforce/sessions-pipeline:rehearsal"
copy "$RELAY_CONTROL_IMAGE" "$REG/agentworkforce/relay-control:rehearsal"
copy "$RELAY_WEBAPP_IMAGE" "$REG/agentworkforce/relay-webapp:rehearsal"
# TODO(rehearsal): relaycast-self-host and the CNPG/psql images the profile renders, copied the same way.
ok "services, relay-control and relay-webapp images in $REG by digest"

# --- 3. the release chart: this checkout with the placeholders filled, packaged and pushed --
# The mirrored repositories make this a "mirrored install": the list must name the
# reference the chart renders, so the rehearsal writes that one (as a mirrored customer must).
SRC="$WORK/src"; mkdir -p "$SRC"; git -C "$REPO" archive HEAD charts scripts/selfhost | tar -x -C "$SRC"
grep -rl -e "${PLACEHOLDER_SVC#sha256:}" -e "${PLACEHOLDER_RC#sha256:}" -e "${PLACEHOLDER_RW#sha256:}" "$SRC/charts" \
  | xargs sed -i.bak -e "s/$PLACEHOLDER_SVC/$SVC_DIGEST/g" -e "s/$PLACEHOLDER_RC/$RC_DIGEST/g" -e "s/$PLACEHOLDER_RW/$RW_DIGEST/g"
find "$SRC/charts" -name '*.bak' -delete
( cd "$SRC" && "$REPO/scripts/selfhost/helm-deps.sh" >/dev/null ) || fail "helm dependency build"
CHART_VERSION="$(yq -r .version "$SRC/charts/agent-relay/Chart.yaml")"
helm package "$SRC/charts/agent-relay" -d "$WORK/pkg" >/dev/null
helm push "$WORK/pkg/agent-relay-$CHART_VERSION.tgz" "oci://$REG/charts" --plain-http >/dev/null
# The release manifest 09 reads (chart version + images), served by the curl shim.
mkdir -p "$WORK/releases/agent-relay-$TO"
jq -n --arg v "$TO" --arg c "$CHART_VERSION" --arg s "$SERVICES_IMAGE" --arg r "$RELAY_CONTROL_IMAGE" --arg w "$RELAY_WEBAPP_IMAGE" \
  '{version: $v, chart: {name: "agent-relay", version: $c}, images: [{name: "sessions-pipeline", ref: $s}, {name: "relay-control", ref: $r}, {name: "relay-webapp", ref: $w}]}' \
  > "$WORK/releases/agent-relay-$TO/release-manifest.json"
# The recipe kit update.sh downloads, at a fake commit, with checksums of this checkout's files.
KC=0000000000000000000000000000000000000000
mkdir -p "$WORK/raw/$KC/scripts/selfhost/recipes/eks-rds-okta"
cp -R "$KIT"/. "$WORK/raw/$KC/scripts/selfhost/recipes/eks-rds-okta/"
sed -n "/^kit_pins() { cat <<'PINS'$/,/^PINS$/p" "$KIT/update.sh" | sed '1d;$d' | awk '{print $2}' | while read -r f; do
  printf '%s  %s\n' "$(shasum -a 256 "$KIT/$f" | cut -d' ' -f1)" "$f"; done > "$WORK/kit.sums"
# The vendored release scripts lib.sh fetches (RELEASE_SCRIPTS_REF), from this checkout.
while read -r _ path; do mkdir -p "$WORK/raw/agent-relay-2026.11.24/$(dirname "$path")"; cp "$REPO/$path" "$WORK/raw/agent-relay-2026.11.24/$path"; done < "$KIT/vendor/SHA256SUMS"
ok "chart $CHART_VERSION in oci://$REG/charts, release manifest $TO, kit and vendor scripts served locally"

# --- 4. RDS-shaped PostgreSQL (ci/agent-relay/db-guard/kind.sh model) ----------------------
# TODO(rehearsal): factor the PostgreSQL + test-CA setup out of ci/agent-relay/db-guard/kind.sh
# (docker PG on the kind network, rdsadmin superuser, postgres master with rds_superuser,
# TLS with the CA as the rds-ca ConfigMap) into a shared helper and call it here. configure-rds.sh
# runs its SQL in cluster Jobs, so the kind Docker network address works from macOS too.
# Export: RDS_HOST, the master password into a Secrets Manager stub answer
# (aws secretsmanager get-secret-value) or RDS_ADMIN_PASSWORD at 03's prompt.
fail "TODO(rehearsal): PostgreSQL bootstrap not wired yet (see the comment above)"

# --- 5. the starting point: FROM_VERSION installed the way 03 would ------------------------
# TODO(rehearsal): install chart $FROM_VERSION (published, or this checkout at tag
# agent-relay-$FROM_VERSION packaged the same way) with values-eks.yaml + a VALUES file made
# from values-eks-rds-native.yaml: Locker on the session-object-storage MinIO subchart (S3
# API, versioning on), search on the Postgres backend (no OpenSearch: OPENSEARCH_DOMAIN unset
# or the FGAC-off stub), ingest edge on, hoopdb-indexer/referee/bob-costas on (the EKS default).
# Then write env.sh for the kit (KUBE_CONTEXT=$CTX, NAMESPACE, RELEASE, RELEASE_VERSION=$FROM_VERSION,
# HELM_CHART=oci://$REG/charts/agent-relay, CHART_VERSION, HELM_EXTRA_VALUES, VALUES, RDS_HOST,
# RDS_INSTANCE_ID=rehearsal-db, STATE_DIR, ERASE_INGEST_ROLE_ARN, DOMAIN), as autoenv.sh would.
# IMPORTANT: VALUES' x-pins.services-image must be set to $REG/agentworkforce/sessions-pipeline@$SVC_DIGEST
# before update.sh runs: neither update.sh nor 09 rewrites it (see RELEASE_PRESTAGE.md, gap G2),
# and global.operatorSessionErase.fenceCapableWorkerDigests must list that mirrored reference (G3).

# --- 6. the one command -------------------------------------------------------------------
HOME_KIT="$WORK/home"; mkdir -p "$HOME_KIT"; cp "$KIT/update.sh" "$HOME_KIT/"
set +e
( cd "$HOME_KIT" && UPDATE_KIT_RAW="https://raw.githubusercontent.com/AgentWorkforce/infra" \
    UPDATE_KIT_COMMIT="$KC" UPDATE_KIT_SUMS="$WORK/kit.sums" \
    RDS_SNAPSHOT_ID=rehearsal-snap UPGRADE_CONFIRM=yes ERASE_CONFIRM=yes UPDATE_ACCEPT_CHECK=yes \
    bash update.sh "$TO" --create-eraser-role --no-edge </dev/null ) 2>&1 | tee "$WORK/update.log"
rc="${PIPESTATUS[0]}"; set -e
[[ "$rc" == 0 ]] || fail "update.sh exited $rc (log: $WORK/update.log; KEEP_WORK=1 keeps it)"
ok "update.sh $TO --create-eraser-role exited 0"

# --- 7. assertions ------------------------------------------------------------------------
grep -q 'fence-aware workers keep running' "$WORK/update.log" || fail "update.sh did not take the fence-aware path"
dep_env() { k get deploy "$1" -o json | jq -r --arg n "$2" '.spec.template.spec.containers[0].env[]? | select(.name == $n) | .value'; }
dep_replicas() { k get deploy "$1" -o jsonpath='{.spec.replicas}'; }
[[ "$(dep_replicas agent-relay-worker-session-metadata-indexer)" == 0 ]] || fail "hoopdb-indexer is not at 0"
for d in agent-relay-worker-session-summary-worker agent-relay-worker-session-status-worker; do
  [[ "$(dep_replicas "$d")" -ge 1 ]] || fail "$d is not running"
  [[ "$(dep_env "$d" SESSION_ERASE_FENCE_ENFORCED)" == 1 ]] || fail "$d has no SESSION_ERASE_FENCE_ENFORCED=1"
  k rollout status deploy "$d" --timeout=300s >/dev/null || fail "$d did not become ready (/readyz fence gate)"
done
for v in SESSION_ERASE_FENCE_ENFORCED SESSION_ERASE_WORKER_TRANSITION SESSION_ERASE_UNVERIFIED_OUTCOME SESSION_ERASE_BYTES_ENABLED SESSION_ERASE_API_ENABLED; do
  [[ "$(dep_env agent-relay-ingest-edge "$v")" == 1 ]] || fail "ingest edge has no $v=1"
done
ok "bob-costas and referee fenced and running, hoopdb-indexer at 0, ingest edge transition + unverified outcome + bytes + api on"
img() { k get deploy "$1" -o jsonpath='{.spec.template.spec.containers[0].image}'; }
[[ "$(img agent-relay-ingest-edge)" == "$(img agent-relay-worker-session-summary-worker)" ]] || fail "ingest edge and bob-costas run different images"
ok "ingest edge and fenced workers on one image: $(img agent-relay-ingest-edge)"
grep -q 'iam create-role' "$WORK/aws/calls.log" && grep -q 'iam put-role-policy' "$WORK/aws/calls.log" || fail "--create-eraser-role made no IAM writes"
grep -Ev '^(sts|rds|eks|opensearch|s3api get-bucket-|iam (get-role|create-role|update-assume-role-policy|put-role-policy|list-role-policies|get-role-policy|list-attached-role-policies|tag-role))' "$WORK/aws/calls.log" \
  && fail "unexpected AWS calls (above)" || true
ok "AWS calls (stubbed) are only the expected read-only checks and the eraser-role writes; log: $WORK/aws/calls.log"
echo "# $pass checks passed"
