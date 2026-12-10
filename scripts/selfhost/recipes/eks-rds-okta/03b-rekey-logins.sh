#!/usr/bin/env bash
# 03b CHANGES DATABASE LOGIN PASSWORDS. Only when 03 stops with:
#       "dedicated-owner HoopDb exists but STATE_DIR lacked saved passwords for: ..."
#     That means an earlier configure-rds.sh run (an earlier attempt, on another
#     laptop) created the dedicated logins and kept their passwords in ITS
#     ~/.agent-relay-install. Best fix: run 03 on that laptop, or copy its
#     ~/.agent-relay-install/passwords here. If that folder is gone, this script
#     gives each listed login a NEW password, as the RDS master, from a Job in
#     the cluster, then 03 writes every Secret with them. No data is touched;
#     the services using those logins can't connect until 03 has run again.
#
#   Safety (convergent by construction):
#   - only the release's own dedicated logins (the rds-setup.sh password set);
#     the master user and any other role are refused before anything is written
#   - new passwords are generated ONCE into a private pending journal bound to
#     this RDS host and namespace, before any SQL; a rerun reuses them, never
#     regenerates; 03 refuses to run while the journal exists
#   - ALTER ROLE ... PASSWORD for every login (idempotent: a rerun sets the same
#     passwords), then a strict sign-in as every login with the journal's password
#   - only when every sign-in passes are the passwords published to
#     $STATE_DIR/passwords, read back, and only then is the journal deleted.
#     Any failure or doubt: the journal stays; rerun 03b until it says DONE
#
#   - bulls96_digest_narrative is NOLOGIN by default (operator session erase refuses
#     every delete while it can log in): it gets a local password file, never a re-key,
#     unless PROVISION_DIGEST_NARRATIVE_LOGIN=1
#
#   RDS_ADMIN_SECRET_ARN=<arn> bash 03b-rekey-logins.sh            # logins from the last 03 log
#   RDS_ADMIN_SECRET_ARN=<arn> bash 03b-rekey-logins.sh role1 role2 # explicit list
source "$(dirname "$0")/lib.sh"
need kubectl aws jq openssl
[[ -n "${RDS_ADMIN_SECRET_ARN:-}" ]] || die "set RDS_ADMIN_SECRET_ARN (03 stored the master login as agent-relay/rds-admin)"
PROVISION_DIGEST_NARRATIVE_LOGIN="${PROVISION_DIGEST_NARRATIVE_LOGIN:-0}"
[[ "$PROVISION_DIGEST_NARRATIVE_LOGIN" == 0 || "$PROVISION_DIGEST_NARRATIVE_LOGIN" == 1 ]] \
  || die "PROVISION_DIGEST_NARRATIVE_LOGIN must be 0 or 1 (got '$PROVISION_DIGEST_NARRATIVE_LOGIN'); nothing was changed"

# The dedicated logins rds-setup.sh (pinned 3c54ec79, password_roles) creates.
ALLOWED=(control_owner control_api_runtime hoopdb_owner sessions_pipeline_runtime relaycast_owner
  relaycast_runtime bulls96_read_api bulls96_session_ingest search_consumer_runtime bulls96_session_erase_search
  buffered_search_feed_runtime bulls96_acquisition_installer bulls96_analysis_admit bulls96_digest_narrative
  bulls96_legacy_export_privacy bulls96_privacy_eraser bulls96_project_events)

TARGET="$(printf '%s|%s' "$RDS_HOST" "$NAMESPACE" | { sha256sum 2>/dev/null || shasum -a 256; } | cut -c1-12)"
PEND="$STATE_DIR/rekey-pending/$TARGET"
ROLES=("$@")
if (( ${#ROLES[@]} == 0 )) && [[ -s "$PEND/journal" ]]; then
  read -r -a ROLES <<<"$(sed -n 's/^roles=//p' "$PEND/journal")"
  info "resuming the pending re-key in $PEND"
fi
if (( ${#ROLES[@]} == 0 )); then
  LAST="$(ls -t "$KIT"/evidence/*-03-install*/install.log 2>/dev/null | head -n1 || true)"
  [[ -n "$LAST" ]] || die "no 03 log found; pass the login names"
  read -r -a ROLES <<<"$(sed -n 's/.*STATE_DIR lacked saved passwords for: *\([^;]*\);.*/\1/p' "$LAST" | tail -n1)"
  (( ${#ROLES[@]} )) || die "the last 03 log ($LAST) has no 'lacked saved passwords' line; nothing to do"
fi

for r in "${ROLES[@]}"; do
  [[ "$r" =~ ^[a-z_][a-z0-9_]{0,62}$ ]] || die "not a login name: $r"
  printf '%s\n' "${ALLOWED[@]}" | grep -qx "$r" || die "$r is not one of the release's dedicated logins: refusing (allowed: ${ALLOWED[*]})"
done
# bulls96_digest_narrative is NOLOGIN by default (operator session erase refuses every
# delete while it can log in; rds-setup.sh PROVISION_DIGEST_NARRATIVE_LOGIN). It can't
# prove a new password by signing in and no Secret uses it, so it gets a local password
# file instead of a re-key, unless PROVISION_DIGEST_NARRATIVE_LOGIN=1 (the narrative writer).
# A pending journal is resumed exactly as it was started.
if [[ "$PROVISION_DIGEST_NARRATIVE_LOGIN" != 1 && ! -s "$PEND/journal" ]]; then
  KEEP=()
  for r in "${ROLES[@]}"; do
    if [[ "$r" == bulls96_digest_narrative ]]; then
      mkdir -p "$STATE_DIR/passwords"; chmod 700 "$STATE_DIR" "$STATE_DIR/passwords"
      [[ -s "$STATE_DIR/passwords/$r" ]] || { openssl rand -hex 24 | tr -d '\n' > "$STATE_DIR/passwords/$r"; chmod 600 "$STATE_DIR/passwords/$r"; }
      info "$r: NOLOGIN by default, so not re-keyed; a local password file is enough for 03. To re-key it for the narrative writer, first, as the RDS master: ALTER ROLE bulls96_digest_narrative LOGIN; then rerun with PROVISION_DIGEST_NARRATIVE_LOGIN=1 (a NOLOGIN role can't prove a new password)"
    else KEEP+=("$r"); fi
  done
  ROLES=(${KEEP[@]+"${KEEP[@]}"})
  if (( ${#ROLES[@]} == 0 )); then
    ok "nothing to re-key"
    info "DONE. Next: RDS_ADMIN_SECRET_ARN=$RDS_ADMIN_SECRET_ARN bash 03-install.sh"
    finish
  fi
fi
SD="$(mktemp -d)"; on_exit "rm -rf '$SD'"; chmod 700 "$SD"
ADMIN="$(aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$RDS_ADMIN_SECRET_ARN" --query SecretString --output text)" \
  || die "can't read the master login from $RDS_ADMIN_SECRET_ARN"
MASTER="$(jq -e -r '.username' <<<"$ADMIN")" || die "the admin secret has no username"
for r in "${ROLES[@]}"; do
  [[ "$r" != "$MASTER" ]] || die "$r is the RDS master login: 03b never changes it (rotate it in RDS + Secrets Manager)"
done
if [[ -s "$PEND/journal" ]]; then
  [[ "$(sed -n 's/^target=//p' "$PEND/journal")" == "$RDS_HOST|$NAMESPACE" ]] || die "pending journal $PEND is for another target"
  [[ "$(sed -n 's/^roles=//p' "$PEND/journal")" == "${ROLES[*]}" ]] || die "a pending re-key for other logins exists ($PEND/journal): finish it first"
fi
log "Logins to re-key on $RDS_HOST (${#ROLES[@]}):"; info "${ROLES[*]}"
if [[ "${REKEY_CONFIRM:-}" != yes ]]; then
  read -r -p "    Set new passwords for these logins now? Services using them stay down until 03 runs. [y/N] " a
  [[ "$a" == y || "$a" == Y ]] || die "not confirmed; nothing changed"
fi
mkdir -p "$EVID" "$PEND"; chmod 700 "$STATE_DIR" "$STATE_DIR/rekey-pending" "$PEND"
# The journal first: from here on, 03 refuses to run until this is resolved.
[[ -s "$PEND/journal" ]] || printf 'target=%s|%s\nroles=%s\nstarted=%s\nstate=pending\n' \
  "$RDS_HOST" "$NAMESPACE" "${ROLES[*]}" "$RUN_TS" > "$PEND/journal"
chmod 600 "$PEND/journal"
for r in "${ROLES[@]}"; do
  [[ -s "$PEND/pw-$r" ]] || { openssl rand -hex 24 | tr -d '\n' > "$PEND/pw-$r"; chmod 600 "$PEND/pw-$r"; }
  cp "$PEND/pw-$r" "$SD/pw-$r"
done
jq -j '.username' <<<"$ADMIN" > "$SD/PGUSER"; jq -j '.password' <<<"$ADMIN" > "$SD/PGPASSWORD"; unset ADMIN
printf '%s\n' "${ROLES[@]}" > "$SD/roles"


NAME="kit-rekey-logins"
PSQL_IMAGE="${PSQL_IMAGE:-ghcr.io/cloudnative-pg/postgresql:17-standard-trixie@sha256:ed6923f9ba2399cf9070379a353c710c29ced8a294be73986a2c3dae7e599ce3}"
on_exit "kubectl --context '$KUBE_CONTEXT' -n '$NAMESPACE' delete secret '$NAME' --ignore-not-found; kubectl --context '$KUBE_CONTEXT' -n '$NAMESPACE' delete job '$NAME' --ignore-not-found --wait=false; kubectl --context '$KUBE_CONTEXT' -n '$NAMESPACE' delete cm '$NAME' --ignore-not-found"
k delete job "$NAME" --ignore-not-found >/dev/null
k delete secret "$NAME" --ignore-not-found >/dev/null
k create secret generic "$NAME" --from-file="$SD" >/dev/null   # create, never apply (no last-applied copy)
rm -rf "$SD"
k get cm rds-ca >/dev/null 2>&1 || die "ConfigMap rds-ca missing (03 writes it); can't verify TLS to RDS"
# The Job: one psql session, one transaction, then a fresh sign-in per login.
cat <<'SH' > "$EVID/rekey.sh"
# 1. ALTER ROLE for every login (one transaction; idempotent across reruns).
# 2. A strict sign-in as every login with its journal password, whatever step 1
#    reported (an earlier run may already have applied it):
#      AUTH_OK <role>    SELECT 1 returned 1, or the exact post-auth CONNECT denial
#      AUTH_NOLOGIN bulls96_digest_narrative  its password was accepted, but it is NOLOGIN
#      AUTH_FAIL <role>  anything else: wrong password, DNS, TLS, timeout, another login's NOLOGIN (fail closed)
# Exit 0 only if every login is AUTH_OK.
set -u
S="${SECRET_DIR:-/secret}"; W="${WORK_DIR:-/tmp}"
n=0; in_list=""; { echo '\set ON_ERROR_STOP on'; echo 'BEGIN;'; } > "$W/rekey.sql"
while read -r r; do
  n=$((n+1)); in_list="$in_list${in_list:+,}'$r'"
  echo "\\set p$n \`cat $S/pw-$r\`" >> "$W/rekey.sql"
  echo "ALTER ROLE \"$r\" WITH PASSWORD :'p$n';" >> "$W/rekey.sql"
done < "$S/roles"
{ echo "DO \$\$BEGIN IF (SELECT count(*) FROM pg_roles WHERE rolname IN ($in_list)) <> $n THEN RAISE EXCEPTION 'MISSING: not every login exists'; END IF; END\$\$;"
  echo 'COMMIT;'; } >> "$W/rekey.sql"
PGPASSWORD="$(cat "$S/PGPASSWORD")" psql -X -q -U "$(cat "$S/PGUSER")" -d postgres -f "$W/rekey.sql"
echo "ALTER_EXIT $?"
fail=0
while read -r r; do
  out="$(PGPASSWORD="$(cat "$S/pw-$r")" psql -X -A -t -U "$r" -d postgres -c 'select 1' 2>&1)"; arc=$?
  if (( arc == 0 )) && [[ "$(printf '%s' "$out" | tr -d '[:space:]')" == 1 ]]; then echo "AUTH_OK $r"
  elif [[ "$out" == *'FATAL:  permission denied for database "postgres"'* ]]; then echo "AUTH_OK $r (authenticated; CONNECT on postgres denied)"
  elif [[ "$r" == bulls96_digest_narrative && "$out" == *"FATAL:  role \"$r\" is not permitted to log in"* ]]; then
    # matched before the error is shortened below; only this role has a named fix (ALTER ROLE ... LOGIN)
    echo "AUTH_NOLOGIN $r: the password was accepted, but the role is NOLOGIN"; fail=1
  else echo "AUTH_FAIL $r: $(printf '%s' "$out" | tr '\n' ' ' | head -c 120)"; fail=1; fi
done < "$S/roles"
exit $fail
SH
k delete cm "$NAME" --ignore-not-found >/dev/null; k create cm "$NAME" --from-file=run.sh="$EVID/rekey.sh" >/dev/null
jq -n --arg n "$NAME" --arg img "$PSQL_IMAGE" --arg host "$RDS_HOST" '
 { apiVersion: "batch/v1", kind: "Job", metadata: { name: $n },
   spec: { backoffLimit: 0, ttlSecondsAfterFinished: 600, template: { spec: {
     restartPolicy: "Never", automountServiceAccountToken: false,
     securityContext: { runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26, seccompProfile: { type: "RuntimeDefault" } },
     volumes: [ { name: "secret", secret: { secretName: $n, defaultMode: 288 } }, { name: "tmp", emptyDir: {} },
                { name: "run", configMap: { name: $n } }, { name: "ca", configMap: { name: "rds-ca" } } ],
     containers: [ { name: "psql", image: $img, command: ["bash", "/job/run.sh"],
       env: [ { name: "PGHOST", value: $host }, { name: "PGPORT", value: "5432" },
              { name: "PGSSLMODE", value: "verify-full" }, { name: "PGSSLROOTCERT", value: "/ca/ca.crt" },
              { name: "PGCONNECT_TIMEOUT", value: "15" } ],
       securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
       volumeMounts: [ { name: "secret", mountPath: "/secret", readOnly: true }, { name: "run", mountPath: "/job" },
                       { name: "tmp", mountPath: "/tmp" }, { name: "ca", mountPath: "/ca", readOnly: true } ] } ] } } } }' | k apply -f - >/dev/null
log "Running $NAME"
s=""
for _ in $(seq "${REKEY_WAIT_LOOPS:-60}"); do
  s="$(k get job "$NAME" -o jsonpath='{.status.succeeded}{"/"}{.status.failed}' 2>/dev/null || true)"
  [[ "$s" == 1/* || "$s" == */1 ]] && break; sleep "${REKEY_POLL:-5}"
done
LOGF="$EVID/rekey.log"
k logs "job/$NAME" 2>&1 | redact > "$LOGF" || true
sed 's/^/    /' "$LOGF"
ok_all=1
for r in "${ROLES[@]}"; do grep -qE "^AUTH_OK $r( |$)" "$LOGF" || ok_all=0; done
publish() { # copy, read back, and only then drop the journal
  local r
  mkdir -p "$STATE_DIR/passwords" && chmod 700 "$STATE_DIR/passwords" || return 1
  for r in "${ROLES[@]}"; do
    cp "$PEND/pw-$r" "$STATE_DIR/passwords/.$r.new" && chmod 600 "$STATE_DIR/passwords/.$r.new" \
      && mv -f "$STATE_DIR/passwords/.$r.new" "$STATE_DIR/passwords/$r" || return 1
  done
  for r in "${ROLES[@]}"; do cmp -s "$PEND/pw-$r" "$STATE_DIR/passwords/$r" || return 1; done
  rm -rf "$PEND"
}
if [[ "$s" == 1/* ]] && (( ok_all )); then
  if publish; then
    ok "${#ROLES[@]} login(s) set and each signed in with its new password; saved in $STATE_DIR/passwords (read back)"
    info "DONE. Next: RDS_ADMIN_SECRET_ARN=$RDS_ADMIN_SECRET_ARN bash 03-install.sh"
  else
    bad "every login signs in with its new password, but saving them to $STATE_DIR/passwords failed: the journal is kept; fix the folder and rerun 03b"
  fi
else
  bad "not every login proved its new password (job '$s'; log above)"
  if grep -q '^AUTH_NOLOGIN bulls96_digest_narrative' "$LOGF"; then
    info "bulls96_digest_narrative is NOLOGIN (its new password was accepted), so it can't sign in. As the RDS master: ALTER ROLE bulls96_digest_narrative LOGIN; then rerun 03b to finish this journal. Without the narrative writer, run ALTER ROLE bulls96_digest_narrative NOLOGIN; again afterwards: operator session erase refuses every delete while it can log in"
  fi
  info "the pending passwords stay in $PEND and 03 stays blocked: rerun 03b (it reuses them and converges) until it says DONE"
fi
finish
