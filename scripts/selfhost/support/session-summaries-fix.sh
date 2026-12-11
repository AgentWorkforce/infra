#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016  # A && echo PASS || record-FAIL is intended; SQL dollar quotes are literal
# Agent Relay self-host: show each session's short summary in the dashboard Sessions list.
#
# What it does
#   1. DIAGNOSE (read-only): chart version, the two summary flags, running images, and how many
#      sessions in the database already have a short summary, a title and a project.
#   2. FIX (asks y/N): helm upgrade --reuse-values on the SAME chart version, turning on
#        relay-webapp.runtime.sessionShortSummariesEnabled=true      (dashboard asks for summaries)
#        sessions-pipeline.sessionReadApi.summaries.listShortSummary=true (reader serves them)
#      Nothing else changes: images, other values and data stay as they are. relay-control and
#      relay-webapp images are checked before and after, and the script stops if either moved.
#   3. VERIFY: both flags are live in the running pods, and the images are unchanged.
#
# Run:   bash session-summaries-fix.sh            (then send back the .txt it writes in this folder)
# Env:   NS (default agent-relay), RELEASE (default agent-relay), SKIP_DB=1 to skip the database count.
set -uo pipefail
NS="${NS:-agent-relay}"
RELEASE="${RELEASE:-agent-relay}"
CHART="oci://ghcr.io/agentworkforce/charts/agent-relay"
OUT="session-summaries-fix-$(date -u +%Y%m%dT%H%M%SZ).txt"
exec > >(tee "$OUT") 2>&1

hdr() { printf '\n== %s ==\n' "$1"; }
img() { kubectl -n "$NS" get deploy "$1" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null; }
envof() { kubectl -n "$NS" get deploy "$1" -o jsonpath="{.spec.template.spec.containers[0].env[?(@.name==\"$2\")].value}" 2>/dev/null; }
READAPI=$(kubectl -n "$NS" get deploy -o name 2>/dev/null | sed 's|deployment.apps/||' | grep -E 'read-api$' | head -1)

hdr "Install"
command -v helm >/dev/null && command -v kubectl >/dev/null || { echo "FAIL: needs helm and kubectl"; exit 1; }
CHARTVER=$(helm -n "$NS" list -f "^${RELEASE}\$" -o json | sed -n 's/.*"chart":"agent-relay-\([^"]*\)".*/\1/p')
[ -n "$CHARTVER" ] || { echo "FAIL: helm release $RELEASE not found in namespace $NS"; exit 1; }
echo "release=$RELEASE namespace=$NS chart=agent-relay-$CHARTVER read-api deployment=${READAPI:-<not found>}"
[ -n "$READAPI" ] || { echo "FAIL: no *read-api deployment in $NS"; exit 1; }

hdr "Diagnose: flags"
WEB_FLAG=$(envof relay-webapp DASHBOARD_SESSION_SHORT_SUMMARIES_ENABLED)
READER_DIRECT=$(envof relay-webapp DASHBOARD_SESSION_READ_API_ENABLED)
API_FLAG=$(envof "$READAPI" READ_API_LIST_SHORT_SUMMARY_ENABLED)
echo "dashboard reads sessions from the reader (DASHBOARD_SESSION_READ_API_ENABLED): ${READER_DIRECT:-off}"
echo "dashboard asks for short summaries (DASHBOARD_SESSION_SHORT_SUMMARIES_ENABLED): ${WEB_FLAG:-off}"
echo "reader serves short summaries in the list (READ_API_LIST_SHORT_SUMMARY_ENABLED): ${API_FLAG:-off}"
if [ "$READER_DIRECT" != "true" ]; then
  echo "STOP: the dashboard does not read the session reader directly; this fix does not apply. Send this file back."; exit 1
fi

hdr "Diagnose: images (must not change)"
CTRL_BEFORE=$(img relay-control); WEB_BEFORE=$(img relay-webapp)
echo "relay-control: $CTRL_BEFORE"; echo "relay-webapp:  $WEB_BEFORE"; echo "reader:        $(img "$READAPI")"

if [ "${SKIP_DB:-0}" != "1" ]; then
  hdr "Diagnose: sessions database (read-only counts, no session text)"
  Q='BEGIN READ ONLY; SET LOCAL statement_timeout = $$10s$$; SELECT harness, count(*) AS sessions, count(short_summary) AS with_short_summary, count(title) AS with_title, count(project_id) AS with_project, count(event_project_id) AS project_on_events FROM sessions.session_directory WHERE deleted_at IS NULL GROUP BY harness ORDER BY harness; COMMIT;'
  PGIMG=ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3
  OV=$(cat <<JSON
{"spec":{"restartPolicy":"Never","automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":26,"runAsGroup":26,"seccompProfile":{"type":"RuntimeDefault"}},"volumes":[{"name":"ca","configMap":{"name":"rds-ca"}}],"containers":[{"name":"summary-counts","image":"$PGIMG","command":["bash","-c","psql \"\$U\" -X -v ON_ERROR_STOP=1 -P pager=off -c \"\$Q\""],"env":[{"name":"Q","value":"$(printf '%s' "$Q" | sed 's/\$/$$/g')"},{"name":"PGSSLMODE","value":"verify-full"},{"name":"PGSSLROOTCERT","value":"/ca/ca.crt"},{"name":"PGCONNECT_TIMEOUT","value":"15"},{"name":"U","valueFrom":{"secretKeyRef":{"name":"agent-relay-secrets","key":"HOOPDB_MIGRATION_URL"}}}],"securityContext":{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}},"volumeMounts":[{"name":"ca","mountPath":"/ca","readOnly":true}]}]}}
JSON
)
  kubectl -n "$NS" run "summary-counts-$RANDOM" --rm -i --quiet --restart=Never --image="$PGIMG" --overrides="$OV" </dev/null 2>&1 | grep -v -E "couldn't attach|deleted" || echo "(database count unavailable; continuing)"
  echo "Reading it: with_short_summary > 0 while the flags are off means the summaries exist and only the list hides them."
  echo "with_project lower than project_on_events = sessions with no project in the list (Claude subagents); fixed by the next services image, not by this script."
fi

if [ "$WEB_FLAG" = "true" ] && [ "$API_FLAG" = "true" ]; then
  hdr "Result"; echo "PASS: both flags already on; nothing to change."; echo "Output: $OUT"; exit 0
fi

hdr "Fix"
echo "Will run: helm upgrade $RELEASE $CHART --version $CHARTVER --reuse-values \\"
echo "  --set relay-webapp.runtime.sessionShortSummariesEnabled=true \\"
echo "  --set sessions-pipeline.sessionReadApi.summaries.listShortSummary=true"
read -r -p "Apply? [y/N] " ANS </dev/tty
case "$ANS" in y|Y|yes|YES) ;; *) echo "Not applied. Output: $OUT"; exit 0 ;; esac

# Server-side dry run first: a refusal changes nothing.
TMP=$(mktemp -d)
if ! helm -n "$NS" upgrade "$RELEASE" "$CHART" --version "$CHARTVER" --reuse-values \
    --set relay-webapp.runtime.sessionShortSummariesEnabled=true \
    --set sessions-pipeline.sessionReadApi.summaries.listShortSummary=true \
    --dry-run=server > "$TMP/dry.txt" 2>&1; then
  echo "FAIL: dry run refused (no change made):"; tail -5 "$TMP/dry.txt"; exit 1
fi
helm -n "$NS" upgrade "$RELEASE" "$CHART" --version "$CHARTVER" --reuse-values \
  --set relay-webapp.runtime.sessionShortSummariesEnabled=true \
  --set sessions-pipeline.sessionReadApi.summaries.listShortSummary=true \
  --wait --timeout 10m 2>&1 | grep -E "^(Release|STATUS|REVISION|Error)" || true
kubectl -n "$NS" rollout status deploy/relay-webapp --timeout=180s
kubectl -n "$NS" rollout status "deploy/$READAPI" --timeout=180s

hdr "Verify"
FAILS=0
[ "$(envof relay-webapp DASHBOARD_SESSION_SHORT_SUMMARIES_ENABLED)" = "true" ] && echo "PASS dashboard flag on" || { echo "FAIL dashboard flag"; FAILS=1; }
[ "$(envof "$READAPI" READ_API_LIST_SHORT_SUMMARY_ENABLED)" = "true" ] && echo "PASS reader flag on" || { echo "FAIL reader flag"; FAILS=1; }
SERVED=$(kubectl -n "$NS" exec deploy/relay-webapp -c dashboard -- sh -c 'cat /usr/share/nginx/html/runtime-config.js 2>/dev/null' | grep -o 'sessionShortSummaries: *[a-z]*')
[ "$SERVED" = "sessionShortSummaries: true" ] && echo "PASS dashboard serves sessionShortSummaries: true" || { echo "FAIL dashboard runtime config: ${SERVED:-missing}"; FAILS=1; }
[ "$(img relay-control)" = "$CTRL_BEFORE" ] && echo "PASS relay-control image unchanged" || { echo "FAIL relay-control image changed: $(img relay-control)"; FAILS=1; }
[ "$(img relay-webapp)" = "$WEB_BEFORE" ] && echo "PASS relay-webapp image unchanged" || { echo "FAIL relay-webapp image changed: $(img relay-webapp)"; FAILS=1; }
hdr "Result"
if [ "$FAILS" = 0 ]; then
  echo "PASS. Reload the dashboard Sessions page (hard refresh): each session shows its short summary under the title."
else
  echo "FAIL: see the lines above. Send this file back."
fi
echo "Output: $OUT"
