#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2012  # A && echo PASS || record-FAIL is intended; ls of one fixed name
# relay-control messaging fix (include_stale), done safely: PRECHECK -> BACKUP -> PREFLIGHT -> UPGRADE -> VERIFY.
# Moves ONLY relay-control, on a running install, to relay-control 0.5.49-include-stale
# (the agent-relay chart 0.7.131+ default; relay-control #460 sends include_stale=1, which relaycast
# accepts, so relay join and agent-to-agent messaging work). Its one new migration is
# 0113_flow_provider_grants (additive, forward only): the preflight and verify steps check for it.
#   bash relay-control-upgrade.sh             # does everything; asks y/N before the backup and before the upgrade
#   bash relay-control-upgrade.sh --dry-run   # all checks + backup-target detection + helm --dry-run; changes nothing
# Env: NS / RELEASE (default agent-relay), CHART_VER (default: the chart version already deployed;
#      helm --reuse-values on that version keeps every other value), ASSUME_YES=1 (no prompts).
# Writes relay-control-upgrade-<time>.txt. Send it to Agent Relay support.
# Rollback (prints the exact revision below): helm -n <namespace> rollback <release> <REV> --wait
set -uo pipefail
NS="${NS:-agent-relay}"
REL="${RELEASE:-agent-relay}"
CHART_OCI=oci://ghcr.io/agentworkforce/charts/agent-relay
CHART_VER="${CHART_VER:-}"
# relay-control 0.5.49-include-stale (0de8e2c, run 48621347226): the relay-control chart default.
FIXED=sha256:a0d6e0f9fe18e0a51de80522a56c71e13727ffe67428742f86edea5fd32478da
PG_IMG=ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
unset HELM_CHART   # the install kit may set this to a local path; never use it here
OUT="relay-control-upgrade-$(date +%Y%m%d-%H%M%S).txt"; exec > >(tee "$OUT") 2>&1
CHANGED=0
die()  { echo; echo "STOP: $*"
         if [ $CHANGED = 1 ]; then echo "The upgrade HAD STARTED (migration 0113 may be applied). Do not re-run blindly; send $OUT to Agent Relay support."
         else echo "Nothing was changed. Send $OUT to Agent Relay support."; fi; exit 1; }
step() { printf '\n==== %s ====\n' "$*"; }
ask()  { [ $DRY = 1 ] && { echo "(dry-run: skipping) $1"; return 1; }
         [ "${ASSUME_YES:-}" = 1 ] && { echo "$1 [auto-yes]"; return 0; }
         printf '%s [y/N] ' "$1"; read -r a </dev/tty; [ "$a" = y ] || [ "$a" = Y ]; }

# Run SQL in a short-lived pod with the Control DB URL from the cluster Secret (never printed).
cdb() { # $1 = psql flags, $2 = SQL (no single quotes; use $$$$x$$$$ for literals)
python3 - "$PG_IMG" "$1" "$2" "$CDB_KEY" <<'PY' > "$TMPD/ov.json"
import json,sys
img,flags,q,key=sys.argv[1:]
print(json.dumps({"spec":{"restartPolicy":"Never","automountServiceAccountToken":False,
 "securityContext":{"runAsNonRoot":True,"runAsUser":26,"runAsGroup":26,"seccompProfile":{"type":"RuntimeDefault"}},
 "volumes":[{"name":"ca","configMap":{"name":"rds-ca"}}],
 "containers":[{"name":"cdb","image":img,"stdin":True,"command":["bash","-c","psql \"$U\" -X -v ON_ERROR_STOP=1 "+flags+" -c \"$Q\""],
  "env":[{"name":"Q","value":q},{"name":"PGSSLMODE","value":"verify-full"},{"name":"PGSSLROOTCERT","value":"/ca/ca.crt"},{"name":"PGCONNECT_TIMEOUT","value":"15"},
         {"name":"U","valueFrom":{"secretKeyRef":{"name":"agent-relay-secrets","key":key}}}],
  "securityContext":{"allowPrivilegeEscalation":False,"readOnlyRootFilesystem":True,"capabilities":{"drop":["ALL"]}},
  "volumeMounts":[{"name":"ca","mountPath":"/ca","readOnly":True}]}]}},separators=(",",":")))
PY
kubectl -n "$NS" run "cdb-$RANDOM" --rm -i --restart=Never --image="$PG_IMG" --overrides="$(cat "$TMPD/ov.json")" 2>&1 \
  | grep -v -E '^pod .* deleted|If you don.t see a command prompt|^All commands and output'
}
TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT

step "1. PRECHECK"
echo "kube context: $(kubectl config current-context)   dry-run: $DRY   at: $(date -u +%FT%TZ)"
command -v helm >/dev/null || die "helm is not installed"
kubectl -n "$NS" get deploy relay-control >/dev/null 2>&1 || die "no deploy/relay-control in namespace $NS (wrong kube context?)"
REV=$(helm -n "$NS" history "$REL" --max 1 -o json 2>/dev/null | python3 -c 'import json,sys;h=json.load(sys.stdin);print(h[-1]["revision"])' 2>/dev/null) || die "helm release $REL not found"
CUR_CHART=$(helm -n "$NS" list -f "^$REL\$" -o json | python3 -c 'import json,sys;print(json.load(sys.stdin)[0]["chart"])')
CUR_IMG=$(kubectl -n "$NS" get deploy relay-control -o jsonpath='{.spec.template.spec.containers[0].image}')
echo "helm release: $REL revision $REV, chart $CUR_CHART"
echo "relay-control now: $CUR_IMG"
echo "ROLLBACK COMMAND (save this): helm -n $NS rollback $REL $REV --wait"
[ -n "$CHART_VER" ] || CHART_VER="${CUR_CHART#agent-relay-}"
[[ "$CHART_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cannot tell the deployed chart version from '$CUR_CHART' (set CHART_VER)"
[ "$CUR_CHART" = "agent-relay-$CHART_VER" ] || die "expected chart agent-relay-$CHART_VER, found $CUR_CHART: ask Agent Relay support before continuing (or set CHART_VER)"
if [[ "$CUR_IMG" == *"$FIXED"* ]]; then echo "relay-control is ALREADY on the fixed image."; ALREADY=1; else ALREADY=0; fi
CHART_REF="$CHART_OCI"
if ! helm show chart "$CHART_OCI" --version "$CHART_VER" >/dev/null 2>&1; then
  TGZ=$(ls "./agent-relay-$CHART_VER.tgz" 2>/dev/null | head -1)
  [ -n "$TGZ" ] || die "cannot pull $CHART_OCI $CHART_VER and no ./agent-relay-$CHART_VER.tgz here"
  CHART_REF="$TGZ"
fi
echo "chart source: $CHART_REF"

step "2. CONTROL DB PREFLIGHT (read-only)"
# Read with the Control DB migrations login (the runtime login cannot read the migration ledger).
KEYS=$(kubectl -n "$NS" get secret agent-relay-secrets -o jsonpath='{.data}' | python3 -c 'import json,sys;print(" ".join(json.load(sys.stdin)))')
CDB_KEY=""; for k in database-migrations-url database-owner-url; do [[ " $KEYS " == *" $k "* ]] && { CDB_KEY=$k; break; }; done
[ -n "$CDB_KEY" ] || die "agent-relay-secrets has neither database-migrations-url nor database-owner-url"
echo "Control DB login used for checks: secret key $CDB_KEY (value never printed)"
PF=$(cdb "-A -t -F ," "SELECT \$\$\$\$server\$\$\$\$, current_setting(\$\$\$\$server_version_num\$\$\$\$); SELECT \$\$\$\$latest\$\$\$\$, coalesce(max(name),\$\$\$\$none\$\$\$\$) FROM control_schema_migrations; SELECT \$\$\$\$has0113\$\$\$\$, count(*) FROM control_schema_migrations WHERE name LIKE \$\$\$\$0113%\$\$\$\$; SELECT \$\$\$\$flow_tables\$\$\$\$, count(*) FROM (VALUES (to_regclass(\$\$\$\$public.flow_repository_allowlists\$\$\$\$)),(to_regclass(\$\$\$\$public.flow_repository_tokens\$\$\$\$)),(to_regclass(\$\$\$\$public.flow_repository_run_revocations\$\$\$\$))) t(r) WHERE r IS NOT NULL; SELECT \$\$\$\$core_tables\$\$\$\$, count(*) FROM (VALUES (to_regclass(\$\$\$\$public.workspaces\$\$\$\$)),(to_regclass(\$\$\$\$public.users\$\$\$\$)),(to_regclass(\$\$\$\$public.integration_connections\$\$\$\$))) t(r) WHERE r IS NOT NULL; SELECT \$\$\$\$db_host\$\$\$\$, coalesce(inet_server_addr()::text,\$\$\$\$-\$\$\$\$);")
echo "$PF"
v() { echo "$PF" | awk -F, -v k="$1" '$1==k{print $2}'; }
SV=$(v server); LATEST=$(v latest); H13=$(v has0113); FT=$(v flow_tables); CT=$(v core_tables)
[ -n "$SV" ] || die "could not query the Control DB (see error above)"
[ "${SV:-0}" -ge 110000 ] || die "Postgres $SV is older than 11"
[ "$CT" = 3 ] || die "Control DB is missing core tables (found $CT of 3): wrong database?"
if [ "$ALREADY" = 0 ]; then
  [ "$H13" = 0 ] || die "migration 0113 is already recorded but relay-control is on the old image: send this file to Agent Relay support"
  [ "$FT" = 0 ] || die "flow_repository_* tables already exist ($FT of 3) without 0113: migration would fail"
  [[ "$LATEST" == 0112* ]] || echo "NOTE: newest migration is $LATEST (expected 0112...). Continuing; send this file if unsure."
  echo "PREFLIGHT OK: Postgres $SV, newest migration $LATEST, 0113 not applied, flow tables absent, core tables present."
fi

step "3. BACKUP (Control DB snapshot)"
if [ "$ALREADY" = 1 ]; then echo "skipped: already upgraded"; else
  DBHOST=$(kubectl -n "$NS" run "cdbh-$RANDOM" --rm -i --restart=Never --image="$PG_IMG" --overrides="$(python3 - "$PG_IMG" <<'PY'
import json,sys
img=sys.argv[1]
print(json.dumps({"spec":{"restartPolicy":"Never","automountServiceAccountToken":False,"securityContext":{"runAsNonRoot":True,"runAsUser":26},
 "containers":[{"name":"h","image":img,"stdin":True,"command":["bash","-c","echo \"$U\" | sed -E 's#^[a-z]+://([^@]*@)?([^:/?]+).*#\\2#'"],
 "env":[{"name":"U","valueFrom":{"secretKeyRef":{"name":"agent-relay-secrets","key":"database-url"}}}],
 "securityContext":{"allowPrivilegeEscalation":False,"readOnlyRootFilesystem":True,"capabilities":{"drop":["ALL"]}}}]}}))
PY
)" 2>/dev/null | grep -v -E '^pod .* deleted|If you don.t see|^All commands' | tail -1 | tr -d '\r')
  echo "Control DB host: $DBHOST"
  REGION=$(echo "$DBHOST" | sed -n -E 's/.*\.([a-z]{2}-[a-z]+-[0-9])\.rds\.amazonaws\.com$/\1/p')
  SNAP="agent-relay-control-before-0113-$(date -u +%Y%m%d%H%M)"
  if [ -n "$REGION" ] && command -v aws >/dev/null; then
    INST=$(aws rds describe-db-instances --region "$REGION" --query "DBInstances[?Endpoint.Address=='$DBHOST'].DBInstanceIdentifier" --output text 2>/dev/null)
    CLU=$(aws rds describe-db-clusters --region "$REGION" --query "DBClusters[?Endpoint=='$DBHOST' || ReaderEndpoint=='$DBHOST'].DBClusterIdentifier" --output text 2>/dev/null)
    if [ -n "$INST" ] && [ "$INST" != None ]; then
      echo "RDS instance: $INST  -> snapshot $SNAP"
      PREV=$(aws rds describe-db-snapshots --region "$REGION" --db-instance-identifier "$INST" --snapshot-type manual \
        --query "reverse(sort_by(DBSnapshots[?starts_with(DBSnapshotIdentifier,'agent-relay-control-before-0113-')],&SnapshotCreateTime))[0].[DBSnapshotIdentifier,Status,SnapshotCreateTime]" --output text 2>/dev/null)
      if [ -n "$PREV" ] && [ "$PREV" != None ]; then
        PID=$(echo "$PREV" | awk '{print $1}'); PST=$(echo "$PREV" | awk '{print $2}')
        echo "Existing pre-0113 snapshot: $PREV"
        if [ "$PST" = creating ]; then echo "waiting for it to finish (RDS snapshots can take 10-30 min)..."; aws rds wait db-snapshot-available --region "$REGION" --db-snapshot-identifier "$PID" || die "snapshot $PID did not become available"; PST=available; fi
        [ "$PST" = available ] && { echo "BACKUP OK: reusing $PID (0113 is still not applied, so it is a valid pre-upgrade backup)"; SNAP_DONE=1; }
      fi
      if [ "${SNAP_DONE:-0}" = 1 ]; then :
      elif ask "Create RDS snapshot $SNAP now (takes 10-30 minutes)?"; then
        aws rds create-db-snapshot --region "$REGION" --db-instance-identifier "$INST" --db-snapshot-identifier "$SNAP" --query DBSnapshot.Status --output text || die "snapshot failed"
        echo "waiting for snapshot (10-30 min; do not close this window)..."; aws rds wait db-snapshot-available --region "$REGION" --db-snapshot-identifier "$SNAP" || die "snapshot did not become available"
        echo "BACKUP OK: $SNAP available"
      elif [ $DRY = 0 ]; then die "backup declined"; fi
    elif [ -n "$CLU" ] && [ "$CLU" != None ]; then
      echo "Aurora cluster: $CLU  -> snapshot $SNAP"
      if ask "Create Aurora cluster snapshot $SNAP now?"; then
        aws rds create-db-cluster-snapshot --region "$REGION" --db-cluster-identifier "$CLU" --db-cluster-snapshot-identifier "$SNAP" --query DBClusterSnapshot.Status --output text || die "snapshot failed"
        aws rds wait db-cluster-snapshot-available --region "$REGION" --db-cluster-snapshot-identifier "$SNAP" || die "snapshot did not become available"
        echo "BACKUP OK: $SNAP available"
      elif [ $DRY = 0 ]; then die "backup declined"; fi
    else
      [ $DRY = 1 ] && echo "(dry-run) no RDS match for $DBHOST with current AWS credentials" || die "no RDS instance/cluster matches $DBHOST with your AWS credentials (set AWS_PROFILE/region and re-run)"
    fi
  else
    [ $DRY = 1 ] && echo "(dry-run) host is not RDS or aws CLI missing" || die "Control DB host is not an RDS endpoint or aws CLI is missing: ask Agent Relay support for the pg_dump path"
  fi
fi

step "4. UPGRADE relay-control only"
if [ "$ALREADY" = 1 ]; then echo "skipped: already on $FIXED"; else
  H=(helm -n "$NS" upgrade "$REL" "$CHART_REF" --version "$CHART_VER" --reuse-values --set-string relay-control.image.digest="$FIXED" --wait --timeout 15m)
  if [ $DRY = 1 ]; then
    "${H[@]}" --dry-run=server >"$TMPD/dry.txt" 2>&1 || "${H[@]}" --dry-run >"$TMPD/dry.txt" 2>&1 || { tail -5 "$TMPD/dry.txt"; die "helm dry-run failed"; }
    echo "helm dry-run OK. Rendered relay-control image: $(grep -o "relay-control@sha256:[0-9a-f]*" "$TMPD/dry.txt" | sort -u | tr '\n' ' ')"
    grep -q "relay-control@$FIXED" "$TMPD/dry.txt" && echo "DRY-RUN PASS: upgrade would set relay-control to the fixed digest and nothing else changes values." || die "dry-run did not render the fixed digest"
    exit 0
  fi
  ask "Upgrade relay-control to $FIXED now (other services untouched)?" || die "upgrade declined"
  CHANGED=1
  if ! "${H[@]}"; then
    if kubectl -n "$NS" rollout status deploy/relay-control --timeout=5m; then
      echo "helm --wait failed, but relay-control itself IS ready. Another resource held --wait (not ready below). Do NOT roll back relay-control."
      kubectl -n "$NS" get deploy,sts,job -o wide 2>/dev/null | awk 'NR==1 || $2 ~ /0\// || $2 ~ /^0/' | head -20
      echo "Continuing to verification."
    else
      die "relay-control did not become ready after the upgrade. Roll back: helm -n $NS rollback $REL $REV --wait"
    fi
  else
    kubectl -n "$NS" rollout status deploy/relay-control --timeout=5m || die "relay-control did not become ready. Roll back: helm -n $NS rollback $REL $REV --wait"
  fi
fi

step "5. VERIFY"
NOW=$(kubectl -n "$NS" get deploy relay-control -o jsonpath='{.spec.template.spec.containers[0].image}')
SEL=$(kubectl -n "$NS" get deploy relay-control -o json | python3 -c 'import json,sys;print(",".join(f"{k}={v}" for k,v in json.load(sys.stdin)["spec"]["selector"]["matchLabels"].items()))')
RUN=$(kubectl -n "$NS" get pods -l "$SEL" --field-selector=status.phase!=Succeeded,status.phase!=Failed -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.containerStatuses[0].imageID}{" "}{.status.containerStatuses[0].ready}{"\n"}{end}')
echo "deployment image: $NOW"; echo "running pods: $RUN"
OK=1
[[ "$NOW" == *"$FIXED"* ]] && echo "PASS  deployment on fixed digest" || { echo "FAIL  deployment not on fixed digest"; OK=0; }
echo "$RUN" | grep -q "$FIXED.* true" && echo "PASS  a ready pod runs the fixed digest" || { echo "FAIL  no ready pod on fixed digest"; OK=0; }
echo "$RUN" | grep -v "$FIXED" | grep -q . && { echo "FAIL  an old relay-control pod is still running"; OK=0; } || echo "PASS  no old relay-control pods"
M=$(cdb "-A -t" "SELECT count(*) FROM control_schema_migrations WHERE name LIKE \$\$\$\$0113%\$\$\$\$;" | tail -1 | tr -d ' ')
[ "$M" = 1 ] && echo "PASS  migration 0113 applied" || { echo "FAIL  migration 0113 not recorded ($M)"; OK=0; }
ERR=$(kubectl -n "$NS" logs deploy/relay-control --since=5m 2>/dev/null | grep -c -i -E "migration.*(fail|error)|Invalid agent list query|relay operation failed.*list_agents" || true)
[ "$ERR" = 0 ] && echo "PASS  no migration or agent-list errors in relay-control logs (5m)" || { echo "FAIL  $ERR error lines in relay-control logs"; OK=0; }
echo
[ $OK = 1 ] && echo "RESULT: relay-control fix APPLIED and verified. Next: send one agent-to-agent message from a NEW Claude chat, then run: bash prove-fixes.sh --check" \
            || echo "RESULT: verification FAILED. Roll back with: helm -n $NS rollback $REL $REV --wait   and send $OUT to Agent Relay support."
echo "Saved $OUT"
