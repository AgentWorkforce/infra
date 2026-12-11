#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016,SC2012  # expect strings are eval'd later; ls -d of known names
# Offline tests for 09-upgrade.sh: no cluster, no AWS, no network. Stubs stand
# in for kubectl, helm and curl; 03-install.sh and 07-verify.sh are replaced by
# stubs that record what they saw and move the stub "release" forward. Run on
# its own (bash tests/upgrade.sh) or through tests/offline.sh.
set -uo pipefail
umask 077   # STATE_DIR must be private (09 refuses otherwise), as on the runner
KIT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="$(cd "$KIT/../../../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }
B="${UPGRADE_TEST_BASH:-bash}"

SK="$T/kit"; W="$T/w"; mkdir -p "$SK" "$W" "$T/bin"
cp -R "$KIT"/*.sh "$KIT"/redact.py "$KIT"/vendor "$SK"/
( cd "$SK/vendor" && while read -r _ path; do
    [[ -f "$path" ]] || { mkdir -p "$(dirname "$path")"; cp "$REPO/$path" "$path"; }; done < SHA256SUMS
  : > SHA256SUMS
  for f in scripts/selfhost/configure-rds.sh scripts/selfhost/eks-alb-ingress.sh scripts/support/diagnose-install.py; do
    printf '%s  %s\n' "$( (sha256sum "$f" 2>/dev/null || shasum -a 256 "$f") | cut -d' ' -f1)" "$f" >> SHA256SUMS; done )

ENV0="# test env
export KUBE_CONTEXT=stub EKS_CLUSTER=stub AWS_REGION=us-west-2 NAMESPACE=agent-relay RELEASE=agent-relay
export RELEASE_VERSION='2026.11.24'
export HELM_CHART='oci://example/charts/agent-relay'
export CHART_VERSION='0.7.91'                     # chart of release 2026.11.24
export HELM_EXTRA_VALUES='values-eks.yaml values-eks-native.yaml'
export VALUES=$T/values.yaml ADMIN_EMAIL=admin@example.org
export RDS_HOST=db.example.org DOMAIN=ar.example.org
export OPENSEARCH_DOMAIN=search-stub
export STATE_DIR=$T/state"
VALUES0='relay-control:
  dashboardUrl: https://ar.example.org/   # the dashboard
sessions-pipeline:
  ingestEdge:
    enabled: true
  worker:
    replicas: 1'

# The stub release: $W/rel holds "revision status chart" lines, oldest first.
cat > "$T/bin/helm" <<'X'
#!/usr/bin/env bash
a="$*"; echo "$a" >> "$W/helm.log"
case "$a" in
  *" history "*)
    [[ -n "${STUB_NO_RELEASE:-}" ]] && { echo "Error: release: not found" >&2; exit 1; }
    [[ -n "${STUB_HISTORY_FAIL_AFTER_03:-}" && -e "$W/03.log" ]] && { echo "Error: Kubernetes cluster unreachable" >&2; exit 1; }
    awk 'BEGIN { printf "[" } { d=""; if (NF > 3) { d=$4; for (i = 5; i <= NF; i++) d=d " " $i }
      printf "%s{\"revision\":%s,\"status\":\"%s\",\"chart\":\"agent-relay-%s\",\"description\":\"%s\"}", (NR>1?",":""), $1, $2, $3, d } END { print "]" }' "$W/rel" ;;
  "show chart "*)
    v="${a##*--version }"; v="${v%% *}"
    case " ${STUB_REGISTRY:-0.7.91 0.7.114 0.7.115} " in *" $v "*) printf 'name: agent-relay\nversion: %s\n' "$v" ;;
      *) echo "Error: oci://example/charts/agent-relay:$v: not found" >&2; exit 1 ;; esac ;;
  "pull "*)
    d="${a##*--untardir }"; d="${d%% *}"; v="${a##*--version }"; v="${v%% *}"
    mkdir -p "$d/agent-relay"; printf 'name: agent-relay\nversion: %s\n' "$v" > "$d/agent-relay/Chart.yaml" ;;
  *" template "*)
    [[ -n "${STUB_RENDER_FAIL:-}" ]] && { echo "Error: execution error: relay-control: replicaCount must be 1" >&2; exit 1; }
    # like helm upgrade sees it: the cluster's versions, upgrade mode; record the chart rendered
    [[ "$a" == *"--kube-version v1.31.2-eks-1"* && "$a" == *"--api-versions v1,apps/v1,batch/v1,networking.k8s.io/v1"* && "$a" == *"--is-upgrade"* ]] \
      || { echo "Error: stub: render without the cluster's capabilities or --is-upgrade" >&2; exit 1; }
    c="${a#* template agent-relay }"; c="${c%% *}"
    sed -nE 's/^version: *//p' "$c/Chart.yaml" > "$W/rendered-chart" 2>/dev/null
    echo "kind: Deployment"
    # like the chart: a key that is set renders its variable (0.7.115+)
    if [[ -z "${STUB_OLD_CHART:-}" ]]; then
      prev=""; for w in $a; do [[ "$prev" == -f ]] && cat "$w" 2>/dev/null; prev="$w"; done > "$W/rendered-values"
      m="$(sed -nE 's/^ +capturePolicyUploads: *"?([a-z]+)"?.*/\1/p' "$W/rendered-values" | tail -n1)"
      if [[ -n "$m" ]]; then
        echo "            - { name: RELAYHISTORY_SELFHOST_CAPTURE_POLICY_UPLOADS, value: \"$m\" }"
        echo "            - { name: SELFHOST_CAPTURE_POLICY_UPLOADS, value: \"$m\" }"
      fi
    fi
    # relay-control's migration Job (STUB_RC_NAME: its nameOverride)
    [[ -n "${STUB_RC_NAME:-}" ]] && printf -- '---\nkind: Job\nmetadata:\n  name: control-migrate-abc\n  labels:\n    helm.sh/chart: relay-control-0.5.45\n    app.kubernetes.io/name: %s\n    app.kubernetes.io/instance: agent-relay\n    app.kubernetes.io/component: migration\n' "$STUB_RC_NAME"
    # relaygate's inline policy ConfigMap (STUB_RELAYGATE: hosted | nohosted)
    [[ "${STUB_RELAYGATE:-}" == external ]] && printf -- '---\nkind: Deployment\nmetadata:\n  name: gate\n  labels:\n    app.kubernetes.io/name: relaygate\n'
    if [[ -n "${STUB_RELAYGATE:-}" && "${STUB_RELAYGATE:-}" != external ]]; then
      k='{ "match": { "orgIds": ["o1"] }, "gid": 11 }'
      [[ "$STUB_RELAYGATE" == hosted ]] && k='{ "match": { "kinds": ["hosted"], "orgIds": ["o1"], "clients": ["chatgpt"] }, "gid": 11 }, '"$k"
      printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: agent-relay-relaygate-policy\ndata:\n  policy.json: |\n    {\n      "controlPrincipals": [ %s ]\n    }\n---\nkind: Service\n' "$k"
    fi
    # the erase fence on the read API, the consumer and the ingest edge
    if grep -q "fenceEnforced: true" "$W/rendered-values" 2>/dev/null; then
      for _ in 1 2 3; do echo "            - { name: SESSION_ERASE_FENCE_ENFORCED, value: \"${STUB_FENCE_VALUE:-1}\" }"; done
    fi ;;
  *" get manifest "*)
    [[ -n "${STUB_MANIFEST_FAIL:-}" ]] && { echo "Error: Kubernetes cluster unreachable" >&2; exit 1; }
    cat "$W/live-manifest" 2>/dev/null; exit 0 ;;
  *) exit 0 ;;
esac
X
cat > "$T/bin/kubectl" <<'X'
#!/usr/bin/env bash
a="$*"
case "$a" in
  *"version -o json"*) echo '{"serverVersion":{"gitVersion":"v1.31.2-eks-1"}}' ;;
  *"api-versions"*) printf 'v1\napps/v1\nbatch/v1\nnetworking.k8s.io/v1\n' ;;
  *"get deploy -l"*"jsonpath"*) echo "relay-control ghcr.io/agentworkforce/relay-control@sha256:1111111111111111111111111111111111111111111111111111111111111111 " ;;
  *"get pods -l"*"jsonpath"*) [[ -n "${STUB_PODS_FAIL:-}" ]] && exit 1
     echo "docker-pullable://ghcr.io/agentworkforce/relay-control@sha256:1111111111111111111111111111111111111111111111111111111111111111" ;;
  *) exit 0 ;;
esac
X
# curl: only the release manifests of known releases exist.
cat > "$T/bin/curl" <<'X'
#!/usr/bin/env bash
url=""; out=""; while (( $# )); do case "$1" in -o) out="$2"; shift ;; http*) url="$1" ;; esac; shift; done
echo "$url" >> "$W/curl.log"
case "$url" in
  */agent-relay-2026.12.5/release-manifest.json) c=0.7.115; v=2026.12.5 ;;
  */agent-relay-2026.12.4/release-manifest.json) c=0.7.114; v=2026.12.4 ;;
  */agent-relay-2026.11.24/release-manifest.json) c=0.7.91; v=2026.11.24 ;;
  */agent-relay-2026.11.9/release-manifest.json) c=0.7.60; v=2026.11.9 ;;
  *) echo "curl: (22) The requested URL returned error: 404" >&2; exit 22 ;;
esac
[[ -n "${STUB_MANIFEST_NOCHART:-}" ]] && c=""
j="{\"schema\":1,\"version\":\"$v\",\"chart\":{\"path\":\"charts/agent-relay\",\"version\":\"$c\"},\"images\":[{\"name\":\"relay-control\",\"ref\":\"ghcr.io/agentworkforce/relay-control@sha256:2222222222222222222222222222222222222222222222222222222222222222\"}]}"
if [[ -n "$out" ]]; then printf '%s' "$j" > "$out"; else printf '%s' "$j"; fi
X
# aws: only describe-domain answers (the FGAC state 09 reads before 02 --check).
cat > "$T/bin/aws" <<'X'
#!/usr/bin/env bash
case "$*" in
  *"opensearch describe-domain"*) [[ -n "${STUB_FGAC:-}" ]] || exit 254; echo "$STUB_FGAC" ;;
esac
exit 0
X
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" W

# 03 stub: reads env.sh as the real one does, records it, and (unless told
# otherwise) moves the release one revision forward to CHART_VERSION.
cat > "$SK/03-install.sh" <<'X'
source "$(dirname "$0")/lib.sh"
echo "STUB03 RELEASE_VERSION=$RELEASE_VERSION CHART_VERSION=${CHART_VERSION:-} HELM_CHART_VERSION=${HELM_CHART_VERSION:-unset}" | tee -a "$W/03.log"
cp "$VALUES" "$W/values-seen-by-03"
last="$(tail -n1 "$W/rel")"; rev="${last%% *}"
case "${STUB_03:-ok}" in
  ok) sed -i.x 's/ deployed / superseded /' "$W/rel"; echo "$((rev + 1)) deployed $CHART_VERSION" >> "$W/rel"; exit 0 ;;
  early) echo "ERROR: no verified backup of the install Secrets"; exit 1 ;;
  early_ro) chmod 400 "$(dirname "$0")/env.sh"; echo "ERROR: no verified backup"; exit 1 ;;
  interrupt) kill -INT "$PPID"; exit 130 ;;
  interrupt_failed) echo "$((rev + 1)) failed $CHART_VERSION Upgrade failed: context deadline exceeded" >> "$W/rel"; kill -INT "$PPID"; exit 130 ;;
  interrupt_deployed) sed -i.x 's/ deployed / superseded /' "$W/rel"; echo "$((rev + 1)) deployed $CHART_VERSION" >> "$W/rel"; kill -INT "$PPID"; exit 130 ;;
  helmfail) echo "$((rev + 1)) failed $CHART_VERSION Upgrade failed: context deadline exceeded" >> "$W/rel"; echo "Error: UPGRADE FAILED"; exit 1 ;;
  hookfail) echo "$((rev + 1)) failed $CHART_VERSION Upgrade agent-relay failed: pre-upgrade hooks failed: job search-preflight failed" >> "$W/rel"; echo "Error: UPGRADE FAILED: pre-upgrade hooks failed"; exit 1 ;;
  table) sed -i.x 's/ deployed / superseded /' "$W/rel"; echo "$((rev + 1)) deployed $CHART_VERSION" >> "$W/rel"; echo "INCOMPLETE: IAM"; exit 1 ;;
esac
X
# 02 stub: records the call. --check: STUB_02_RC is its exit (1 = a role is not right) and
# STUB_02_OUT what it prints; STUB_02_DRIFT=1 prints 02's real drift lines (exit 1) until an
# apply ran. Apply (no --check): STUB_02_APPLY_RC is its exit.
cat > "$SK/02-opensearch-roles.sh" <<'X'
echo "STUB02 $*" | tee -a "$W/02.log"
if [[ " $* " == *" --check "* ]]; then
  if [[ -n "${STUB_02_DRIFT:-}" && ! -e "$W/02.fixed" ]]; then
    echo "    PASS  role relayhistory_reader has every required permission"
    echo "    FAIL  role relayhistory_indexer lacks required permissions: {}"
    echo "    RESULT: FAIL (1 FAIL, 0 TODO). Evidence: x"; exit 1
  fi
  [[ -z "${STUB_02_OUT:-}" ]] || printf '%s\n' "$STUB_02_OUT"
  exit "${STUB_02_RC:-0}"
fi
[[ "${STUB_02_APPLY_RC:-0}" != 0 ]] || touch "$W/02.fixed"
exit "${STUB_02_APPLY_RC:-0}"
X
cat > "$SK/07-verify.sh" <<'X'
echo "STUB07 $*" | tee -a "$W/07.log"; exit "${STUB_07_RC:-0}"
X

reset() { # [env.sh] [values] [release lines]
  rm -rf "${T:?}/state" "${W:?}"/*; mkdir -p "$T/state"; chmod 700 "$T/state"
  printf '%s\n' "${1:-$ENV0}" > "$SK/env.sh"
  printf '%s\n' "${2:-$VALUES0}" > "$T/values.yaml"
  printf '%s\n' "${3:-6 superseded 0.7.80
7 deployed 0.7.91}" > "$W/rel"
}
run09() { ( cd "$SK" && "$B" 09-upgrade.sh "$@" 2>&1 ); }
envsum() { (sha256sum "$SK/env.sh" 2>/dev/null || shasum -a 256 "$SK/env.sh") | cut -d' ' -f1; }
valsum() { (sha256sum "$T/values.yaml" 2>/dev/null || shasum -a 256 "$T/values.yaml") | cut -d' ' -f1; }
unchanged() { [[ "$(envsum)" == "$E0" && "$(valsum)" == "$V0" && ! -e "$W/03.log" && ! -e "$W/07.log" ]] && ! grep -q " upgrade " "$W/helm.log" 2>/dev/null; }
snap() { E0="$(envsum)"; V0="$(valsum)"; }

# --- arguments and version validation (nothing changes) --------------------
reset; snap
o="$(run09)"; rc=$?
expect "no version: usage, non-zero, nothing changed" '[[ $rc != 0 ]] && grep -q "say which release" <<<"$o" && unchanged'
o="$(run09 12.5)"; rc=$?
expect "malformed version refused" '[[ $rc != 0 ]] && grep -q "is not a release version" <<<"$o" && unchanged'
o="$(run09 2026.12.5 --capture-policy maybe)"; rc=$?
expect "--capture-policy other than report/enforce refused" '[[ $rc != 0 ]] && grep -q "report or enforce" <<<"$o" && unchanged'
o="$(run09 2026.12.5 --frobnicate)"; rc=$?
expect "unknown option refused" '[[ $rc != 0 ]] && grep -q "unknown option" <<<"$o" && unchanged'
o="$(UPGRADE_CONFIRM=yes run09 2026.99.1)"; rc=$?
expect "unpublished version refused (no release manifest), nothing changed" '[[ $rc != 0 ]] && grep -q "is not a published Agent Relay release" <<<"$o" && unchanged'
o="$(UPGRADE_CONFIRM=yes STUB_MANIFEST_NOCHART=1 run09 2026.12.5)"; rc=$?
expect "manifest without a chart version refused" '[[ $rc != 0 ]] && grep -q "names no chart version" <<<"$o" && unchanged'
o="$(UPGRADE_CONFIRM=yes STUB_REGISTRY="0.7.91" run09 2026.12.5)"; rc=$?
expect "chart missing from the OCI registry refused" '[[ $rc != 0 ]] && grep -q "chart 0.7.115 of release 2026.12.5 is not in" <<<"$o" && unchanged'

# --- downgrades and release state ---------------------------------------------
reset "$(sed -e "s/'2026.11.24'/'2026.12.5'/" -e "s/'0.7.91'/'0.7.115'/" <<<"$ENV0")" "$VALUES0" "8 deployed 0.7.115"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.11.24)"; rc=$?
expect "downgrade (chart 0.7.115 -> 0.7.91) refused, nothing changed" '[[ $rc != 0 ]] && grep -q "never downgrades" <<<"$o" && unchanged'
o="$(UPGRADE_CONFIRM=yes STUB_REGISTRY="0.7.91 0.7.115" run09 2026.11.24 2>&1)"; rc=$?
expect "downgrade to a chart still in the registry: refused by the chart check" '[[ $rc != 0 ]] && grep -q "chart 0.7.91 (release 2026.11.24) is older than the installed chart 0.7.115" <<<"$o" && unchanged'
# env.sh without CHART_VERSION, an older chart deployed: the release check alone refuses
reset "$(grep -v CHART_VERSION <<<"$ENV0")" "$VALUES0" "7 deployed 0.7.50"; snap
o="$(UPGRADE_CONFIRM=yes STUB_REGISTRY="0.7.60" run09 2026.11.9)"; rc=$?
expect "release older than RELEASE_VERSION in env.sh refused" '[[ $rc != 0 ]] && grep -q "release 2026.11.9 is older than RELEASE_VERSION 2026.11.24" <<<"$o" && unchanged'
reset "$ENV0" "$VALUES0" "7 deployed 0.7.91
8 pending-upgrade 0.7.115"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "release mid-operation (pending-upgrade) refused" '[[ $rc != 0 ]] && grep -q "is pending-upgrade" <<<"$o" && unchanged'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_NO_RELEASE=1 run09 2026.12.5)"; rc=$?
expect "no release at all: refused (first install is 03)" '[[ $rc != 0 ]] && grep -q "upgrades an existing install" <<<"$o" && unchanged'
reset; chmod 755 "$T/state"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "STATE_DIR with group/other access refused" '[[ $rc != 0 ]] && grep -q "is not private" <<<"$o" && unchanged'

# --- confirmation and render check ---------------------------------------------
reset; snap
o="$(run09 2026.12.5 </dev/null)"; rc=$?
expect "no terminal and no UPGRADE_CONFIRM: refused after showing the plan, nothing changed" '[[ $rc != 0 ]] && grep -q "confirm with UPGRADE_CONFIRM=yes" <<<"$o" && grep -q "release   : 2026.11.24 -> 2026.12.5" <<<"$o" && unchanged'
expect "plan shows chart, Helm revision and image digests on both sides" 'grep -q "0.7.91 (Helm revision 7) -> 0.7.115" <<<"$o" && grep -q "relay-control@sha256:1111" <<<"$o" && grep -q "relay-control@sha256:2222" <<<"$o"'
o="$(UPGRADE_CONFIRM=no run09 2026.12.5 </dev/null)"; rc=$?
expect "UPGRADE_CONFIRM other than yes does not confirm" '[[ $rc != 0 ]] && unchanged'
o="$(UPGRADE_CONFIRM=yes STUB_RENDER_FAIL=1 run09 2026.12.5 --enforce-capture-policy)"; rc=$?
expect "target chart does not render with VALUES: refused, nothing changed" '[[ $rc != 0 ]] && grep -q "does not render with VALUES" <<<"$o" && unchanged'
o="$(UPGRADE_CONFIRM=yes STUB_OLD_CHART=1 run09 2026.12.4 --enforce-capture-policy)"; rc=$?
expect "--enforce-capture-policy on a chart without the keys: refused, VALUES unchanged" '[[ $rc != 0 ]] && grep -q "predates capturePolicyUploads" <<<"$o" && unchanged'

# Typed answers at a real terminal (a pty from script(1); BSD and util-linux
# spell it differently). The answers are held open until 09 is done reading.
tty_run() { # answers  -> 09-upgrade.sh 2026.12.5 at a pty, without UPGRADE_CONFIRM
  local cmd; cmd="cd $(printf '%q' "$SK") && env -u UPGRADE_CONFIRM $(printf '%q' "$B") 09-upgrade.sh 2026.12.5"
  if script --version 2>/dev/null | grep -q util-linux; then
    { printf '%b' "$1"; sleep 6; } | script -qec "$cmd" /dev/null 2>&1 | tr -d '\r'
  else
    { printf '%b' "$1"; sleep 6; } | script -q /dev/null bash -c "$cmd" 2>&1 | tr -d '\r'
  fi
}
if command -v script >/dev/null; then
  reset; snap
  o="$(tty_run 'yes\nno\n')"
  expect "terminal: snapshot answered yes, upgrade answered no: nothing changed" 'grep -q "fresh manual snapshot" <<<"$o" && grep -q "Upgrade agent-relay in agent-relay" <<<"$o" && grep -q "not confirmed; nothing changed" <<<"$o" && unchanged'
  reset; snap
  o="$(tty_run 'no\n')"
  expect "terminal: no snapshot: stops at the first question, nothing changed" 'grep -q "not confirmed; nothing changed" <<<"$o" && ! grep -q "Upgrade agent-relay in agent-relay" <<<"$o" && unchanged'
  reset; snap
  o="$(tty_run 'yes\nyes\n')"
  expect "terminal: both answered yes: upgrade runs, PASS" 'grep -q "RESULT: PASS" <<<"$o" && grep -q "STUB03 RELEASE_VERSION=2026.12.5" "$W/03.log"'
else
  echo "SKIP  terminal prompt tests (no script(1))"
fi

# --- relay-control nameOverride: the printed migrate-Job delete --------------------
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_07_RC=1 STUB_RC_NAME=control run09 2026.12.5)"; rc=$?
expect "relay-control nameOverride (control): the migrate-Job delete selects the rendered name label" 'grep -q "component=migration,app.kubernetes.io/name=control " <<<"$o"'

# --- relaygate hosted rule (render) -----------------------------------------------
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_RELAYGATE=nohosted run09 2026.12.5)"; rc=$?
expect "relaygate policy without a hosted rule: refused before the questions, nothing changed" '[[ $rc != 0 ]] && grep -q "no controlPrincipals rule whose kinds include hosted" <<<"$o" && grep -q "kinds: \[hosted\]" <<<"$o" && unchanged'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_RELAYGATE=nohosted UPGRADE_NO_HOSTED_RULE=yes run09 2026.12.5)"; rc=$?
expect "UPGRADE_NO_HOSTED_RULE=yes: warns that hosted clients get 403, upgrade PASS" '[[ $rc == 0 ]] && grep -q "gets 403 relaygate_denied" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_RELAYGATE=hosted run09 2026.12.5)"; rc=$?
expect "relaygate policy with a hosted rule: OK, upgrade PASS" '[[ $rc == 0 ]] && grep -q "has a controlPrincipals rule for kind hosted" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_RELAYGATE=external run09 2026.12.5)"; rc=$?
expect "relaygate under a fullnameOverride (Deployment gate) and its policy not in the render: refused until UPGRADE_HOSTED_RULE_CHECKED=yes, nothing changed" '[[ $rc != 0 ]] && grep -q "policy is not in the render" <<<"$o" && grep -q "UPGRADE_HOSTED_RULE_CHECKED=yes" <<<"$o" && unchanged'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_RELAYGATE=external UPGRADE_HOSTED_RULE_CHECKED=yes run09 2026.12.5)"; rc=$?
expect "external relaygate policy + UPGRADE_HOSTED_RULE_CHECKED=yes: warns, PASS" '[[ $rc == 0 ]] && grep -q "not checked here" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "no relaygate policy in the render: no hosted-rule message" '[[ $rc == 0 ]] && ! grep -q "kind hosted" <<<"$o"'

# --- OpenSearch roles (02 --check before Helm) ------------------------------------
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_02_RC=1 run09 2026.12.5)"; rc=$?
expect "roles not right (02 --check exit 1): refused before Helm, nothing changed" '[[ $rc != 0 ]] && grep -q "STUB02 --no-eraser --check" "$W/02.log" && grep -q "the OpenSearch roles are not right" <<<"$o" && unchanged'
expect "the refusal says to run 02 (apply) and names the skip knob" 'grep -q "run  bash 02-opensearch-roles.sh" <<<"$o" && grep -q "UPGRADE_SKIP_ROLES_CHECK=yes" <<<"$o"'
expect "02 ran in check mode only (never apply), indexer/reader only" '! grep -qv "^STUB02 --no-eraser --check$" "$W/02.log"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_02_DRIFT=1 run09 2026.12.5)"; rc=$?
expect "drift without UPGRADE_REPAIR_ROLES=yes: refused as before, no apply" '[[ $rc != 0 ]] && grep -q "the OpenSearch roles are not right" <<<"$o" && ! grep -qv -- "--check$" "$W/02.log" && unchanged'

# --- UPGRADE_REPAIR_ROLES=yes (update.sh): drift repaired after the questions -----
ESC="$(printf '%s\n' "$ENV0" | sed 's/^export ERASER_ROLE_ARN=.*//'; echo "export ERASER_ROLE_ARN='arn:aws:iam::111122223333:role/saved-eraser'")"
reset "$ESC"; snap
o="$(UPGRADE_CONFIRM=yes UPGRADE_REPAIR_ROLES=yes STUB_02_DRIFT=1 run09 2026.12.5)"; rc=$?
expect "repair: drift is repaired, then the upgrade runs (PASS)" '[[ $rc == 0 ]] && [[ "$(tr "\n" "|" < "$W/02.log")" == "STUB02 --no-eraser --check|STUB02 --no-eraser|" ]] && grep -q "updated and read back" <<<"$o" && [[ -e "$W/03.log" ]]'
expect "repair: the operator sees which check failed (indented FAIL/PASS lines)" 'grep -q "^    FAIL  role relayhistory_indexer lacks" <<<"$o" && grep -q "^    PASS  role relayhistory_reader" <<<"$o"'
expect "repair: 02 writes only after both questions, and before env.sh/VALUES/Helm change" 'awk "/Upgrade agent-relay in/{a=NR} /OpenSearch roles: 02-opensearch-roles.sh --no-eraser \\(adds/{b=NR} /recorded /{c=NR} END{exit !(a && b && c && a<b && b<c)}" <<<"$o"'
expect "repair: the plan names the roles step before 03" 'grep -q "first     : 02-opensearch-roles.sh --no-eraser" <<<"$o"'
expect "repair: an eraser ARN saved in env.sh is not passed on (--no-eraser on the check and the repair)" '! grep -qv -- "--no-eraser" "$W/02.log"'
reset; snap
o="$(UPGRADE_REPAIR_ROLES=yes STUB_02_DRIFT=1 run09 2026.12.5 </dev/null)"; rc=$?
expect "repair: questions not answered (no terminal, no UPGRADE_CONFIRM): no role write, nothing changed" '[[ $rc != 0 ]] && grep -q "not a terminal" <<<"$o" && [[ "$(tr "\n" "|" < "$W/02.log")" == "STUB02 --no-eraser --check|" ]] && unchanged'
reset; snap
o="$(UPGRADE_CONFIRM=yes UPGRADE_REPAIR_ROLES=yes STUB_02_DRIFT=1 run09 2026.99.1)"; rc=$?
expect "repair: an unpublished target is refused before any 02 call" '[[ $rc != 0 ]] && [[ ! -e "$W/02.log" ]] && unchanged'
reset; snap
o="$(UPGRADE_CONFIRM=yes UPGRADE_REPAIR_ROLES=yes STUB_02_RC=1 STUB_02_OUT="$(printf '    FAIL  role relayhistory_indexer UNREADABLE (HTTP 403)\n    RESULT: FAIL (1 FAIL, 0 TODO).')" run09 2026.12.5)"; rc=$?
expect "repair: an UNREADABLE role is not drift: refused, no apply" '[[ $rc != 0 ]] && grep -q "the OpenSearch roles are not right" <<<"$o" && ! grep -qv -- "--check$" "$W/02.log" && unchanged'
o="$(UPGRADE_CONFIRM=yes UPGRADE_REPAIR_ROLES=yes STUB_02_RC=1 STUB_02_OUT="$(printf '    INFO  NOREPAIR role relayhistory_indexer is reserved or has a document/field filter\n    FAIL  role relayhistory_indexer is missing: ["indices:admin/analyze"]\n    RESULT: FAIL (1 FAIL, 0 TODO).')" run09 2026.12.5)"; rc=$?
expect "repair: a role 02 cannot repair (NOREPAIR) is refused at the check, before the questions, no apply" '[[ $rc != 0 ]] && grep -q "the OpenSearch roles are not right" <<<"$o" && ! grep -qv -- "--check$" "$W/02.log" && unchanged'
reset; snap
o="$(UPGRADE_CONFIRM=yes UPGRADE_REPAIR_ROLES=yes STUB_02_RC=1 STUB_02_OUT="ERROR: OpenSearch refused this login" run09 2026.12.5)"; rc=$?
expect "repair: a check that could not sign in (no RESULT line) is not drift: refused, no apply" '[[ $rc != 0 ]] && ! grep -qv -- "--check$" "$W/02.log" && unchanged'
reset; snap
o="$(UPGRADE_CONFIRM=yes UPGRADE_REPAIR_ROLES=yes STUB_02_DRIFT=1 STUB_02_APPLY_RC=1 run09 2026.12.5)"; rc=$?
expect "repair: 02 fails: stops before env.sh/VALUES/Helm, says how the admin adds it" '[[ $rc != 0 ]] && grep -q "the upgrade did not start" <<<"$o" && grep -q "PATCH _plugins/_security/api/roles/relayhistory_indexer" <<<"$o" && grep -q "OS_AUTH=basic" <<<"$o" && unchanged'
reset "$(grep -v OPENSEARCH_DOMAIN <<<"$ENV0"; echo "export OPENSEARCH_ENDPOINT=vpc-x.us-west-2.es.amazonaws.com")"; snap
o="$(UPGRADE_CONFIRM=yes UPGRADE_REPAIR_ROLES=yes STUB_02_DRIFT=1 run09 2026.12.5)"; rc=$?
expect "repair: endpoint-only OpenSearch (no OPENSEARCH_DOMAIN) is checked and repaired too" '[[ $rc == 0 ]] && [[ "$(tr "\n" "|" < "$W/02.log")" == "STUB02 --no-eraser --check|STUB02 --no-eraser|" ]]'
reset; snap
o="$(UPGRADE_CONFIRM=yes UPGRADE_REPAIR_ROLES=yes STUB_FGAC=False STUB_02_DRIFT=1 run09 2026.12.5)"; rc=$?
expect "repair: FGAC off: no 02 call at all" '[[ $rc == 0 ]] && [[ ! -e "$W/02.log" ]]'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_FGAC=False run09 2026.12.5)"; rc=$?
expect "FGAC off: 02 not run, upgrade PASS" '[[ $rc == 0 ]] && [[ ! -e "$W/02.log" ]] && grep -q "fine-grained access control is off" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_FGAC=True run09 2026.12.5)"; rc=$?
expect "FGAC on and roles right: 02 --check ran, PASS" '[[ $rc == 0 ]] && grep -q "STUB02 --no-eraser --check" "$W/02.log" && grep -q "roles and mappings are right" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "FGAC state unreadable: checks the roles anyway" '[[ $rc == 0 ]] && grep -q "checking the roles anyway" <<<"$o" && grep -q "STUB02 --no-eraser --check" "$W/02.log"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_02_RC=1 UPGRADE_SKIP_ROLES_CHECK=yes run09 2026.12.5)"; rc=$?
expect "UPGRADE_SKIP_ROLES_CHECK=yes: 02 not run, warns, PASS" '[[ $rc == 0 ]] && [[ ! -e "$W/02.log" ]] && grep -q "skipped (UPGRADE_SKIP_ROLES_CHECK=yes)" <<<"$o"'
reset "$(grep -v OPENSEARCH_DOMAIN <<<"$ENV0")"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "no OPENSEARCH_DOMAIN/ENDPOINT: refused (roles can't be checked), nothing changed" '[[ $rc != 0 ]] && grep -q "OPENSEARCH_DOMAIN (or OPENSEARCH_ENDPOINT) is not set" <<<"$o" && unchanged'
reset; snap
expect "the roles check runs after the render check and before the questions" 'o2="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; awk "/renders with VALUES/{a=NR} /OpenSearch roles: 02/{b=NR} /fresh manual snapshot/{c=NR} END{exit !(a<b && b<c)}" <<<"$o2"'

# 02's indexer role is what the chart's search preflight demands (no drift):
# the preflight compares the live role with indexerRoleBody(), so a permission
# the chart adds and 02 lacks would pass 02 --check but fail inside Helm.
if command -v node >/dev/null; then
  IDX02="$(sed -nE "s/^IDX_ROLE='(.*)'$/\1/p" "$KIT/02-opensearch-roles.sh")"
  IDXCHART="$(cd "$REPO/charts/sessions-pipeline/files" && node --input-type=module -e 'import("./search-preflight.mjs").then(m => console.log(JSON.stringify(m.indexerRoleBody("relayhistory"))))' 2>/dev/null)"
  expect "02's relayhistory_indexer role equals the chart preflight's indexerRoleBody (same permissions)" \
    '[[ -n "$IDX02" && -n "$IDXCHART" ]] && [[ "$(jq -S . <<<"$IDX02")" == "$(jq -S . <<<"$IDXCHART")" ]]'
else
  echo "SKIP  02 vs chart preflight role body (no node)"
fi

# --- the upgrade ----------------------------------------------------------------
reset; snap
o="$(HELM_CHART_VERSION=0.7.91 UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "upgrade 2026.11.24 -> 2026.12.5: PASS, exit 0" '[[ $rc == 0 ]] && grep -q "RESULT: PASS" <<<"$o"'
expect "the render check runs in upgrade mode (--is-upgrade: upgrade-only chart guards run)" 'grep " template " "$W/helm.log" | grep -q -- "--is-upgrade"'
expect "the render used the TARGET chart (0.7.115) with the cluster's --kube-version/--api-versions (the stub refuses otherwise)" '[[ "$(cat "$W/rendered-chart")" == 0.7.115 ]] && grep "^pull " "$W/helm.log" | grep -q -- "--version 0.7.115"'
expect "the record names the install (context, namespace)" 'grep -qx "# install context stub namespace agent-relay" "$(ls -d "$T"/state/upgrades/*/ | head -n1)before.txt"'
expect "03 read the new RELEASE_VERSION/CHART_VERSION from env.sh; a stale HELM_CHART_VERSION in the caller does not reach it" 'grep -q "STUB03 RELEASE_VERSION=2026.12.5 CHART_VERSION=0.7.115 HELM_CHART_VERSION=unset" "$W/03.log"'
expect "env.sh: only the two values (and the chart comment) changed" '[[ "$(diff "$SK/env.sh" <(printf "%s\n" "$ENV0") | grep -c "^[<>]")" == 4 ]] && grep -q "^export RELEASE_VERSION=.2026.12.5.$" "$SK/env.sh" && grep -q "^export CHART_VERSION=.0.7.115. *# chart of release 2026.12.5$" "$SK/env.sh"'
expect "VALUES untouched without a capture-policy flag" '[[ "$(valsum)" == "$V0" ]]'
expect "07 ran after 03" '[[ -s "$W/07.log" ]]'
REC="$(ls -d "$T"/state/upgrades/*-2026.12.5-* 2>/dev/null | head -n1)"
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
expect "record under STATE_DIR/upgrades: revision, chart, images; env.sh and VALUES copies" '[[ -n "$REC" ]] && grep -q "revision 7 chart 0.7.91 status deployed" "$REC/before.txt" && grep -q "sha256:1111" "$REC/before.txt" && [[ -f "$REC/env.sh.before" && -f "$REC/values.yaml.before" ]]'
expect "record is private (dirs 700, files 600)" '[[ "$(mode "$T/state/upgrades")" == 700 && "$(mode "$REC")" == 700 && "$(mode "$REC/before.txt")" == 600 && "$(mode "$REC/env.sh.before")" == 600 ]]'
expect "env.sh copy is the original" 'diff -q "$REC/env.sh.before" <(printf "%s\n" "$ENV0") >/dev/null'
expect "rollback names helm rollback to revision 7 and forward-only migrations" 'grep -q "rollback agent-relay 7 --wait" <<<"$o" && grep -q "forward-only" <<<"$o"'
expect "rollback: plain helm rollback first; the migrate-Job delete only as the stated last resort after it" 'awk "/rollback agent-relay 7 --wait/{a=NR} /delete job/{b=NR} END{exit !(a && b && a<b)}" <<<"$o" && grep -q "Only if it stops on" <<<"$o" && grep -q "OLDER" <<<"$o"'
expect "migrate-Job delete selects relay-control's Jobs by label, not by resource name" 'grep -q "component=migration,app.kubernetes.io/name=relay-control" <<<"$o" && ! grep -q "grep -E .relay-control-migrate-" <<<"$o"'
expect "no capture-policy reminder without the flag" '! grep -q "only new sessions" <<<"$o"'
o="$(UPGRADE_CONFIRM=yes run09 --to 2026.12.5 --no-edge)"; rc=$?
expect "rerun at the same release (--to form) is a repair: allowed, PASS; --no-edge reaches 07" '[[ $rc == 0 ]] && grep -q "already on 2026.12.5" <<<"$o" && grep -q "STUB07 --no-edge" "$W/07.log"'

reset; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5 --enforce-capture-policy)"; rc=$?
expect "--enforce-capture-policy: PASS" '[[ $rc == 0 ]] && grep -q "RESULT: PASS" <<<"$o"'
D="$(diff <(printf "%s\n" "$VALUES0") "$T/values.yaml")"
expect "--enforce-capture-policy adds exactly the two keys to VALUES (nothing else changes)" '[[ "$(grep -c "^>" <<<"$D")" == 2 && "$(grep -c "^<" <<<"$D")" == 0 ]] && grep -q "^>   capturePolicyUploads: enforce$" <<<"$D" && grep -q "^>     capturePolicyUploads: enforce$" <<<"$D"'
expect "the two keys sit under relay-control and sessions-pipeline.ingestEdge" 'python3 - "$T/values.yaml" <<"PY"
import sys
l = open(sys.argv[1]).read().split("\n")
rc = l.index("relay-control:"); sp = l.index("sessions-pipeline:"); ie = l.index("  ingestEdge:")
a = l.index("  capturePolicyUploads: enforce"); b = l.index("    capturePolicyUploads: enforce")
assert rc < a < sp and ie < b and all(x.startswith("    ") for x in l[ie+1:b+1])
PY'
expect "03 ran with the keys in VALUES; VALUES backup is the original" 'grep -q "capturePolicyUploads: enforce" "$W/values-seen-by-03" && diff -q "$(ls -d "$T"/state/upgrades/*/values.yaml.before | head -n1)" <(printf "%s\n" "$VALUES0") >/dev/null'
expect "capture-policy reminder: the org owner must SAVE only new sessions" 'grep -q "choose .only new sessions. and SAVE" <<<"$o"'
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5 --capture-policy report)"; rc=$?
expect "--capture-policy report switches both keys to report (still two lines differ)" '[[ $rc == 0 && "$(grep -c "capturePolicyUploads: report" "$T/values.yaml")" == 2 && "$(grep -c capturePolicyUploads "$T/values.yaml")" == 2 ]]'

# --- failure paths ----------------------------------------------------------------
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=early STUB_HISTORY_FAIL_AFTER_03=1 run09 2026.12.5)"; rc=$?
expect "Helm history unreadable after 03: FAIL, files left as written, the restore commands printed" '[[ $rc == 1 ]] && grep -q "can.t tell whether Helm changed" <<<"$o" && grep -q "nothing was upgraded: cp .*env.sh.before" <<<"$o" && grep -q "2026.12.5" "$SK/env.sh"'
# another install sharing STATE_DIR at the same revision + chart: its copies are never the rollback copies
reset; snap
mkdir -p "$T/state/upgrades/20000101T000000Z-2026.12.5-1"; chmod 700 "$T/state/upgrades" "$T/state/upgrades/20000101T000000Z-2026.12.5-1"
( cd "$T/state/upgrades/20000101T000000Z-2026.12.5-1" && printf 'release agent-relay revision 7 chart 0.7.91 status deployed\n# install context other-cluster namespace agent-relay\n' > before.txt \
  && printf 'export RELEASE_VERSION=2026.11.1\n' > env.sh.before && : > values.yaml.before && chmod 600 ./* )
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "rollback copies come from this install only (another cluster's record at revision 7 is ignored)" '[[ $rc == 0 ]] && ! grep -q "20000101T000000Z" <<<"$o" && grep -q "RELEASE_VERSION 2026.11.24, what revision 7 runs" <<<"$o"'
FENCE_LIVE='kind: Deployment
        - { name: SESSION_ERASE_FENCE_ENFORCED, value: "1" }
        - { name: SESSION_ERASE_FENCE_ENFORCED, value: "1" }
        - { name: SESSION_ERASE_FENCE_ENFORCED, value: "1" }'
reset; printf '%s\n' "$FENCE_LIVE" > "$W/live-manifest"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "erase fence live but missing from VALUES: refused (would turn it off), nothing changed" '[[ $rc != 0 ]] && grep -q "runs now, not in the render: Deployment/? SESSION_ERASE_FENCE_ENFORCED=1" <<<"$o" && grep -q "would change or drop session-erase settings" <<<"$o" && unchanged'
reset "$ENV0" "$VALUES0
global:
  operatorSessionErase:
    fenceEnforced: true"; printf '%s\n' "$FENCE_LIVE" > "$W/live-manifest"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "erase fence live and in VALUES: the upgrade proceeds (PASS)" '[[ $rc == 0 ]] && grep -q "RESULT: PASS" <<<"$o"'
reset "$ENV0" "$VALUES0
global:
  operatorSessionErase:
    fenceEnforced: true"; printf '%s\n' "$FENCE_LIVE" > "$W/live-manifest"; snap
o="$(UPGRADE_CONFIRM=yes STUB_FENCE_VALUE=0 run09 2026.12.5)"; rc=$?
expect "erase setting present but with another value in the render: refused (values are compared, not just names)" '[[ $rc != 0 ]] && grep -q "would change or drop session-erase settings" <<<"$o" && unchanged'
reset; printf '%s\n' 'kind: Deployment
        - { name: SESSION_ERASE_OWNER_API_ENABLED, value: "1" }' > "$W/live-manifest"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "member own-session erase live but missing from VALUES: refused (would turn it off), nothing changed" '[[ $rc != 0 ]] && grep -q "runs now, not in the render: Deployment/? SESSION_ERASE_OWNER_API_ENABLED=1" <<<"$o" && grep -q "would turn off member own-session erase" <<<"$o" && grep -q "operatorSessionErase.api.ownerEnabled: true in VALUES by hand" <<<"$o" && unchanged'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_MANIFEST_FAIL=1 run09 2026.12.5)"; rc=$?
expect "deployed manifest unreadable: refused (the erase check cannot run), nothing changed" '[[ $rc != 0 ]] && grep -q "deployed manifest" <<<"$o" && unchanged'
reset "$(grep -v CHART_VERSION <<<"$ENV0")"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "env.sh without CHART_VERSION: 09 pins CHART_VERSION=0.7.115 after RELEASE_VERSION (06/08 pull at it), 03 sees it" '[[ $rc == 0 ]] && grep -A1 "^export RELEASE_VERSION=" "$SK/env.sh" | grep -q "^export CHART_VERSION=.0.7.115.  *# chart of release 2026.12.5 (added by 09-upgrade.sh)$" && grep -q "STUB03 RELEASE_VERSION=2026.12.5 CHART_VERSION=0.7.115" "$W/03.log"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=early run09 2026.12.5 --enforce-capture-policy)"; rc=$?
expect "03 stops before Helm: FAIL, env.sh and VALUES restored, 07 not run" '[[ $rc == 1 ]] && grep -q "RESULT: FAIL" <<<"$o" && grep -q "restored" <<<"$o" && [[ "$(envsum)" == "$E0" && "$(valsum)" == "$V0" && ! -e "$W/07.log" ]] && grep -q "Nothing to roll back" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=early_ro run09 2026.12.5)"; rc=$?
chmod 600 "$SK/env.sh"
expect "03 stops before Helm and env.sh can't be restored: FAIL, says NOT restored with the cp commands, never 'Nothing to roll back'" '[[ $rc == 1 ]] && grep -q "COULD NOT RESTORE" <<<"$o" && grep -q "NOT restored" <<<"$o" && ! grep -q "^==> Nothing to roll back$" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=interrupt run09 2026.12.5)"; rc=$?
expect "interrupted during 03 before Helm changed: exit 130, env.sh and VALUES restored" '[[ $rc == 130 ]] && grep -q "interrupted before Helm changed anything" <<<"$o" && [[ "$(envsum)" == "$E0" && "$(valsum)" == "$V0" ]]'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=interrupt_deployed run09 2026.12.5)"; rc=$?
expect "interrupted after the new revision deployed: rollback target pinned to the pre-attempt revision 7 (not 8)" '[[ $rc == 130 ]] && grep -q "Helm may have changed" <<<"$o" && grep -q "rollback agent-relay 7;" <<<"$o" && ! grep -q "rollback agent-relay 8" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=interrupt_failed run09 2026.12.5)"; rc=$?
expect "interrupted after a failed revision, attempt from the deployed revision: the do-not-roll-back note is shown" '[[ $rc == 130 ]] && grep -q "rollback agent-relay 7;" <<<"$o" && grep -q "do not roll back" <<<"$o"'
reset "$ENV0" "$VALUES0" "6 superseded 0.7.80
7 deployed 0.7.91
8 failed 0.7.115 Upgrade failed: context deadline exceeded"; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=interrupt_failed run09 2026.12.5)"; rc=$?
expect "interrupted retry after an EARLIER failed revision: rollback to 7, no do-not-roll-back note" '[[ $rc == 130 ]] && grep -q "rollback agent-relay 7;" <<<"$o" && ! grep -q "do not roll back" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=helmfail run09 2026.12.5)"; rc=$?
expect "helm upgrade fails (failed revision): FAIL, rollback to revision 7 printed, env.sh kept for the rerun" '[[ $rc == 1 ]] && grep -q "RESULT: FAIL" <<<"$o" && grep -q "rollback agent-relay 7 " <<<"$o" && grep -q "2026.12.5" "$SK/env.sh"'
expect "a failure that is not a pre-upgrade hook prints the rollback steps, not 'don't roll back'" 'grep -q "Rollback (only if" <<<"$o" && ! grep -q "Don.t roll back" <<<"$o"'
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "rerun after a failed revision: allowed (warns), upgrades, PASS" '[[ $rc == 0 ]] && grep -q "latest revision 8 is failed" <<<"$o" && grep -q "RESULT: PASS" <<<"$o"'
FIRST="$(ls -d "$T"/state/upgrades/*/ | head -n1)"
expect "retry: rollback restores the FIRST attempt's env.sh copy (RELEASE_VERSION 2026.11.24), not the retry's" 'grep -q "cp .${FIRST%/}/env.sh.before" <<<"$o" && grep -q "RELEASE_VERSION 2026.11.24, what revision 7 runs" <<<"$o" && grep -q "2026.12.5" "$(ls -d "$T"/state/upgrades/*/ | tail -n1)env.sh.before"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=hookfail run09 2026.12.5)"; rc=$?
expect "failed in a pre-upgrade hook: FAIL, says don't roll back (Helm applied nothing), no helm rollback command" '[[ $rc == 1 ]] && grep -q "RESULT: FAIL" <<<"$o" && grep -q "Don.t roll back: revision 8 failed in a pre-upgrade hook" <<<"$o" && ! grep -q "rollback agent-relay 7 --wait" <<<"$o" && ! grep -q "delete job" <<<"$o"'
expect "pre-upgrade hook failure: tells how to give up on the target (restore env.sh/VALUES copies)" 'grep -q "To give up on 2026.12.5 instead: cp .*env.sh.before" <<<"$o"'
reset "$ENV0" "$VALUES0" "6 superseded 0.7.80
7 deployed 0.7.91
8 failed 0.7.115 Upgrade failed: context deadline exceeded"; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=hookfail run09 2026.12.5)"; rc=$?
expect "hook failure after an EARLIER failed attempt (revision 8): normal rollback steps, never 'don't roll back'" '[[ $rc == 1 ]] && ! grep -q "Don.t roll back" <<<"$o" && grep -q "rollback agent-relay 7 --wait" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=hookfail STUB_HISTORY_FAIL_AFTER_03=1 run09 2026.12.5)"; rc=$?
expect "history unreadable after a hook failure: never claims Helm applied nothing" '! grep -q "Don.t roll back" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_07_RC=1 run09 2026.12.5)"; rc=$?
expect "07 fails after the upgrade: FAIL with rollback steps" '[[ $rc == 1 ]] && grep -q "RESULT: FAIL" <<<"$o" && grep -q "Rollback" <<<"$o"'
reset; snap
o="$(UPGRADE_CONFIRM=yes STUB_03=table run09 2026.12.5)"; rc=$?
expect "03 non-zero but chart deployed and 07 passed: CHECK (exit 2), never PASS" '[[ $rc == 2 ]] && grep -q "RESULT: CHECK" <<<"$o"'
reset "$ENV0
export RELEASE_VERSION=2026.11.24"; snap
o="$(UPGRADE_CONFIRM=yes run09 2026.12.5)"; rc=$?
expect "env.sh assigning RELEASE_VERSION twice: refused, env.sh restored, 03 not run" '[[ $rc != 0 ]] && grep -q "set 2 times" <<<"$o" && [[ "$(envsum)" == "$E0" && ! -e "$W/03.log" ]]'

# --- the real chart 0.7.115: the keys 09 writes render the variables 09 checks --
# (needs the chart: CHART_115_DIR=<dir holding agent-relay/>, or a pull from ghcr.io)
CH="${CHART_115_DIR:-}"
REALHELM="$(PATH="${PATH#"$T/bin:"}" command -v helm || true)"
if [[ -z "$CH" && -n "$REALHELM" ]]; then CH="$T/chart"; mkdir -p "$CH"; "$REALHELM" pull oci://ghcr.io/agentworkforce/charts/agent-relay --version 0.7.115 --untar --untardir "$CH" >/dev/null 2>&1 || CH=""; fi
if [[ -n "$CH" && -n "$REALHELM" ]]; then
  printf '%s\n' "$VALUES0" > "$T/real.yaml"
  SV="$(sed -n '/^set_values() {/,/^}/p' "$KIT/lib.sh")"
  KEYS="$(sed -nE 's/^  CAP_KEYS="(.*)"$/\1/p' "$KIT/09-upgrade.sh" | sed -e 's/\\"/"/g' -e 's/\$CAP/enforce/g')"
  ( VALUES="$T/real.yaml"; eval "$SV"; set_values "$KEYS" )
  out="$("$REALHELM" template agent-relay "$CH/agent-relay" -f "$CH/agent-relay/values-eks.yaml" -f "$CH/agent-relay/values-eks-rds-native.yaml" -f "$T/real.yaml" 2>&1)"
  expect "real chart 0.7.115 + the keys 09 writes: both variables render as enforce (09's own check)" \
    'grep -qE "name: RELAYHISTORY_SELFHOST_CAPTURE_POLICY_UPLOADS, value: \"?enforce\"?" <<<"$out" && grep -qE "name: SELFHOST_CAPTURE_POLICY_UPLOADS, value: \"?enforce\"?" <<<"$out"'
  expect "09 checks the render with exactly that pattern" 'grep -qF "grep -qE \"name: \$var, value: \\\"?\$CAP\\\"?\"" "$KIT/09-upgrade.sh"'
else
  echo "SKIP  real-chart render of the capture-policy keys (no chart 0.7.115: set CHART_115_DIR)"
fi

echo; echo "upgrade tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
