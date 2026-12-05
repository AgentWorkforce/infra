#!/usr/bin/env bash
# Scenario (a): the customer's state (02-customer-state.sh: every Secret URL
# logs in as the master "postgres", the install was refused) healed by one
#   helm upgrade --install ... --set databaseGuard.repair.enabled=true
# Then: no Secret key lost, no master URL left, the migrations done, the
# activation done, and helm test's database and migration rows ok.
set -uo pipefail
D="$(cd "$(dirname "$0")" && pwd)"
source "$D/env.sh"; source "$D/repair-lib.sh"
OUT="${OUT:-$W/repair-a}"; rm -rf "$OUT"; mkdir -p "$OUT"
snapshot "$OUT/before"
check "precondition: the Secrets log in as the master" 'grep -q "login=postgres" "$OUT/before/agent-relay-secrets.txt"'

follow_job agent-relay-db-repair "$OUT/repair.log"
follow_job agent-relay-db-guard "$OUT/db-guard.log"
start=$SECONDS
helm_ar upgrade --install --set databaseGuard.repair.enabled=true --timeout 20m ${HELM_EXTRA:-} >"$OUT/helm.txt" 2>&1; rc=$?
echo "helm upgrade took $((SECONDS - start))s (exit $rc)"; join_follows
check "helm upgrade --install --set databaseGuard.repair.enabled=true succeeds" '[[ $rc == 0 ]]'
[[ $rc == 0 ]] || { cat "$OUT/helm.txt"; k logs job/agent-relay-db-repair 2>&1 | tail -20; k logs job/agent-relay-db-guard 2>&1 | tail -20; exit 1; }
sed 's/^/    repair| /' "$OUT/repair.log"
check "the repair hook created the dedicated layout and rewrote the URL keys" 'grep -q "dedicated hoopdb_owner layout created" "$OUT/repair.log" && grep -q "^ok: .* Secret(s) now hold dedicated logins" "$OUT/repair.log"'
check "the db-guard check then passed every login" 'grep -q "^ok: .* database login(s) verified" "$OUT/db-guard.log"'
check "the hook RBAC and ConfigMap are gone after success" '[[ -z "$(k get role,rolebinding,serviceaccount,configmap -o name | grep db-repair)" ]]'

snapshot "$OUT/after"
python3 "$D/compare.py" "$OUT/before" "$OUT/after" repaired; check "Secrets: URL keys rewritten, every other key kept" '[[ $? == 0 ]]'
# The customer's search-indexer-runtime held a bare URL (the indexer's
# "pipeline consumer secret is not JSON" crash loop): now the JSON it reads.
check "search-indexer-runtime: bare master URL before, JSON {hoopdb_url} with its own login after" \
  'grep -q "^RELAYHISTORY_PIPELINE_CONSUMER_SECRET db-url login=postgres shape=url" "$OUT/before/search-indexer-runtime.txt" && grep -q "^RELAYHISTORY_PIPELINE_CONSUMER_SECRET db-url login=search_consumer_runtime shape=json" "$OUT/after/search-indexer-runtime.txt" && [[ "$(k get secret search-indexer-runtime -o jsonpath="{.data.RELAYHISTORY_PIPELINE_CONSUMER_SECRET}" | base64 -d | jq -r "keys | join(\",\")")" == hoopdb_url ]]'
check "no saved plan left behind" '! grep -q "^db-repair-plan " "$OUT/after/agent-relay-secrets.txt"'
check "the HoopDb layout values were set by the chart (rdsLayout separate-database)" \
  '[[ "$(k get job -l app.kubernetes.io/component=hoopdb-migrate -o json | jq -r ".items[0].spec.template.spec.containers[0].env[] | select(.name==\"HOOPDB_RDS_LAYOUT\") | .value")" == separate-database ]]'

check "the activation Job completed (rds-setup.sh post in-cluster)" 'wait_activation "$OUT"'
sed 's/^/    activate| /' "$OUT/activate.log"
status "$OUT"
check "helm test: every database login ok (the search login's sessions USAGE comes from the search bootstrap: no OpenSearch on kind)" 'db_rows_ok "$OUT/status.txt"'
check "every migration Job completed but the search bootstrap (no OpenSearch on kind)" 'jobs_ok'
for d in relaycast relay-control relay-webapp; do
  n="$(k get deploy "$d" -o json | jq -r '"\(.status.readyReplicas//0)/\(.spec.replicas)"')"
  check "deployment $d ready ($n)" '[[ "${n%/*}" -ge 1 && "${n%/*}" == "${n#*/}" ]]'
done
logs="$(for p in $(k get pods -o name); do k logs "$p" --all-containers --tail=300 2>/dev/null; done)"
check "no relaycast identity refusal (exit 65)" '! grep -qE "not a correctly scoped|refusing: the session" <<<"$logs"'
check "no permission denied for schema sessions (read API, ingest)" '! k logs deploy/agent-relay-read-api --tail=100 2>/dev/null | grep -q "permission denied for schema sessions"'
check "no URL or password in the repair, guard, activation or helm output" 'no_secret_logs "$OUT/repair.log" "$OUT/db-guard.log" "$OUT/activate.log" "$OUT/helm.txt"'
echo "== expected reds on kind (no S3 bucket, no OpenSearch domain):"
grep -E "  FAIL  " "$OUT/status.txt" | grep -E "$KIND_EXPECTED_RED" | sed 's/^/    /' || true
unexpected="$(grep -E "  FAIL  " "$OUT/status.txt" | grep -vE "$KIND_EXPECTED_RED" || true)"
check "helm test: no FAIL row beyond what kind cannot provide" '[[ -z "$unexpected" ]]'
[[ -z "$unexpected" ]] || echo "$unexpected"
exit $fail
