# Sourced by the configure-rds.sh onsite-gap scenarios (20-23), after env.sh
# and repair-lib.sh's check helpers.
fail=0
check() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
CFG_VALUES="$W/customer/values-poc.yaml"
# cfg <state-dir> <log> [configure-rds.sh args...]: configure-rds.sh as the
# customer runs it (this checkout, the chart directory, the customer's values).
cfg() {
  local state="$1" logf="$2"; shift 2
  ( cd "$W/customer" && RDS_HOST="$RDS_HOST" RDS_ADMIN_PASSWORD="$MASTER_PW" VALUES="$CFG_VALUES" \
      HELM_CHART="$INFRA/charts/agent-relay" \
      HELM_EXTRA_VALUES="$INFRA/charts/agent-relay/values-eks.yaml $INFRA/charts/agent-relay/values-eks-native.yaml $W/customer/values-ca.yaml" \
      KUBE_CONTEXT="${CFG_CONTEXT:-$KCTX}" ADMIN_EMAIL=owner@cfgrds.test STATE_DIR="$state" RELEASE_VERSION=checkout \
      bash "$INFRA/scripts/selfhost/configure-rds.sh" "$@" ) >"$logf" 2>&1
}
# rdsq <db> <sql>: one value, as the fake RDS's superuser (test-only inspection).
rdsq() { docker exec -i "$PG_CONTAINER" psql -X -A -t -q -U rdsadmin -d "$1" -c "$2"; }
# master_owned_tables <db>: tables, views and sequences the master owns there.
master_owned_rel() { rdsq "$1" "select count(*) from pg_class c join pg_namespace n on n.oid = c.relnamespace where pg_get_userbyid(c.relowner) = 'postgres' and n.nspname not in ('pg_catalog','information_schema') and n.nspname not like 'pg_toast%' and c.relkind in ('r','p','v','m','S','f')"; }
# auth_hashes: every login's stored password verifier, hashed again (detects any password change).
auth_hashes() { rdsq postgres "select rolname || ' ' || md5(coalesce(rolpassword, '')) from pg_authid where rolcanlogin or rolname like 'bulls96%' order by 1"; }
# release_ok <out-dir>: what kind can make healthy is healthy (repair-lib.sh's status checks).
release_ok() {
  local out="$1" d n unexpected
  status "$out" >/dev/null
  check "helm test: every database login ok" 'db_rows_ok "$out/status.txt"'
  check "every migration Job completed but the search bootstrap (no OpenSearch on kind)" 'jobs_ok'
  for d in relaycast relay-control relay-webapp; do
    n="$(k get deploy "agent-relay-$d" -o json 2>/dev/null | jq -r '"\(.status.readyReplicas//0)/\(.spec.replicas)"' || k get deploy "$d" -o json | jq -r '"\(.status.readyReplicas//0)/\(.spec.replicas)"')"
    check "deployment $d ready ($n)" '[[ "${n%/*}" -ge 1 && "${n%/*}" == "${n#*/}" ]]'
  done
  unexpected="$(grep -E "  FAIL  " "$out/status.txt" | grep -vE "$KIND_EXPECTED_RED" || true)"
  check "helm test: no FAIL row beyond what kind cannot provide" '[[ -z "$unexpected" ]]'
  [[ -z "$unexpected" ]] || echo "$unexpected"
}
# file_mode <path>: its permission bits in octal (600), on GNU and BSD alike.
file_mode() { python3 -c 'import os, stat, sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode))[2:])' "$1"; }
no_secret_output() { # files...: no URL, generated password or the master password
  ! grep -Eq 'postgres(ql)?://[^ ]*:[^ @]+@|(^|[^0-9a-f])[0-9a-f]{48}([^0-9a-f]|$)' "$@" && ! grep -qF "$MASTER_PW" "$@"
}
