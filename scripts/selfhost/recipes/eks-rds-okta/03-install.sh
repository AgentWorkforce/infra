#!/usr/bin/env bash
# 03  CHANGES THE INSTALL. Runs the 2026.11.24 installer (vendored, checksum
#     verified) with the settings from env.sh. It:
#       - first saves a private backup of every install Secret (encryption keys
#         included) to $STATE_DIR/backups/ (never to evidence/)
#       0 checks Pod Identity before anything changes (creates missing ones only
#         if POD_IDENTITY_ROLES is set)
#       1 asks for the RDS master password (stored in Secrets Manager agent-relay/rds-admin)
#       2 (--reset-databases only) drops + recreates relaycontrol, relaycast, hoopdb
#       3 dedicated owner/runtime logins per service, rds-ca
#       4 writes the install Secrets (existing app keys are kept)
#       5 helm upgrade from the published chart (databaseGuard checks every login first)
#       6-8 HoopDb migration, activation, search bootstrap rerun, helm test + table
#       - then a second backup, of the repaired Secrets
#
#   bash 03-install.sh                    # repair/upgrade in place (default)
#   bash 03-install.sh --reset-databases  # only if nobody has signed in or stored anything
#   RDS_ADMIN_SECRET_ARN=arn:... bash 03-install.sh   # rerun without the password prompt
#
# Safe to rerun. Run in a real terminal (it prompts). The setup key it prints
# appears on the terminal only; the evidence log has it redacted.
source "$(dirname "$0")/lib.sh"
verify_vendor
need kubectl helm jq python3 aws
for v in RDS_HOST KUBE_CONTEXT VALUES ADMIN_EMAIL; do placeholder "${!v:-}" && die "set $v in env.sh"; done
[[ -f "$VALUES" ]] || die "VALUES $VALUES not found"
ARGS=()
if [[ "${1:-}" == --reset-databases ]]; then
  ARGS=(--reset-databases)
  log "RESET requested"
  info "Confirm with them, out loud: nobody has signed in, created a workspace, connected an agent,"
  info "or stored anything they need in relaycontrol / relaycast / hoopdb on $RDS_HOST."
  read -r -p "    Confirmed with the customer? [y/N] " a; [[ "$a" == y || "$a" == Y ]] || die "not confirmed"
fi
mkdir -p "$EVID"
# An unfinished 03b re-key means the saved passwords may not be the ones the
# database has: never install from them.
if compgen -G "$STATE_DIR/rekey-pending/*/journal" >/dev/null; then
  die "an unfinished 03b-rekey-logins.sh run is pending ($(ls "$STATE_DIR"/rekey-pending/*/journal | head -n1)): rerun 03b until it says DONE"
fi
# configure-rds.sh (vendored, release-pinned) port-forwards relay-control to
# 127.0.0.1:18787 and sends the bootstrap token there: refuse if anything else
# already listens on that port.
if (exec 3<>/dev/tcp/127.0.0.1/18787) 2>/dev/null; then
  die "something on this laptop already listens on 127.0.0.1:18787; the installer would send the bootstrap token to it. Stop it (lsof -i :18787) and rerun"
fi
log "Backup of the Secrets as they are now (private)"
set +e; backup_secrets before-03; brc=$?; set -e
case $brc in
  0) ;;
  1) # nothing to back up: only acceptable when there is no release yet
     if hs="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" status "$RELEASE" 2>&1)"; then
       die "release $RELEASE exists but none of its Secrets were found: refusing to change anything without a backup"
     elif grep -qE '(^|: )release: not found' <<<"$hs" && ! grep -qiE 'unreachable|context .* not found|forbidden|unauthorized' <<<"$hs"; then
       info "fresh install: helm says the release doesn't exist and no install Secret exists (nothing to back up)"
     else die "can't tell whether $RELEASE exists ($(head -c 160 <<<"$hs")): not changing anything"; fi ;;
  *) die "no verified backup of the install Secrets (above): not changing anything. Fix access (get on the 5 Secrets) and rerun" ;;
esac
redact < "$VALUES" > "$EVID/values-before.yaml"

# Environment for the installer. Optional settings are passed only when set
# (an "X=" assignment built from an expansion is not an assignment: H2).
ENVV=(RDS_HOST="$RDS_HOST" RDS_ADMIN_USER="${RDS_ADMIN_USER:-postgres}" RELEASE_VERSION="$RELEASE_VERSION"
  KUBE_CONTEXT="$KUBE_CONTEXT" NAMESPACE="$NAMESPACE" RELEASE="$RELEASE" AWS_REGION="$AWS_REGION"
  HELM_CHART="$HELM_CHART" HELM_EXTRA_VALUES="$HELM_EXTRA_VALUES" VALUES="$VALUES" ADMIN_EMAIL="$ADMIN_EMAIL"
  POD_IDENTITY_ROLES="${POD_IDENTITY_ROLES:-}" STATUS_RBAC="${STATUS_RBAC:-1}" STATE_DIR="$STATE_DIR")
[[ -n "${RDS_ADMIN_SECRET_ARN:-}" ]] && ENVV+=(RDS_ADMIN_SECRET_ARN="$RDS_ADMIN_SECRET_ARN")
[[ -n "${HELM_CHART_VERSION:-${CHART_VERSION:-}}" ]] && ENVV+=(HELM_CHART_VERSION="${HELM_CHART_VERSION:-$CHART_VERSION}")

log "Running configure-rds.sh $RELEASE_VERSION (log: $EVID/install.log, redacted)"
START=$(date +%s)
set +e
env "${ENVV[@]}" bash "$KIT/vendor/scripts/selfhost/configure-rds.sh" ${ARGS[@]+"${ARGS[@]}"} 2>&1 \
  | tee >({ redact --drain-on-write-error > "$EVID/install.log" || cat > /dev/null; })
rc=${PIPESTATUS[0]}
set -e
sleep 1   # let the redacting tee finish writing
redact < "$VALUES" | diff -u "$EVID/values-before.yaml" - > "$EVID/values.diff" || true
log "configure-rds.sh exited $rc after $(( $(date +%s) - START ))s"
log "Backup of the Secrets after the run (private)"
set +e; backup_secrets after-03; arc=$?; set -e
if (( arc != 0 )); then
  info "NO verified backup of the repaired Secrets: take one before anything else (rerun 03, or kubectl get secret -o yaml to a private file)"
  (( rc == 0 )) && rc=4
fi
if (( rc == 0 )); then
  info "Next: bash 05-ingress.sh (if the edge isn't up), then 07-verify.sh, then 06-okta.sh"
else
  info "Next: bash 04-indexer-triage.sh (if search is red) and bash 00-collect.sh; README 'Known failures' maps the message to the fix."
  info "Rerun this script after a fix; to skip the password prompt next time:"
  info "  export RDS_ADMIN_SECRET_ARN=\$(aws secretsmanager describe-secret --region $AWS_REGION --secret-id agent-relay/rds-admin --query ARN --output text)"
fi
exit "$rc"
