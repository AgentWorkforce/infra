#!/usr/bin/env bash
# Puts the fake RDS and the namespace back into the customer's state for the
# next scenario: no release, the three databases empty and owned by the
# master, no service login, and the five Secrets (made by 02-customer-state.sh)
# logging in as the master again. Test-only: drops everything on the fake RDS.
set -euo pipefail
source "$(dirname "$0")/env.sh"
helm --kube-context "$KCTX" uninstall agent-relay -n agent-relay --wait --timeout 5m >/dev/null 2>&1 || true
k delete job --all --ignore-not-found >/dev/null 2>&1 || true
k delete validatingadmissionpolicybinding,validatingadmissionpolicy -l e2e=db-repair --ignore-not-found >/dev/null 2>&1 || true
kubectl --context "$KCTX" delete validatingadmissionpolicybinding,validatingadmissionpolicy -l e2e=db-repair --ignore-not-found >/dev/null 2>&1 || true
k delete pvc --all --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1 || true
docker exec -i "$PG_CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -U rdsadmin -d postgres >/dev/null <<'SQL'
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('relaycontrol','relaycast','hoopdb') AND pid <> pg_backend_pid();
DROP DATABASE IF EXISTS relaycontrol WITH (FORCE);
DROP DATABASE IF EXISTS relaycast WITH (FORCE);
DROP DATABASE IF EXISTS hoopdb WITH (FORCE);
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT rolname FROM pg_roles WHERE rolname NOT IN ('rdsadmin','postgres','rds_superuser') AND rolname NOT LIKE 'pg\_%' LOOP
    EXECUTE format('DROP OWNED BY %I CASCADE', r.rolname);
    EXECUTE format('DROP ROLE %I', r.rolname);
  END LOOP;
END $$;
SQL
for db in relaycontrol relaycast hoopdb; do
  docker exec "$PG_CONTAINER" psql -X -q -U postgres -d postgres -c "CREATE DATABASE $db" >/dev/null
done
for s in $SECRETS; do k delete secret "$s" --ignore-not-found >/dev/null; done
for f in "$W"/customer/secrets/0[1-5]-*.yaml; do k apply -f "$f" >/dev/null; done
echo "customer state restored: databases empty and owned by the master; Secrets log in as the master"
