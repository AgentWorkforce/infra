#!/usr/bin/env bash
# 10  CHANGES THE INSTALL (once). Turns on Sessions agent search. Until it runs,
#     Sessions reads filtered by agent (dashboard "@<agent>") answer
#     501 agent_filter_not_ready. The EKS equivalent of the GCP guide's step 17.
#   bash 10-agent-search.sh                  diagnose; if needed, plan, ask y/N, apply, verify
#   bash 10-agent-search.sh --check          read-only: is agent search active?
#   AGENT_SEARCH_FRESH_INSTALL=1 bash 10-agent-search.sh   only on an install that has
#                                            never had a session (deleted ones included)
# Run it after the first session has uploaded (or with the fresh-install flag on
# a brand-new install). It uses the release's own image, the agent-relay-worker
# service account, agent-relay-secrets/HOOPDB_MIGRATION_URL and rds-ca; no new
# credentials. The apply pauses uploads (ingest-edge) and the search indexer for
# about a minute and restores both replica counts, on failure too. Safe to rerun:
# an active install is a no-op.
source "$(dirname "$0")/lib.sh"
need kubectl jq curl
CHECK_ONLY=0
for a in "$@"; do case "$a" in --check) CHECK_ONLY=1 ;; *) die "unknown option $a" ;; esac; done
AGENT_SEARCH_NS="$NAMESPACE"
activate_agent_search() (
  set +e -uo pipefail
  ns="${AGENT_SEARCH_NS:-agent-relay}"
  _k() { kubectl --context "$KUBE_CONTEXT" -n "$ns" "$@"; }
  say() { printf '    %s\n' "$*"; }
  cm=agent-search-activation pod=agent-search-activation
  secret="${HOOPDB_JOB_SECRET:-agent-relay-secrets}" key="${HOOPDB_JOB_KEY:-HOOPDB_MIGRATION_URL}"
  sa="${AGENT_SEARCH_SA:-agent-relay-worker}" cacm="${AGENT_SEARCH_CA_CM:-rds-ca}"
  ie=agent-relay-ingest-edge si=agent-relay-search-indexer
  fresh=(); [ "${AGENT_SEARCH_FRESH_INSTALL:-0}" = 1 ] && fresh=(--fresh-install)
  for t in kubectl jq curl; do command -v "$t" >/dev/null || { say "FAIL $t is not installed"; return 1; }; done

  # --- inputs, all from the release ---------------------------------------
  img="${SERVICES_IMAGE:-$(_k get deploy "$si" -o json 2>/dev/null | jq -r '[.spec.template.spec.containers[].image | select(test("sessions-pipeline"))][0] // empty')}"
  [[ "$img" == *@sha256:* ]] || { say "FAIL can't read the sessions-pipeline image (digest form) from deploy/$si; set SERVICES_IMAGE"; return 1; }
  for d in "$ie" "$si"; do _k get deploy "$d" >/dev/null 2>&1 || { say "FAIL deploy/$d not found in $ns"; return 1; }; done
  _k get sa "$sa" >/dev/null 2>&1 || { say "FAIL serviceaccount $sa not found"; return 1; }
  _k get cm "$cacm" >/dev/null 2>&1 || { say "FAIL configmap $cacm (RDS CA) not found"; return 1; }
  [ -n "$(_k get secret "$secret" -o "jsonpath={.data.$key}" 2>/dev/null)" ] || { say "FAIL secret $secret has no $key"; return 1; }
  rev="${CATALOG_REV:-}"
  if [ -z "$rev" ]; then
    repo="${img%@*}"; repo="${repo#ghcr.io/}"; dig="${img#*@}"
    tok="$(curl -fsS "https://ghcr.io/token?scope=repository:$repo:pull" | jq -r .token)" &&
    man="$(curl -fsS -H "Authorization: Bearer $tok" -H 'Accept: application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json' "https://ghcr.io/v2/$repo/manifests/$dig")" &&
    { m1="$(jq -r '[.manifests[]? | select(.platform.os=="linux")][0].digest // empty' <<<"$man")"
      [ -z "$m1" ] || man="$(curl -fsS -H "Authorization: Bearer $tok" -H 'Accept: application/vnd.oci.image.manifest.v1+json' "https://ghcr.io/v2/$repo/manifests/$m1")"; } &&
    rev="$(curl -fsSL -H "Authorization: Bearer $tok" "https://ghcr.io/v2/$repo/blobs/$(jq -r .config.digest <<<"$man")" | jq -r '.config.Labels["org.opencontainers.image.revision"] // empty')"
  fi
  [[ "$rev" =~ ^[0-9a-f]{40}$ ]] || { say "FAIL can't read the image's source revision; set CATALOG_REV=<40-hex commit>"; return 1; }
  say "image $img"; say "source AgentWorkforce/relayhistory-pipeline@$rev"

  work="$(mktemp -d)" || return 1
  curl -fsSL -o "$work/activation.ts" "https://raw.githubusercontent.com/AgentWorkforce/relayhistory-pipeline/$rev/scripts/native-agent-catalog-activation.ts" \
    || { say "FAIL can't fetch native-agent-catalog-activation.ts at $rev"; rm -rf "$work"; return 1; }
  cat > "$work/check.ts" <<'TS'
// Read-only: the read API's agent_filter_not_ready predicate, verbatim.
import { inTransaction, openHoopDb } from "../src/shared/db.ts";
const db = openHoopDb();
try {
  const r = await inTransaction(db, async (tx) => {
    await tx.query("SET TRANSACTION READ ONLY");
    return tx.query<{ ready: boolean; completed_at: string | null }>(
      `SELECT EXISTS (SELECT 1 FROM sessions.session_directory_catalog_rollout AS r
                       WHERE r.singleton AND r.completed_at IS NOT NULL) AS ready,
              (SELECT completed_at FROM sessions.session_directory_catalog_rollout WHERE singleton) AS completed_at`);
  });
  const row = r.rows[0]!;
  console.log(JSON.stringify({ agentFilterReady: row.ready, completedAt: row.completed_at }));
  process.exitCode = row.ready ? 0 : 3;
} catch { console.error("agent_search_check_failed"); process.exitCode = 1; } finally { await db.end(); }
TS
  _k create configmap "$cm" --from-file=activation.ts="$work/activation.ts" --from-file=check.ts="$work/check.ts" \
    --dry-run=client -o yaml | _k apply -f - >/dev/null || { say "FAIL can't create configmap $cm"; rm -rf "$work"; return 1; }
  rm -rf "$work"
  cleanup() { _k delete pod "$pod" --ignore-not-found --wait=false >/dev/null 2>&1; _k delete cm "$cm" --ignore-not-found >/dev/null 2>&1; }

  # run_pod <script path under /app/scripts> [args...]: prints the last log line, returns the exit code
  run_pod() {
    local entry="$1"; shift
    _k delete pod "$pod" --ignore-not-found --wait=true >/dev/null 2>&1
    jq -n --arg pod "$pod" --arg img "$img" --arg sa "$sa" --arg cm "$cm" --arg cacm "$cacm" \
          --arg secret "$secret" --arg key "$key" --arg entry "$entry" --arg args "$*" '($args | split(" ") | map(select(. != ""))) as $a |
     { apiVersion: "v1", kind: "Pod", metadata: { name: $pod, labels: { "app.kubernetes.io/name": "agent-search-activation" } },
       spec: { restartPolicy: "Never", serviceAccountName: $sa, automountServiceAccountToken: false,
         securityContext: { runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, fsGroup: 1000, seccompProfile: { type: "RuntimeDefault" } },
         volumes: [ { name: "tmp", emptyDir: { sizeLimit: "64Mi" } },
                    { name: "ca", configMap: { name: $cacm } },
                    { name: "script", configMap: { name: $cm } } ],
         containers: [ { name: "catalog", image: $img, workingDir: "/app",
           command: (["bun", ("/app/scripts/" + $entry)] + $a),
           env: [ { name: "HOOPDB_DB_MODE", value: "selfhosted" },
                  { name: "HOOPDB_URL", valueFrom: { secretKeyRef: { name: $secret, key: $key } } },
                  { name: "NODE_EXTRA_CA_CERTS", value: "/etc/catalog-ca/ca.crt" },
                  { name: "HOME", value: "/tmp" } ],
           securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
           volumeMounts: [ { name: "tmp", mountPath: "/tmp" },
             { name: "ca", mountPath: "/etc/catalog-ca", readOnly: true },
             { name: "script", mountPath: "/app/scripts/native-agent-catalog-activation.ts", subPath: "activation.ts", readOnly: true },
             { name: "script", mountPath: "/app/scripts/agent-search-check.ts", subPath: "check.ts", readOnly: true } ] } ] } }' \
      | _k apply -f - >/dev/null || { echo '{"error":"cannot create pod"}'; return 1; }
    local p="" t=0
    until p="$(_k get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null)"; [ "$p" = Succeeded ] || [ "$p" = Failed ]; do
      sleep 3; t=$((t + 3)); [ $t -lt 300 ] || { echo "{\"error\":\"pod still ${p:-pending} after 5 min\"}"; _k describe pod "$pod" | tail -n 15 >&2; return 1; }
    done
    _k logs "$pod" 2>/dev/null | tail -n 1
    local code; code="$(_k get pod "$pod" -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}' 2>/dev/null)"
    return "${code:-1}"
  }
  check() { local o rc; o="$(run_pod agent-search-check.ts)"; rc=$?; say "check: $o"; return $rc; }
  plan() { PLAN="$(run_pod native-agent-catalog-activation.ts --plan ${fresh[@]+"${fresh[@]}"})"; local rc=$?; say "plan: $PLAN"; return $rc; }

  # --- 1. diagnose ----------------------------------------------------------
  printf '\n==> agent search: diagnose (read-only)\n'
  check; rc=$?
  if [ $rc = 0 ]; then say "PASS agent search is already active; nothing to do"; cleanup; return 0; fi
  [ $rc = 3 ] || { say "FAIL the read-only check did not complete (exit $rc): see above"; cleanup; return 1; }
  say "NEEDED: agent filter reads answer 501 agent_filter_not_ready until activation"
  if [ "${AGENT_SEARCH_CHECK_ONLY:-0}" = 1 ]; then cleanup; return 3; fi
  plan; rc=$?
  [ $rc = 0 ] || [ $rc = 2 ] || { say "FAIL the plan did not complete (exit $rc)"; cleanup; return 1; }
  if [ "$(jq -r '.counts.liveRows // -1' <<<"$PLAN" 2>/dev/null)" = 0 ] && [ ${#fresh[@]} = 0 ]; then
    say "no sessions yet: upload one session first, or (only if this install has NEVER had a session, deleted ones included)"
    say "rerun with AGENT_SEARCH_FRESH_INSTALL=1"; cleanup; return 1
  fi

  # --- 2. apply (y/N) -------------------------------------------------------
  printf '\n==> agent search: apply\n'
  say "This pauses uploads ($ie) and the indexer ($si) for about a minute, plans, applies, then restores them."
  if [ "${AGENT_SEARCH_YES:-0}" != 1 ]; then
    local_ans=""; read -r -p "    Activate agent search now? [y/N] " local_ans </dev/tty || local_ans=""
    [[ "$local_ans" =~ ^[Yy]([Ee][Ss])?$ ]] || { say "skipped: nothing changed"; cleanup; return 1; }
  fi
  IE_N="$(_k get deploy "$ie" -o jsonpath='{.spec.replicas}')" SI_N="$(_k get deploy "$si" -o jsonpath='{.spec.replicas}')"
  [[ "$IE_N" =~ ^[0-9]+$ && "$SI_N" =~ ^[0-9]+$ ]] || { say "FAIL can't read replica counts; nothing was scaled"; cleanup; return 1; }
  say "saved replicas: $ie=$IE_N $si=$SI_N"
  pause() { local sel; sel="$(_k get deploy "$1" -o json | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')"
    [ -n "$sel" ] && _k scale deploy/"$1" --replicas=0 >/dev/null || return 1
    local t=0; until [ -z "$(_k get pods -l "$sel" -o name 2>/dev/null)" ]; do sleep 3; t=$((t + 3)); [ $t -lt 600 ] || return 1; done; }
  resume() { _k scale deploy/"$si" --replicas="$SI_N" >/dev/null; _k scale deploy/"$ie" --replicas="$IE_N" >/dev/null
    _k rollout status deploy/"$si" --timeout=10m >/dev/null && _k rollout status deploy/"$ie" --timeout=10m >/dev/null \
      && say "resumed $ie=$IE_N $si=$SI_N" || say "FAIL writers did not become ready: kubectl -n $ns get deploy $ie $si"; }
  trap 'resume; cleanup' INT TERM
  done_ok=0
  if pause "$ie" && sleep 60 && pause "$si"; then
    for attempt in 1 2 3; do
      plan; rc=$?
      if [ $rc = 0 ] && [ "$(jq -r .eligible <<<"$PLAN")" = true ]; then
        fp="$(jq -r .fingerprint <<<"$PLAN")"
        out="$(run_pod native-agent-catalog-activation.ts --apply "$fp" ${fresh[@]+"${fresh[@]}"})"; rc=$?; say "apply: $out"
        if [ $rc = 0 ] && [ "$(jq -r .activated <<<"$out" 2>/dev/null)" = true ]; then done_ok=1; break; fi
        say "apply refused (exit $rc); planning again"; continue
      fi
      # Only "unprojected" above 0: the indexer had not caught up. Let it run a minute.
      if [ $rc = 2 ] && jq -e '.counts | to_entries | all(.key == "liveRows" or .key == "unprojected" or .value == 0)' <<<"$PLAN" >/dev/null 2>&1 \
         && [ "$attempt" -lt 3 ]; then
        say "indexer behind (unprojected > 0): resuming it for a minute"
        _k scale deploy/"$si" --replicas="$SI_N" >/dev/null; sleep 60; pause "$si" || break; continue
      fi
      say "FAIL plan is not eligible: send this JSON line to Agent Relay support"; break
    done
  else
    say "FAIL couldn't pause $ie/$si"
  fi
  resume; trap - INT TERM

  # --- 3. verify (read-only) -----------------------------------------------
  printf '\n==> agent search: verify\n'
  check; rc=$?; cleanup
  if [ $done_ok = 1 ] && [ $rc = 0 ]; then say "PASS agent search active (Sessions @<agent> no longer answers agent_filter_not_ready)"; return 0; fi
  say "FAIL agent search is not active"; return 1
)

log "Sessions agent search (agent_filter_not_ready)"
if (( CHECK_ONLY )); then AGENT_SEARCH_CHECK_ONLY=1 activate_agent_search; else activate_agent_search; fi
