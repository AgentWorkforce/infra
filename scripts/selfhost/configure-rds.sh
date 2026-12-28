#!/usr/bin/env bash
# The Agent Relay installer for EKS + RDS: the primary install path. One command
# creates the database logins, writes every install Secret with the right
# shapes, pins the CA and image digests in values, runs helm and checks the
# result, on a new or existing (shared) RDS PostgreSQL 16+ instance (17 or 18
# recommended), using the RDS master login.
#
# The master login (e.g. postgres) is the only credential you provide. It is
# used only for setup: it creates a dedicated owner and runtime login per
# service, with generated passwords. The services refuse to run as the master
# user. PostgreSQL 15 is refused (the HoopDb RDS security model needs 16+).
#
# Steps (each prints what it does; nothing prints passwords or URLs):
#   -  before anything changes: a private, verified backup of the five install
#      Secrets ($STATE_DIR/backups/<time>-before-<pid>/secrets.json, 0600; every
#      value, the encryption keys included, compared byte for byte with the
#      cluster). No backup, no change: only helm's own "release: not found"
#      (and no install Secret) counts as a fresh install
#   1. store the master login in AWS Secrets Manager (for rds-setup.sh)
#   -  database check (read-only, as the master): per database, the objects the
#      master owns and the rows in its key tables, and one decision line:
#      in place OK / reset needed / data present: STOP. Master-owned tables in
#      relaycontrol or relaycast (an earlier install that ran its migrations as
#      the master) stop the run here unless --reset-databases or
#      --reown-master-objects says what to do
#   2. optional: drop and recreate relaycontrol, relaycast and hoopdb
#      (--reset-databases; only for a failed install with no data)
#   3. rds-setup.sh pre: databases, one owner and runtime login per service,
#      the rds-ca ConfigMap, every database URL in its Secret's shape.
#      --rekey-missing-logins: the dedicated logins exist but this machine has
#      no saved passwords for them (the install ran from another machine): new
#      passwords for exactly those logins (see below), then pre again.
#      --reown-master-objects: then the master-owned objects in relaycontrol
#      and relaycast are handed to control_owner / relaycast_owner (below)
#   4. generate the application keys (only those missing), then write the five
#      install Secrets (examples/aws/secrets/01-05): database URLs replace
#      what is there, existing keys are never overwritten; pin the CA sha256
#   5. helm upgrade with your values file (the chart's databaseGuard checks
#      every login before anything is applied)
#   6. wait for the HoopDb migration Job
#   7. rds-setup.sh post, restart read API, ingest edge, search indexer, and
#      rerun the search bootstrap Job
#   8. helm test: one healthy/unhealthy table (and the support diagnostic)
#
# Run it on the network that reaches the EKS cluster; RDS is reached from
# Jobs inside the cluster, so no database VPN is needed.
#
# Usage (the published chart; no infra checkout or dependency build):
#   RDS_HOST=<endpoint> HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay \
#   HELM_EXTRA_VALUES="values-eks.yaml values-eks-native.yaml" \
#     bash configure-rds.sh [--reset-databases]
#
# Environment:
#   RDS_HOST           required. RDS endpoint hostname (*.rds.amazonaws.com)
#   HELM_CHART         chart used for the install. Either the published chart,
#                      oci://ghcr.io/agentworkforce/charts/agent-relay, which is pulled at
#                      RELEASE_VERSION's chart version (from the release's release-manifest.json)
#                      and needs no checkout, or a chart directory in an infra checkout of tag
#                      agent-relay-<RELEASE_VERSION> (e.g. ./charts/agent-relay).
#                      Unset: the script pauses and asks you to run your own helm upgrade.
#   HELM_CHART_VERSION optional, OCI chart only: must equal RELEASE_VERSION's chart version
#   HELM_EXTRA_VALUES  space-separated values files passed before VALUES. A path that doesn't
#                      exist is looked up in the chart, so with the OCI chart name the bundled
#                      files: "values-eks.yaml values-eks-native.yaml" (or values-eks-rds-native.yaml).
#                      charts/agent-relay/values-eks.yaml means the same file.
#   VALUES             your filled-in values file (default: values.yaml in the current folder);
#                      its image digests are updated to RELEASE_VERSION's pins (a .bak copy is kept)
#   RELEASE_VERSION    default 2026.11.18 (agent-relay-2026.11.18). With a chart directory, check
#                      out the matching tag: git checkout agent-relay-2026.11.18
#                      "checkout": use this infra checkout as it is (its chart, its
#                      rds-setup.sh and diagnose-install.py, the digests in VALUES)
#   POD_IDENTITY_ROLES opt-in "sa=roleArn,..." : create the EKS Pod Identity associations
#                      that are missing (e.g. agent-relay-worker=arn:aws:iam::123:role/x), then
#                      restart their pods. Unset: a missing association stops the run before
#                      anything changes, with the exact aws eks create-pod-identity-association line.
#   POD_IDENTITY_STRICT 1: also stop when the associations can't be checked (no AWS
#                      credentials, not EKS). Default 0: report and continue.
#   STATUS_RBAC        1 (default) lets helm test read Jobs/Deployments/Pods through a
#                      read-only Role; 0 if you may not create Roles in the namespace
#   AWS_REGION         default: taken from RDS_HOST
#   RDS_ADMIN_USER     default: postgres
#   RDS_ADMIN_PASSWORD read silently from the terminal when unset
#   RDS_ADMIN_SECRET_ARN  use this existing Secrets Manager secret ({"username","password"})
#                      instead of creating agent-relay/rds-admin
#   NAMESPACE / RELEASE   default agent-relay / agent-relay
#   KUBE_CONTEXT       default: the current kubectl context
#   STATE_DIR          default $HOME/.agent-relay-install (private credential files)
#   ADMIN_EMAIL        first admin's real address (default: bootstrap.adminEmail in VALUES)
#   PROVISION_DIGEST_NARRATIVE_LOGIN  default 0, passed to rds-setup.sh pre: a fresh
#                      install creates bulls96_digest_narrative NOLOGIN (operator session
#                      erase refuses every delete while it can log in). 1 only for the
#                      optional digest narrative writer (session-read-api
#                      digest.narrative.model), which cannot run with operator erase.
#                      With 0 its saved password is never signed in with or re-keyed.
#
# Options:
#   --reset-databases  drop and recreate the three databases (no data only)
#   --check-databases  only the read-only database check above, then exit:
#                      0 in place OK, 2 another decision (printed), 1 could not check
#   --reown-master-objects
#                      relaycontrol and relaycast objects the master owns (tables,
#                      views, sequences, types, routines, schemas; not extension
#                      members) become control_owner's / relaycast_owner's, one
#                      transaction per database, after rds-setup.sh pre. Nothing is
#                      dropped and every row is kept. Anything else the master owns
#                      there makes the transaction roll back and the run stop.
#                      PostgreSQL 16+. A HoopDb with master-owned objects is refused.
#   --rekey-missing-logins
#                      only the release's dedicated logins (never the master or any
#                      other role): new passwords are generated once into a private
#                      journal bound to this cluster, namespace and RDS host
#                      ($STATE_DIR/rekey-pending/), before any SQL; ALTER ROLE ...
#                      PASSWORD for each, then each must sign in with its new
#                      password (SELECT 1, or the exact post-authentication CONNECT
#                      or NOLOGIN refusal; DNS, TLS or a timeout fail). Only then are
#                      the passwords saved to $STATE_DIR/passwords and read back, and
#                      only then is the journal removed. A failed or interrupted run
#                      keeps the journal: rerun with the flag, it reuses the same
#                      passwords. The services using those logins reconnect once this
#                      run writes their Secrets.
set -euo pipefail
umask 077

RESET=0 REOWN=0 REKEY=0 CHECK_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --reset-databases) RESET=1 ;;
    --reown-master-objects) REOWN=1 ;;
    --rekey-missing-logins) REKEY=1 ;;
    --check-databases) CHECK_ONLY=1 ;;
    -h|--help) awk 'NR > 1 && /^set -euo/ { exit } NR > 1' "$0"; exit 0 ;;
    *) echo "unknown argument: $arg (try --help)" >&2; exit 2 ;;
  esac
done
if [[ "$RESET" == 1 && "$REOWN" == 1 ]]; then
  echo "--reset-databases and --reown-master-objects exclude each other: a reset drops the tables a re-own would keep" >&2; exit 2
fi
if [[ "$CHECK_ONLY" == 1 && "$RESET$REOWN$REKEY" != 000 ]]; then
  echo "--check-databases only reads: run it alone" >&2; exit 2
fi

# rds-setup.sh with the dedicated hoopdb_owner layout (infra #485). The older
# master-owner layout cannot activate the read API and ingest logins on RDS
# (their roles end up alterable only by rdsadmin), so it is not used.
RDS_SETUP_COMMIT=3c54ec7939c905f5eb427bc96e71b1edcff5165a   # tag agent-relay-2026.11.18
RDS_SETUP_SHA256=a1d1d8efaa67656081fc090b7f9dcbb82b07310d67f36f97293c81367bb22d44
ERASE_SQL_PATH=scripts/selfhost/rds-session-erase-search.sql
RAW=https://raw.githubusercontent.com/AgentWorkforce/infra
DIAG_URL="$RAW/aea8a0edc904b6344e8ee90091f77217a2d1f352/scripts/support/diagnose-install.py"
DIAG_SHA256=11b8a5eb2f9e52bb3a7449fb8313238cecced9c15a032d2d51d522bc328c86be

log() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

RELEASE_VERSION="${RELEASE_VERSION:-2026.11.18}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CHECKOUT=0; [[ "$RELEASE_VERSION" == checkout ]] && CHECKOUT=1
STATUS_RBAC="${STATUS_RBAC:-1}"
PROVISION_DIGEST_NARRATIVE_LOGIN="${PROVISION_DIGEST_NARRATIVE_LOGIN:-0}"
[[ "$PROVISION_DIGEST_NARRATIVE_LOGIN" == 0 || "$PROVISION_DIGEST_NARRATIVE_LOGIN" == 1 ]] || die "PROVISION_DIGEST_NARRATIVE_LOGIN must be 0 or 1"
export PROVISION_DIGEST_NARRATIVE_LOGIN
for tool in aws kubectl jq openssl curl python3; do
  command -v "$tool" >/dev/null || die "$tool is not installed"
done
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
sha256_stdin() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }

# ---------------------------------------------------------------------------
# Helpers for the guarded steps: the Secret backup, the database check, the
# re-own, the login re-key and the setup-key port-forward. They live in this
# file so it still runs on its own; scripts/selfhost/tests source it with
# CONFIGURE_RDS_LIB_ONLY=1 and call them with mocked tools.

# The five install Secrets (examples/aws/secrets 01-05).
INSTALL_SECRETS=(agent-relay-secrets agent-relay-read-api agent-relay-ingest-edge-runtime search-indexer-runtime search-indexer-owner)
# Application keys (the install guide's step 10). Data encrypted under
# selfhost-encryption-key and SUMMARY_MASTER_KEYS is unreadable without them.
APP_KEYS=(selfhost-bootstrap-token selfhost-setup-key selfhost-encryption-key relaycast-internal-secret
  relaycast-workspace-bootstrap-secret relaycontrol-introspect-secret session-read-api-secret SUMMARY_MASTER_KEYS)
ENCRYPTION_KEYS=(selfhost-encryption-key SUMMARY_MASTER_KEYS)
# The dedicated logins rds-setup.sh pre creates with a password (its
# password_roles): the only roles --rekey-missing-logins may change.
DEDICATED_LOGINS=(control_owner control_api_runtime hoopdb_owner sessions_pipeline_runtime relaycast_owner
  relaycast_runtime bulls96_read_api bulls96_session_ingest search_consumer_runtime
  buffered_search_feed_runtime bulls96_acquisition_installer bulls96_analysis_admit
  bulls96_digest_narrative bulls96_legacy_export_privacy bulls96_privacy_eraser bulls96_project_events)
# The digest narrative writer's login is NOLOGIN unless the operator opts in
# (PROVISION_DIGEST_NARRATIVE_LOGIN=1): a NOLOGIN role can't prove a password by
# signing in, and no Secret this script writes uses it, so it is left out of the
# sign-in check and its missing password file is replaced locally, never re-keyed.
DIGEST_NARRATIVE_ROLE=bulls96_digest_narrative
digest_narrative_login_optional() { [[ "$PROVISION_DIGEST_NARRATIVE_LOGIN" != 1 ]]; }
# digest_nologin_remedy <job log>: when PROVISION_DIGEST_NARRATIVE_LOGIN=1 met a NOLOGIN
# role, the one thing to do (no new password fixes it).
digest_nologin_remedy() {
  grep -qE "^AUTH_NOLOGIN $DIGEST_NARRATIVE_ROLE( |:|$)" "$1" 2>/dev/null || return 0
  printf '%s' " $DIGEST_NARRATIVE_ROLE is NOLOGIN in the database (its saved password is accepted), but PROVISION_DIGEST_NARRATIVE_LOGIN=1 asks for the narrative writer: as the RDS master, ALTER ROLE $DIGEST_NARRATIVE_ROLE LOGIN; (operator session erase then refuses every delete), or unset PROVISION_DIGEST_NARRATIVE_LOGIN."
}
# Database -> its dedicated owner (--reown-master-objects; HoopDb is never re-owned).
REOWN_TARGETS="relaycontrol:control_owner relaycast:relaycast_owner"
JOB_POLL_SECONDS="${JOB_POLL_SECONDS:-5}"

# wait_job <job> <seconds>: 0 once the Job completes; 1 as soon as it fails or
# the time is up. (kubectl wait --for=condition=complete keeps waiting on a
# failed Job until its timeout, then says only "timed out waiting for the condition".)
wait_job() {
  local job="${1#job/}" deadline=$((SECONDS + $2)) state left
  while (( SECONDS < deadline )); do
    # Each status request is bounded by the time left (at most 30s, at least 1s).
    left=$((deadline - SECONDS)); (( left > 30 )) && left=30; (( left < 1 )) && left=1
    state="$(k get job "$job" -o json --request-timeout="${left}s" 2>/dev/null | jq -r '[.status.conditions[]? | select(.status == "True") | .type] | map(select(. == "Complete" or . == "Failed")) | first // empty')"
    [[ "$state" == Complete ]] && return 0
    [[ "$state" == Failed ]] && return 1
    sleep "$JOB_POLL_SECONDS"
  done
  return 1
}
in_list() { # word list...: 0 when word is one of the list
  local w="$1" x; shift
  for x in "$@"; do [[ "$x" == "$w" ]] && return 0; done
  return 1
}

# --- Secret backup -----------------------------------------------------------
# backup_install_secrets <label>: exports the install Secrets, read by name, to
# $STATE_DIR/backups/<UTC time>-<label>-<pid>/secrets.json (0600 in a 0700
# folder; a v1 List kubectl can restore) and proves it: kubectl parses it as
# Secrets, and every Secret's data in it equals what the cluster holds when
# read again, byte for byte (the encryption keys included). Secret values move
# only through private files and pipes, never through argv. Sets BACKUP_FILE.
# Returns 0 backed up and verified; 1 none of the Secrets exists (nothing was
# written); 2 anything else (the reason is printed).
backup_install_secrets() {
  local label="$1" dir out acc obj err live saved name found=0 key names
  BACKUP_FILE=""
  dir="$STATE_DIR/backups/$(date -u +%Y%m%dT%H%M%SZ)-$label-$$"
  if ! { mkdir -p "$dir" && chmod 700 "$STATE_DIR/backups" "$dir"; }; then info "could not create the backup folder $dir"; return 2; fi
  out="$dir/secrets.json"; acc="$dir/.items"; obj="$dir/.obj"; err="$dir/.err"; live="$dir/.live"; saved="$dir/.saved"
  # A failed backup leaves nothing that could pass for one.
  backup_failed() { info "$1"; rm -rf "$dir"; return 2; }
  : >"$acc"
  for name in "${INSTALL_SECRETS[@]}"; do
    if k get secret "$name" -o json >"$obj" 2>"$err"; then
      jq -ce '{apiVersion: "v1", kind: "Secret", type: (.type // "Opaque"),
            metadata: {name: .metadata.name, namespace: .metadata.namespace}, data: (.data // {})}' <"$obj" >>"$acc" \
        || { backup_failed "Secret $name: kubectl returned JSON that is not a Secret"; return 2; }
      found=$((found + 1))
    elif grep -qF "secrets \"$name\" not found" "$err"; then
      :   # NotFound, and only NotFound, means absent
    else
      backup_failed "could not read Secret $name for the backup: $(head -c 300 "$err" | tr '\n' ' ')"; return 2
    fi
  done
  if (( found == 0 )); then rm -rf "$dir"; return 1; fi
  { jq -s '{apiVersion: "v1", kind: "List", items: .}' <"$acc" >"$out" && chmod 600 "$out"; } \
    || { backup_failed "could not write $out"; return 2; }
  # Restorable: kubectl reads it as exactly these Secrets.
  if ! k create --dry-run=client --validate=false -f "$out" -o name >"$live" 2>"$err" \
     || [[ "$(sort "$live")" != "$(jq -r '.items[].metadata.name | "secret/" + .' "$out" | sort)" ]]; then
    backup_failed "the backup does not parse as the Secrets it should hold: $(head -c 300 "$err" | tr '\n' ' ')"; return 2
  fi
  # Every value, read again, is the one in the file (a failed read is a stop, not a skip).
  names="$(jq -r '.items[].metadata.name' "$out")"
  for name in $names; do
    if ! k get secret "$name" -o json 2>"$err" | jq -S -c '.data // {}' >"$live"; then
      backup_failed "could not read Secret $name again to verify the backup: $(head -c 300 "$err" | tr '\n' ' ')"; return 2
    fi
    jq -S -c --arg n "$name" '.items[] | select(.metadata.name == $n) | .data' "$out" >"$saved"
    cmp -s "$live" "$saved" \
      || { backup_failed "Secret $name changed while it was backed up (or the copy is wrong): its data in the backup is not what the cluster holds"; return 2; }
  done
  rm -f "$acc" "$obj" "$err" "$live" "$saved"
  BACKUP_FILE="$out"
  info "backup: $out ($found Secret(s), mode 0600; every value compared with the cluster)"
  for key in "${ENCRYPTION_KEYS[@]}"; do
    if backup_has_key "$key"; then info "  holds the deployed $key (byte for byte)"; fi
  done
  info "  restore: kubectl --context $KUBE_CONTEXT replace -f $out   (create -f for a Secret that was deleted)"
  info "  it holds every key: move a copy to your secret store and keep it private"
  return 0
}
# backup_has_key <key>: agent-relay-secrets in BACKUP_FILE holds a non-empty <key>.
backup_has_key() {
  [[ -n "${BACKUP_FILE:-}" ]] && jq -e --arg k "$1" \
    '.items[] | select(.metadata.name == "agent-relay-secrets") | .data[$k] // "" | select(length > 0)' "$BACKUP_FILE" >/dev/null
}
# backup_key_to <key> <file>: the backed-up value of agent-relay-secrets/<key>, decoded, into <file> (0600).
backup_key_to() {
  ( umask 077; jq -j --arg k "$1" '.items[] | select(.metadata.name == "agent-relay-secrets") | .data[$k] // ""' "$BACKUP_FILE" \
      | base64 -d >"$2" ) || return 1
  [[ -s "$2" ]]
}
# release_absent: 0 only when helm itself answers "Error: release: not found".
# An unreachable cluster, a missing context, Forbidden or any other error is not
# proof of a fresh install.
release_absent() {
  local out rc=0
  RELEASE_STATUS_ERROR=""
  if ! command -v helm >/dev/null; then RELEASE_STATUS_ERROR="helm is not installed"; return 1; fi
  out="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" status "$RELEASE" 2>&1)" || rc=$?
  if [[ "$rc" == 0 ]]; then RELEASE_STATUS_ERROR="the release exists"; return 1; fi
  out="$(printf '%s\n' "$out" | grep -v '^WARNING: ' | sed '/^[[:space:]]*$/d')"
  [[ "$out" == "Error: release: not found" ]] && return 0
  RELEASE_STATUS_ERROR="$(head -c 200 <<<"$out" | tr '\n' ' ')"
  return 1
}
# guard_backup <label>: a verified backup, or proof that this is a fresh
# install (no install Secret, and helm says the release does not exist), or stop.
guard_backup() {
  local rc=0
  backup_install_secrets "$1" || rc=$?
  case "$rc" in
    0) ;;
    1) if release_absent; then
         info "fresh install: no install Secret exists and helm says release $RELEASE does not exist (nothing to back up)"
       else
         die "none of the install Secrets (${INSTALL_SECRETS[*]}) could be found, but that is not proof of a fresh install (helm status $RELEASE: ${RELEASE_STATUS_ERROR:-unknown}). Nothing was changed: check the kube context and namespace, then rerun"
       fi ;;
    *) die "no verified backup of the install Secrets (above), so nothing was changed. Fix the access (get on the Secrets ${INSTALL_SECRETS[*]}) or what changed them, then rerun" ;;
  esac
}

# --- Jobs as the master login ---------------------------------------------------
# master_job <name> <script> [PGOPTIONS] [configmap-name]: runs <script> (sh) as
# the master login in a psql Job (PSQL_IMAGE, verify-full against rds-ca) and
# waits up to MASTER_JOB_SECONDS; 0 once it completes. The master login comes
# from $WORK/admin.json through the short-lived Secret MASTER_JOB_SECRET (created,
# never applied; deleted after each Job). A ConfigMap named <configmap>, when
# given, is mounted at /job.
MASTER_SECRET_LIVE=""
REKEY_SECRET_LIVE=""
MASTER_JOB_SECRET=agent-relay-db-admin
# The random marker is written in the same create as the credentials. Record it
# before the request so a lost response can still be reconciled on EXIT.
owned_secret_create() {
  local name="$1" dir="$2" tracking="$3" attempt
  [[ -z "${!tracking}" ]] || { info "cleanup still pending for Secret $name" >&2; return 1; }
  attempt="$(openssl rand -hex 24)" && [[ ${#attempt} == 48 ]] || return 1
  printf '%s' "$attempt" >"$dir/CONFIGURE_RDS_ATTEMPT" || return 1
  printf -v "$tracking" '%s' "$attempt"
  k create secret generic "$name" --from-file="$dir" >/dev/null
}
owned_secret_delete() {
  local name="$1" attempt="$2" endpoint="/api/v1/namespaces/$NAMESPACE/secrets/$1" preconditions
  # Only filters and Kubernetes identifiers leave the pipeline. A foreign
  # object is never deleted, including replacement between GET and DELETE.
  preconditions="$(k get secret "$name" --ignore-not-found -o json | jq -ers --arg attempt "$attempt" '
    if length == 0 then "absent"
    elif (.[0].data.CONFIGURE_RDS_ATTEMPT // "") != ($attempt | @base64) then "foreign"
    else .[0].metadata | select((.uid | type == "string" and length > 0) and
      (.resourceVersion | type == "string" and length > 0)) | {uid,resourceVersion} | tojson end')" || {
    info "could not verify ownership of Secret $name; before cleanup compare the SHA-256 of its decoded CONFIGURE_RDS_ATTEMPT with $(printf %s "$attempt" | sha256_stdin) and use UID-conditional deletion" >&2; return 1; }
  case "$preconditions" in absent|foreign) return 0 ;; esac
  local options
  options="$(jq -cn --argjson pre "$preconditions" '{apiVersion:"v1",kind:"DeleteOptions",preconditions:$pre}')" || return 1
  if ! k delete --raw "$endpoint" -f - <<<"$options" >/dev/null; then
    info "could not remove Secret $name; retry exactly: printf '%s' '$options' | kubectl --context $KUBE_CONTEXT delete --raw '$endpoint' -f -" >&2
    return 1
  fi
}
master_secret_create() {
  local d="$WORK/master-secret"
  rm -rf "$d"; mkdir -p "$d"
  jq -jr .username "$WORK/admin.json" >"$d/PGUSER" && jq -jr .password "$WORK/admin.json" >"$d/PGPASSWORD" || return 1
  owned_secret_create "$MASTER_JOB_SECRET" "$d" MASTER_SECRET_LIVE || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}
master_secret_delete() {
  [[ -n "${MASTER_SECRET_LIVE:-}" ]] || return 0
  if owned_secret_delete "$MASTER_JOB_SECRET" "$MASTER_SECRET_LIVE"; then MASTER_SECRET_LIVE=""; fi
}
master_job() {
  local name="$1" script="$2" pgopts="${3:-}" cm="${4:-}"
  k delete job "$name" --ignore-not-found --wait=true >/dev/null || return 1
  jq -n --arg ns "$NAMESPACE" --arg name "$name" --arg img "$PSQL_IMAGE" --arg host "$RDS_HOST" --arg script "$script" \
        --arg pgopts "$pgopts" --arg secret "$MASTER_JOB_SECRET" --arg cm "$cm" '
    { apiVersion: "batch/v1", kind: "Job", metadata: { name: $name, namespace: $ns, labels: { "app.kubernetes.io/name": "configure-rds" } },
      spec: { backoffLimit: 0, ttlSecondsAfterFinished: 1800, template: { spec: {
        restartPolicy: "Never", automountServiceAccountToken: false,
        securityContext: { runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, seccompProfile: { type: "RuntimeDefault" } },
        volumes: ([ { name: "ca", configMap: { name: "rds-ca" } }, { name: "tmp", emptyDir: {} } ]
                  + (if $cm == "" then [] else [ { name: "job", configMap: { name: $cm } } ] end)),
        containers: [ { name: "psql", image: $img,
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          volumeMounts: ([ { name: "ca", mountPath: "/ca", readOnly: true }, { name: "tmp", mountPath: "/tmp" } ]
                         + (if $cm == "" then [] else [ { name: "job", mountPath: "/job", readOnly: true } ] end)),
          envFrom: [ { secretRef: { name: $secret } } ],
          env: [ { name: "PGHOST", value: $host }, { name: "PGPORT", value: "5432" }, { name: "PGDATABASE", value: "postgres" },
                 { name: "PGSSLMODE", value: "verify-full" }, { name: "PGSSLROOTCERT", value: "/ca/ca.crt" },
                 { name: "PGCONNECT_TIMEOUT", value: "15" }, { name: "HOME", value: "/tmp" },
                 { name: "PGOPTIONS", value: $pgopts } ],
          command: ["sh", "-c", $script] } ] } } } }' \
    | k apply -f - >/dev/null || return 1
  wait_job "$name" "${MASTER_JOB_SECONDS:-300}"
}
job_log() { k logs "job/$1" --tail="${2:-200}" 2>/dev/null | grep -v -i -E 'password|postgres(ql)?://' || true; }

# --- Database check (read-only) ---------------------------------------------------
# The Job script: per database, the objects the master login (the session user)
# owns, by kind, extension members excluded, and the rows in a few key tables
# (counted up to 1000). One line per database:
#   DB <db> absent
#   DB <db> owner=<o> master_owned=<n> tables=.. views=.. sequences=.. types=.. routines=.. schemas=.. other=.. rows=<t>:<n>,...
#   DB <db> ERROR <why>
# then DONE. Run with default_transaction_read_only=on.
dbcheck_job_sh() { cat <<'SH'
set -u
Q() { psql -X -A -t -q -v ON_ERROR_STOP=1 "$@"; }
v="$(Q -d postgres -c "select current_setting('server_version_num')" 2>&1)" \
  || { echo "CHECK_ERROR could not read the server version: $(printf '%s' "$v" | tr '\n' ' ' | cut -c1-200)"; exit 3; }
echo "SERVER $v"
OWNED_SQL="$(cat <<'SQL'
WITH me AS (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user),
sys AS (SELECT oid FROM pg_catalog.pg_namespace WHERE nspname IN ('pg_catalog', 'information_schema')
          OR nspname LIKE 'pg\_toast%' OR nspname LIKE 'pg\_temp\_%'),
ext AS (SELECT classid, objid FROM pg_catalog.pg_depend WHERE deptype = 'e'),
rel AS (SELECT c.relkind FROM pg_catalog.pg_class c WHERE c.relowner = (SELECT oid FROM me)
          AND c.relnamespace NOT IN (SELECT oid FROM sys) AND c.relkind IN ('r', 'p', 'f', 'v', 'm', 'S')
          AND NOT EXISTS (SELECT 1 FROM ext WHERE ext.classid = 'pg_catalog.pg_class'::regclass AND ext.objid = c.oid)),
typ AS (SELECT t.oid FROM pg_catalog.pg_type t WHERE t.typowner = (SELECT oid FROM me)
          AND t.typnamespace NOT IN (SELECT oid FROM sys)
          AND (t.typtype IN ('e', 'd', 'r', 'm') OR (t.typtype = 'c' AND (SELECT relkind FROM pg_catalog.pg_class WHERE oid = t.typrelid) = 'c'))
          AND NOT EXISTS (SELECT 1 FROM ext WHERE ext.classid = 'pg_catalog.pg_type'::regclass AND ext.objid = t.oid)),
fn AS (SELECT p.oid FROM pg_catalog.pg_proc p WHERE p.proowner = (SELECT oid FROM me)
          AND p.pronamespace NOT IN (SELECT oid FROM sys)
          AND NOT EXISTS (SELECT 1 FROM ext WHERE ext.classid = 'pg_catalog.pg_proc'::regclass AND ext.objid = p.oid)),
nsp AS (SELECT n.oid FROM pg_catalog.pg_namespace n WHERE n.nspowner = (SELECT oid FROM me)
          AND n.oid NOT IN (SELECT oid FROM sys)
          AND NOT EXISTS (SELECT 1 FROM ext WHERE ext.classid = 'pg_catalog.pg_namespace'::regclass AND ext.objid = n.oid)),
oth AS (SELECT 1 FROM pg_catalog.pg_shdepend d
          WHERE d.dbid = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
          AND d.refclassid = 'pg_catalog.pg_authid'::regclass AND d.refobjid = (SELECT oid FROM me) AND d.deptype = 'o'
          AND d.classid NOT IN ('pg_catalog.pg_class'::regclass, 'pg_catalog.pg_type'::regclass, 'pg_catalog.pg_proc'::regclass,
                                'pg_catalog.pg_namespace'::regclass, 'pg_catalog.pg_extension'::regclass, 'pg_catalog.pg_default_acl'::regclass)
          AND NOT EXISTS (SELECT 1 FROM ext WHERE ext.classid = d.classid AND ext.objid = d.objid))
SELECT (SELECT count(*) FROM rel WHERE relkind IN ('r', 'p', 'f')), (SELECT count(*) FROM rel WHERE relkind IN ('v', 'm')),
       (SELECT count(*) FROM rel WHERE relkind = 'S'), (SELECT count(*) FROM typ), (SELECT count(*) FROM fn),
       (SELECT count(*) FROM nsp), (SELECT count(*) FROM oth)
SQL
)"
check() { # db key-table...
  db="$1"; shift
  own="$(Q -d postgres -c "select pg_catalog.pg_get_userbyid(datdba) from pg_catalog.pg_database where datname = '$db'" 2>&1)" \
    || { echo "DB $db ERROR $(printf '%s' "$own" | tr '\n' ' ' | cut -c1-200)"; return; }
  [ -n "$own" ] || { echo "DB $db absent"; return; }
  counts="$(Q -d "$db" -F ' ' -c "$OWNED_SQL" 2>&1)" \
    || { echo "DB $db ERROR $(printf '%s' "$counts" | tr '\n' ' ' | cut -c1-200)"; return; }
  rows=""
  for t in "$@"; do
    # A failed lookup is "unknown", never "no such table".
    if ! sch="$(Q -d "$db" -c "select n.nspname from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace where c.relname = '$t' and c.relkind in ('r', 'p') and n.nspname not in ('pg_catalog', 'information_schema') order by (n.nspname = 'public') desc, 1 limit 1" 2>/dev/null)"; then
      rows="$rows${rows:+,}$t:unknown"; continue
    fi
    [ -n "$sch" ] || continue
    c="$(Q -d "$db" -c "select count(*) from (select 1 from \"$sch\".\"$t\" limit 1000) s" 2>/dev/null)" || c=unknown
    [ -n "$c" ] || c=unknown
    [ "$c" = 1000 ] && c=1000+
    rows="$rows${rows:+,}$t:$c"
  done
  set -- $counts
  [ "$#" = 7 ] || { echo "DB $db ERROR unexpected object counts: $counts"; return; }
  echo "DB $db owner=$own master_owned=$(( $1 + $2 + $3 + $4 + $5 + $6 + $7 )) tables=$1 views=$2 sequences=$3 types=$4 routines=$5 schemas=$6 other=$7 rows=${rows:-none}"
}
check relaycontrol users organizations workspaces sessions agents
check relaycast workspaces agents messages channels
check hoopdb session_index sessions session_events events
echo DONE
SH
}
# db_decision: the decision line from the check's lines on stdin (one of
#   in place OK: ... | reset needed: ... | data present: STOP. ... | UNKNOWN: ...).
# A fresh install's seed is not data: relaycontrol with at most one user (the
# bootstrap admin) and one organization, and no workspace.
db_decision() {
  awk '
    /^DB / {
      db = $2; seen[db] = 1
      if ($3 == "ERROR") { err = 1; next }
      if ($3 == "absent") next
      for (i = 3; i <= NF; i++) { split($i, kv, "="); f[kv[1]] = kv[2] }
      mo = f["master_owned"] + 0; total += mo; if (db == "hoopdb") hoop += mo
      n = split(f["rows"], r, ",")
      for (i = 1; i <= n; i++) {
        if (r[i] == "none") continue
        split(r[i], tc, ":")
        lim = (db == "relaycontrol" && (tc[1] == "users" || tc[1] == "organizations")) ? 1 : 0
        # Any database: --reset-databases drops all three.
        if (tc[2] == "unknown") unk = 1
        else if (tc[2] + 0 > lim) data = 1
      }
      delete f
    }
    END {
      if (err || !seen["relaycontrol"] || !seen["relaycast"] || !seen["hoopdb"]) {
        print "UNKNOWN: not every database could be checked (see above); nothing was decided"; exit }
      if (total == 0) { print "in place OK: the master login owns no object in relaycontrol, relaycast or hoopdb"; exit }
      reown = hoop == 0 ? "; --reown-master-objects hands them to the dedicated owners in place and keeps every row" : "; hoopdb holds master-owned objects (the legacy administrator-owned HoopDb layout), so --reown-master-objects does not apply"
      if (data) print "data present: STOP. " total " master-owned object(s), and key tables hold rows beyond an install seed: never --reset-databases" reown
      else if (unk) print "data present: STOP. " total " master-owned object(s), and some key-table row counts could not be read: treat them as data, never --reset-databases" reown
      else print "reset needed: " total " master-owned object(s); the key tables hold at most the install seed (1 bootstrap admin, 1 organization, no workspace). Confirm nothing is stored, then --reset-databases" reown
    }'
}
# master_owned <db>: that database's master_owned count from the check's lines on stdin (0 when absent).
# key_table_data: "data" when a key table anywhere holds rows beyond the install
# seed, else "unknown" when a count could not be read, else nothing (check lines on stdin).
key_table_data() {
  awk '$1 == "DB" && $3 != "ERROR" && $3 != "absent" {
         found = 0
         for (i = 3; i <= NF; i++) if ($i ~ /^rows=/) { found = 1; r = substr($i, 6); n = split(r, t, ",")
           for (j = 1; j <= n; j++) { if (t[j] == "none") continue; split(t[j], kv, ":")
             lim = ($2 == "relaycontrol" && (kv[1] == "users" || kv[1] == "organizations")) ? 1 : 0
             if (t[j] !~ /^[[:alnum:]_]+:[0-9]+[+]?$/) unk = 1; else if (kv[2] + 0 > lim) data = 1 }
           if (n == 0) unk = 1 }
         if (!found) unk = 1 }
       END { if (data) print "data"; else if (unk) print "unknown" }'
}
# Check every built-in controller that can start a release writer after pods
# drain. Unknown kinds and incomplete inventories are refusals.
reset_controllers_quiet() {
  local inventory
  inventory="$(k get cronjobs,jobs,statefulsets,daemonsets,replicasets,replicationcontrollers,hpa,deployments,pods -o json)" || return 1
  jq -e --arg release "$RELEASE" '
    def tagged:
      .metadata.labels["app.kubernetes.io/instance"] == $release or
      .metadata.annotations["meta.helm.sh/release-name"] == $release or
      .spec.template.metadata.labels["app.kubernetes.io/instance"] == $release or
      .spec.jobTemplate.metadata.labels["app.kubernetes.io/instance"] == $release or
      .spec.jobTemplate.spec.template.metadata.labels["app.kubernetes.io/instance"] == $release;
    def owned_by($parents): any(.metadata.ownerReferences[]?; .uid as $uid |
      any($parents[]; .metadata.uid == $uid));
    def quiet:
      if .kind == "CronJob" then .spec.suspend == true and ((.status.active // []) | length == 0)
      elif .kind == "Job" then any(.status.conditions[]?; (.type == "Complete" or .type == "Failed") and .status == "True")
      elif .kind == "Pod" then .status.phase == "Succeeded" or .status.phase == "Failed"
      elif (.kind == "Deployment" or .kind == "StatefulSet" or .kind == "ReplicaSet" or .kind == "ReplicationController") then .spec.replicas == 0
      else false end;
    (.items | type == "array") and (.items as $all |
      [$all[] | select(tagged)] as $roots |
      # CronJob -> Job -> Pod and Deployment -> ReplicaSet -> Pod. Generated
      # children may lack the parent release labels, so follow owner UIDs.
      [$all[] | select(owned_by($roots))] as $children |
      ($roots + $children + [$all[] | select(owned_by($children))]) as $release_objects |
      all($release_objects[]; quiet) and
      all($all[] | select(.kind == "HorizontalPodAutoscaler"); .spec.scaleTargetRef as $target |
        all($release_objects[]; .kind != $target.kind or .metadata.name != $target.name))
    )' <<<"$inventory" >/dev/null
}
eraser_placeholder() {
  python3 - "$1" <<'PYTHON'
import fcntl, os, secrets, stat, sys
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
with os.fdopen(fd, "r+b") as file:
    fcntl.flock(file, fcntl.LOCK_EX)
    meta = os.fstat(fd)
    if not stat.S_ISREG(meta.st_mode) or meta.st_nlink != 1:
        raise SystemExit("unexpected eraser file type or link count")
    if meta.st_size == 0:
        os.fchmod(fd, 0o600)
        file.write(secrets.token_hex(24).encode("ascii"))
        file.flush()
        os.fsync(fd)
PYTHON
}
master_owned() { awk -v db="$1" '$1 == "DB" && $2 == db { for (i = 3; i <= NF; i++) if ($i ~ /^master_owned=/) { sub(/^master_owned=/, "", $i); print $i; exit } } END {}' | { read -r n || true; echo "${n:-0}"; }; }

# --- Re-own (--reown-master-objects) -------------------------------------------------
# The SQL, run as the master in each database with -v owner=<dedicated owner>: in
# one transaction, the master's schemas (first: the new owner needs CREATE on
# each object's schema), tables, views, materialized views, foreign tables,
# sequences that no table owns (a table's own move with it), types and routines
# become <owner>'s. Extension members are left alone. Anything else the master
# still owns in the database rolls the whole transaction back. Nothing is dropped.
reown_sql() { cat <<'SQL'
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '30s';
SELECT set_config('agent_relay.reown_owner', :'owner', true) \g /dev/null
DO $reown$
DECLARE
  tgt text := current_setting('agent_relay.reown_owner');
  me oid := (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user);
  r record;
  n_sch int := 0; n_rel int := 0; n_seq int := 0; n_typ int := 0; n_fn int := 0;
  left_n int; left_list text;
BEGIN
  IF current_setting('server_version_num')::int < 160000 THEN
    RAISE EXCEPTION 'REOWN: PostgreSQL 16 or later is required';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = tgt) THEN
    RAISE EXCEPTION 'REOWN: role % does not exist (rds-setup.sh pre creates it)', tgt;
  END IF;
  IF tgt = current_user OR (SELECT rolsuper OR rolcreaterole OR rolcreatedb FROM pg_catalog.pg_roles WHERE rolname = tgt) THEN
    RAISE EXCEPTION 'REOWN: % is not a dedicated owner login (it is the master, or has SUPERUSER, CREATEROLE or CREATEDB)', tgt;
  END IF;
  IF NOT pg_catalog.pg_has_role(current_user, tgt, 'SET') THEN
    RAISE EXCEPTION 'REOWN: the master login may not SET ROLE % (rds-setup.sh pre grants it: GRANT % TO CURRENT_USER WITH SET TRUE)', tgt, tgt;
  END IF;
  FOR r IN SELECT n.nspname FROM pg_catalog.pg_namespace n
           WHERE n.nspowner = me AND n.nspname NOT IN ('pg_catalog', 'information_schema')
             AND n.nspname NOT LIKE 'pg\_toast%' AND n.nspname NOT LIKE 'pg\_temp\_%'
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_namespace'::regclass AND e.objid = n.oid)
           ORDER BY 1 LOOP
    EXECUTE format('ALTER SCHEMA %I OWNER TO %I', r.nspname, tgt);
    n_sch := n_sch + 1;
  END LOOP;
  FOR r IN SELECT c.oid, c.relkind FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
           WHERE c.relowner = me AND c.relkind IN ('r', 'p', 'f', 'v', 'm')
             AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\_toast%'
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_class'::regclass AND e.objid = c.oid)
           ORDER BY c.oid LOOP
    CONTINUE WHEN (SELECT relowner FROM pg_catalog.pg_class WHERE oid = r.oid) <> me;
    EXECUTE format('ALTER %s %s OWNER TO %I',
      CASE r.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'TABLE' END,
      r.oid::regclass, tgt);
    n_rel := n_rel + 1;
  END LOOP;
  FOR r IN SELECT c.oid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
           WHERE c.relowner = me AND c.relkind = 'S'
             AND n.nspname NOT IN ('pg_catalog', 'information_schema')
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_class'::regclass AND e.objid = c.oid)
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d WHERE d.classid = 'pg_catalog.pg_class'::regclass AND d.objid = c.oid
                               AND d.refclassid = 'pg_catalog.pg_class'::regclass AND d.deptype IN ('a', 'i'))
           ORDER BY c.oid LOOP
    EXECUTE format('ALTER SEQUENCE %s OWNER TO %I', r.oid::regclass, tgt);
    n_seq := n_seq + 1;
  END LOOP;
  FOR r IN SELECT t.oid, t.typtype FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
           WHERE t.typowner = me AND n.nspname NOT IN ('pg_catalog', 'information_schema')
             AND (t.typtype IN ('e', 'd', 'r', 'm') OR (t.typtype = 'c' AND (SELECT relkind FROM pg_catalog.pg_class WHERE oid = t.typrelid) = 'c'))
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_type'::regclass AND e.objid = t.oid)
           ORDER BY t.typtype = 'm', t.oid LOOP   -- a range first: PostgreSQL 17+ moves its multirange with it
    CONTINUE WHEN (SELECT typowner FROM pg_catalog.pg_type WHERE oid = r.oid) <> me;
    EXECUTE format('ALTER %s %s OWNER TO %I', CASE r.typtype WHEN 'd' THEN 'DOMAIN' ELSE 'TYPE' END, r.oid::regtype, tgt);
    n_typ := n_typ + 1;
  END LOOP;
  FOR r IN SELECT p.oid FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
           WHERE p.proowner = me AND n.nspname NOT IN ('pg_catalog', 'information_schema')
             AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = 'pg_catalog.pg_proc'::regclass AND e.objid = p.oid)
           ORDER BY p.oid LOOP
    EXECUTE format('ALTER ROUTINE %s OWNER TO %I', r.oid::regprocedure, tgt);
    n_fn := n_fn + 1;
  END LOOP;
  -- Nothing else of the master's may be left in this database.
  SELECT count(*), string_agg(pg_catalog.pg_describe_object(d.classid, d.objid, d.objsubid), '; ' ORDER BY d.classid, d.objid)
    INTO left_n, left_list
    FROM pg_catalog.pg_shdepend d
   WHERE d.dbid = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
     AND d.refclassid = 'pg_catalog.pg_authid'::regclass AND d.refobjid = me AND d.deptype = 'o'
     AND d.classid NOT IN ('pg_catalog.pg_extension'::regclass, 'pg_catalog.pg_default_acl'::regclass)
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend e WHERE e.deptype = 'e' AND e.classid = d.classid AND e.objid = d.objid);
  IF left_n > 0 THEN
    RAISE EXCEPTION 'REOWN: the master login still owns % object(s) this re-own does not move (%); the transaction was rolled back, nothing changed', left_n, left(left_list, 600);
  END IF;
  RAISE NOTICE 'REOWNED schemas=% relations=% sequences=% types=% routines=%', n_sch, n_rel, n_seq, n_typ, n_fn;
END
$reown$;
-- Relaycast: tables the master created carry no grants to relaycast_runtime
-- (relaycast_owner's default privileges cover only tables it creates later,
-- and an owner change keeps the old ACL): restore the runtime contract the
-- chart's guard checks, as relaycast_owner, in the same transaction.
SELECT :'owner' = 'relaycast_owner' AS reown_relaycast \gset
\if :reown_relaycast
SET LOCAL ROLE relaycast_owner;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO relaycast_runtime;
GRANT SELECT, USAGE, UPDATE ON ALL SEQUENCES IN SCHEMA public TO relaycast_runtime;
DO $ledger$ BEGIN
  IF to_regclass('public._engine_migrations') IS NOT NULL THEN
    REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON public._engine_migrations FROM relaycast_runtime;
    GRANT SELECT ON public._engine_migrations TO relaycast_runtime;
  END IF;
END $ledger$;
RESET ROLE;
\endif
COMMIT;
SQL
}
# The Job script: for each "<db>:<owner>" in REOWN_TARGETS (env) whose database
# exists, reown.sql (mounted at /job) in its own transaction.
#   REOWNED <db> -> <owner>: schemas=.. relations=.. sequences=.. types=.. routines=..
#   REOWN_FAIL <db>: <why>
reown_job_sh() { cat <<'SH'
set -u
fail=0
for spec in $REOWN_TARGETS; do
  db="${spec%%:*}"; owner="${spec#*:}"
  ex="$(psql -X -A -t -q -v ON_ERROR_STOP=1 -d postgres -c "select 1 from pg_catalog.pg_database where datname = '$db'" 2>&1)" \
    || { echo "REOWN_FAIL $db: $(printf '%s' "$ex" | tr '\n' ' ' | cut -c1-200)"; fail=1; continue; }
  [ -n "$ex" ] || { echo "REOWN $db absent"; continue; }
  out="$(psql -X -q -d "$db" -v owner="$owner" -f "${REOWN_SQL:-/job/reown.sql}" 2>&1)"; rc=$?
  line="$(printf '%s\n' "$out" | sed -n 's/.*NOTICE: *REOWNED //p' | tail -n 1)"
  if [ "$rc" = 0 ] && [ -n "$line" ]; then echo "REOWNED $db -> $owner: $line"
  else
    why="$(printf '%s\n' "$out" | grep -E 'ERROR|FATAL|REOWN' | tr '\n' ' ' | cut -c1-700)"
    [ -n "$why" ] || why="$(printf '%s\n' "$out" | tail -n 3 | tr '\n' ' ' | cut -c1-400) (psql exit $rc)"
    echo "REOWN_FAIL $db: $why"; fail=1
  fi
done
exit "$fail"
SH
}

# --- Re-key (--rekey-missing-logins) -------------------------------------------------
# rekey_dir: this target's pending journal folder (cluster, namespace, region, RDS host).
rekey_target() { printf 'context=%s\nnamespace=%s\nregion=%s\nrds_host=%s\n' "$KUBE_CONTEXT" "$NAMESPACE" "$AWS_REGION" "$RDS_HOST"; }
rekey_dir() { printf '%s/rekey-pending/%s' "$STATE_DIR" "$(rekey_target | sha256_stdin | cut -c1-16)"; }
rekey_pending() { [[ -s "$(rekey_dir)/journal" ]]; }
# The Job script (sh; the passwords mounted at /secret, never on a command line):
#   1. one psql session: BEGIN, every login must exist and be a plain login
#      (not the session user, no SUPERUSER/CREATEROLE), ALTER ROLE ... PASSWORD
#      for each, COMMIT (idempotent: a rerun sets the same passwords);
#   2. whatever 1 reported (an earlier run may have committed already), a fresh
#      sign-in as each login with its journal password:
#        AUTH_OK <role>     SELECT 1 returned 1, or the exact refusal PostgreSQL
#                           gives only after the password was accepted (no CONNECT
#                           on database postgres)
#        AUTH_FAIL <role>   password authentication explicitly failed for this user
#        AUTH_NOLOGIN <role> bulls96_digest_narrative only: the password was accepted,
#                           but the role is NOLOGIN (PostgreSQL checks LOGIN after
#                           authentication)
#        AUTH_UNKNOWN        another error, including DNS, TLS or another login's NOLOGIN
# Exit 0 only when every login is AUTH_OK.
rekey_job_sh() { cat <<'SH'
set -u
S="${SECRET_DIR:-/secret}"; W="${WORK_DIR:-/tmp}"
if [ "${VERIFY_ONLY:-0}" != 1 ]; then
n=0; in_list=""
while read -r r; do [ -n "$r" ] && { n=$((n + 1)); in_list="$in_list${in_list:+,}'$r'"; }; done <"$S/roles"
{ echo '\set ON_ERROR_STOP on'; echo 'BEGIN;'
  echo "DO \$\$BEGIN IF (SELECT count(*) FROM pg_catalog.pg_roles WHERE rolname IN ($in_list) AND rolname <> session_user AND rolcanlogin AND rolname <> 'bulls96_session_erase_search' AND NOT rolsuper AND NOT rolcreaterole) <> $n THEN RAISE EXCEPTION 'REKEY: not every login exists as a plain login'; END IF; END\$\$;"
} >"$W/rekey.sql"
i=0
while read -r r; do
  [ -n "$r" ] || continue
  i=$((i + 1))
  echo "\\set p$i \`cat $S/pw-$r\`" >>"$W/rekey.sql"
  echo "ALTER ROLE \"$r\" WITH PASSWORD :'p$i';" >>"$W/rekey.sql"
done <"$S/roles"
echo 'COMMIT;' >>"$W/rekey.sql"
PGUSER="$(cat "$S/PGUSER")" PGPASSWORD="$(cat "$S/PGPASSWORD")" psql -X -q -d postgres -f "$W/rekey.sql" >"$W/alter.out" 2>&1
ae=$?
cut -c1-300 "$W/alter.out"
echo "ALTER_EXIT $ae"
rm -f "$W/rekey.sql" "$W/alter.out"
fi
fail=0
while read -r r; do
  [ -n "$r" ] || continue
  out="$(PGUSER="$r" PGPASSWORD="$(cat "$S/pw-$r")" psql -X -A -t -d postgres -c 'select 1' 2>&1)"; arc=$?
  if [ "$arc" = 0 ] && [ "$(printf '%s' "$out" | tr -d '[:space:]')" = 1 ]; then echo "AUTH_OK $r"
  else
    case "$out" in
      *'FATAL:  permission denied for database "postgres"'*)
        echo "AUTH_OK $r (signed in; CONNECT on database postgres refused after authentication)" ;;
      *"FATAL:  password authentication failed for user \"$r\""*)
        echo "AUTH_FAIL $r: password authentication failed"; fail=1 ;;
      *"FATAL:  role \"$r\" is not permitted to log in"*)
        # Named only for the digest narrative role (its fix is ALTER ROLE ... LOGIN); any
        # other login must log in, so its NOLOGIN stays inconclusive (fail closed).
        if [ "$r" = bulls96_digest_narrative ]; then echo "AUTH_NOLOGIN $r: the password was accepted, but the role is NOLOGIN"
        else echo "AUTH_UNKNOWN $r: sign-in inconclusive"; fi
        fail=1 ;;
      *) echo "AUTH_UNKNOWN $r: sign-in inconclusive"; fail=1 ;;
    esac
  fi
done <"$S/roles"
exit "$fail"
SH
}
login_secret_delete() {
  [[ -n "${REKEY_SECRET_LIVE:-}" ]] || return 0
  owned_secret_delete "$REKEY_SECRET_NAME" "$REKEY_SECRET_LIVE" || return 1
  REKEY_SECRET_LIVE=""
}
# run_login_job <name> <secret-dir> <verify-only>: runs rekey_job_sh in a Job with
# <secret-dir> (roles, pw-<role>, and the master login unless verify-only) as a
# short-lived Secret mounted at /secret; the filtered log goes to $WORK/<name>.log
# and is printed. The Secret is deleted afterwards. 0 when the Job completed.
run_login_job() {
  local job="$1" sd="$2" verify="$3" state=1
  printf '%s' "$(rekey_job_sh)" >"$WORK/$job-run.sh"
  # create, never apply: no last-applied copy of the passwords
  REKEY_SECRET_NAME="$job"
  if ! owned_secret_create "$job" "$sd" REKEY_SECRET_LIVE; then rm -rf "$sd"; return 1; fi
  rm -rf "$sd"
  k delete job "$job" --ignore-not-found --wait=true >/dev/null || return 1
  k delete configmap "$job" --ignore-not-found >/dev/null || return 1
  # The cleanup flag stays set until the Secret is really gone (the EXIT trap retries).
  k create configmap "$job" --from-file=run.sh="$WORK/$job-run.sh" >/dev/null \
    || { login_secret_delete || true; return 1; }
  if jq -n --arg ns "$NAMESPACE" --arg n "$job" --arg img "$PSQL_IMAGE" --arg host "$RDS_HOST" --arg verify "$verify" '
   { apiVersion: "batch/v1", kind: "Job", metadata: { name: $n, namespace: $ns, labels: { "app.kubernetes.io/name": "configure-rds" } },
     spec: { backoffLimit: 0, ttlSecondsAfterFinished: 1800, template: { spec: {
       restartPolicy: "Never", automountServiceAccountToken: false,
       securityContext: { runAsNonRoot: true, runAsUser: 26, runAsGroup: 26, fsGroup: 26, seccompProfile: { type: "RuntimeDefault" } },
       volumes: [ { name: "secret", secret: { secretName: $n, defaultMode: 288 } }, { name: "tmp", emptyDir: {} },
                  { name: "run", configMap: { name: $n } }, { name: "ca", configMap: { name: "rds-ca" } } ],
       containers: [ { name: "psql", image: $img, command: ["sh", "/job/run.sh"],
         env: [ { name: "PGHOST", value: $host }, { name: "PGPORT", value: "5432" },
                { name: "PGSSLMODE", value: "verify-full" }, { name: "PGSSLROOTCERT", value: "/ca/ca.crt" },
                { name: "PGCONNECT_TIMEOUT", value: "15" }, { name: "HOME", value: "/tmp" },
                { name: "VERIFY_ONLY", value: (if $verify == "1" then "1" else "0" end) } ],
         securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
         volumeMounts: [ { name: "secret", mountPath: "/secret", readOnly: true }, { name: "run", mountPath: "/job", readOnly: true },
                         { name: "tmp", mountPath: "/tmp" }, { name: "ca", mountPath: "/ca", readOnly: true } ] } ] } } } }' \
     | k apply -f - >/dev/null; then
    wait_job "$job" "${MASTER_JOB_SECONDS:-300}" && state=0
  fi
  # Only connection strings are filtered: psql's errors never print a password, and
  # "password authentication failed" must stay to name the login that failed.
  k logs "job/$job" 2>/dev/null | grep -v -E 'postgres(ql)?://' >"$WORK/$job.log" || true
  login_secret_delete || state=1
  k delete configmap "$job" --ignore-not-found >/dev/null 2>&1 || true
  sed 's/^/    /' "$WORK/$job.log"
  return "$state"
}
# verify_saved_logins: every dedicated login signs in with the password saved in
# $STATE_DIR/passwords (a Job; no master login involved). Prints the ones that
# do not, space-separated (empty when all do). Fails when the Job could not run.
# Another machine may have re-keyed them since this one saved its passwords.
# bulls96_session_erase_search is left out: on the dedicated layout rds-setup.sh
# pre creates it NOLOGIN with no password (no Secret uses its file).
# bulls96_digest_narrative is left out too unless PROVISION_DIGEST_NARRATIVE_LOGIN=1
# (NOLOGIN by default; no Secret this script writes uses it).
verify_saved_logins() {
  local job=agent-relay-verify-logins sd="$WORK/verify-secret" r bad="" roles=()
  for r in "${DEDICATED_LOGINS[@]}"; do
    if [[ "$r" == "$DIGEST_NARRATIVE_ROLE" ]] && digest_narrative_login_optional; then continue; fi
    roles+=("$r")
  done
  rm -rf "$sd"; mkdir -p "$sd"
  printf '%s\n' "${roles[@]}" >"$sd/roles"
  for r in "${roles[@]}"; do cp "$STATE_DIR/passwords/$r" "$sd/pw-$r" || return 1; done
  run_login_job "$job" "$sd" 1 >&2 || true
  [[ -z "${REKEY_SECRET_LIVE:-}" ]] || return 1
  if [[ -n "$(digest_nologin_remedy "$WORK/$job.log")" ]]; then
    die "the saved-login check stopped:$(digest_nologin_remedy "$WORK/$job.log") No Secret was written; nothing after step 3 ran"
  fi
  # Every login needs an explicit result; a Job that stopped part way checked nothing.
  for r in "${roles[@]}"; do grep -qE "^AUTH_(OK|FAIL) $r( |:|$)" "$WORK/$job.log" || return 1; done
  for r in "${roles[@]}"; do grep -qE "^AUTH_OK $r( |$)" "$WORK/$job.log" || bad="$bad $r"; done
  printf '%s' "${bad# }"
}
# rekey_logins [role...]: new passwords for exactly these dedicated logins (or,
# with none given, the pending journal's), as the master, from a Job. See
# --rekey-missing-logins above. Dies unless every login proved its new password
# and the passwords were saved to $STATE_DIR/passwords and read back.
# rekey_lock_acquire: one run per STATE_DIR at a time. Taken before the saved
# logins are checked and held until EXIT, so the check, any re-key (journal, Job,
# saved passwords) and the Secret writes see no other run. Two overlapping runs could otherwise
# each write the shared journal, and one would save passwords its Job never
# checked.
#   - The lock is a directory created with os.mkdir (one creator wins) whose owner file holds this
#     run's token: pid, host and a random nonce, written whole (tmp + mv).
#   - A persistent local guard file serializes directory creation, takeover and
#     release. Its kernel lock is freed when a process dies. The directory lock
#     still refuses an owner on another host or an unwritten owner.
#   - A lock from another host, or one whose owner is not written yet, is never
#     broken. Release removes the lock only while it still holds our token.
#   - Installers from before the guard (release-pinned copies sharing this
#     STATE_DIR) recover a dead owner only while holding the directory
#     $lock.takeover, and do not take the guard. A takeover here therefore also
#     creates $lock.takeover (os.mkdir, before the final owner check) and keeps it
#     until the replacement owner is published, so the two never interleave. An
#     existing $lock.takeover is ambiguous (an older run mid-recovery, or one that
#     died there): the takeover is refused, never guessed.
REKEY_LOCK_HELD="" REKEY_LOCK_TOKEN="" REKEY_GUARD_ERROR="" REKEY_TAKEOVER_GATE=""
rekey_guard_acquire() { # <wait>: 0 refuses a busy guard; 1 waits up to 10 s
  local guard="$STATE_DIR/rekey.lock.guard" attempt rc
  REKEY_GUARD_ERROR=unusable
  command -v python3 >/dev/null 2>&1 || return 2
  mkdir -p "$STATE_DIR" || return 2
  for attempt in 1 2 3; do
    exec 9>>"$guard" || return 2
    if python3 - "$1" "$guard" 2>/dev/null <<'PYLOCK'
import fcntl, os, stat, sys, time
meta = os.fstat(9)
if not stat.S_ISREG(meta.st_mode) or meta.st_nlink != 1:
    raise SystemExit(2)
deadline = time.monotonic() + (10 if sys.argv[1] == "1" else 0)
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.monotonic() >= deadline:
            raise SystemExit(1)
        time.sleep(0.05)
    except OSError:
        raise SystemExit(2)
try:
    path = os.stat(sys.argv[2], follow_symlinks=False)
except FileNotFoundError:
    raise SystemExit(3)
except OSError:
    raise SystemExit(2)
if (path.st_dev, path.st_ino) != (meta.st_dev, meta.st_ino):
    raise SystemExit(3)
PYLOCK
    then
      REKEY_GUARD_ERROR=""
      return 0
    else
      rc=$?
    fi
    exec 9>&-
    if [[ "$rc" != 3 ]]; then
      [[ "$rc" == 1 ]] && REKEY_GUARD_ERROR=busy
      return "$rc"
    fi
  done
  return 2
}
rekey_guard_release() { exec 9>&-; }
rekey_takeover_gate_release() { # only the gate this run created
  [[ -n "$REKEY_TAKEOVER_GATE" ]] || return 0
  rmdir "$REKEY_TAKEOVER_GATE" 2>/dev/null \
    || printf 'WARNING: could not remove the takeover gate %s; dead-owner recovery refuses until it is removed by hand\n' "$REKEY_TAKEOVER_GATE" >&2
  REKEY_TAKEOVER_GATE=""
}
rekey_lock_refuse() { # called only while the guard is held
  rekey_takeover_gate_release
  rekey_guard_release
  die "$*"
}
rekey_lock_mkdir() { # os.mkdir has the needed EEXIST contract across coreutils variants
  python3 - "$1" 2>/dev/null <<'PYMKDIR'
import os, sys
try:
    os.mkdir(sys.argv[1], 0o700)
except FileExistsError:
    raise SystemExit(1)
except OSError:
    raise SystemExit(2)
PYMKDIR
}
rekey_lock_owner_dead() { # <owner line>: a run on this host that is gone
  local opid ohost rest
  read -r opid ohost rest <<<"$1"
  [[ "$opid" =~ ^[0-9]+$ && "$ohost" == "$(uname -n)" && -n "$rest" ]] && ! kill -0 "$opid" 2>/dev/null
}
rekey_lock_acquire() {
  local lock="$STATE_DIR/rekey.lock" owner again nonce stale _
  [[ -z "$REKEY_LOCK_HELD" ]] || return 0
  nonce="$(openssl rand -hex 16)" && [[ ${#nonce} == 32 ]] || die "could not make a re-key lock token; nothing was changed"
  REKEY_LOCK_TOKEN="$$ $(uname -n) $nonce"
  if ! rekey_guard_acquire 0; then
    [[ "$REKEY_GUARD_ERROR" == busy ]] \
      && die "another run is acquiring or releasing the re-key lock $lock; rerun once it is done. Nothing was changed"
    die "the re-key guard $lock.guard is not usable (check python3 and state directory permissions); nothing was changed"
  fi
  # Retired directories are safe to remove only while no other local run can
  # create, take over, or release the primary lock.
  for stale in "$lock".stale.*; do
    [[ -e "$stale" ]] || continue
    rm -rf "$stale" || rekey_lock_refuse "could not remove retired re-key lock $stale; nothing was changed"
  done
  for _ in 1 2 3; do
    if rekey_lock_mkdir "$lock"; then
      REKEY_LOCK_HELD="$lock"
      { printf '%s\n' "$REKEY_LOCK_TOKEN" >"$lock/owner.tmp" && mv -f "$lock/owner.tmp" "$lock/owner"; } \
        || rekey_lock_refuse "could not write the re-key lock $lock; nothing was changed"
      # Published: an older installer now sees a live owner, so its gate can go.
      rekey_takeover_gate_release
      rekey_guard_release
      return 0
    else
      [[ "$?" == 1 ]] || rekey_lock_refuse "could not create the re-key lock $lock; nothing was changed"
    fi
    owner="$(cat "$lock/owner" 2>/dev/null || true)"
    rekey_lock_owner_dead "$owner" \
      || rekey_lock_refuse "another configure-rds.sh run on this STATE_DIR holds the re-key lock $lock (${owner:-its owner is still being written}). Wait for it to finish; if that run is gone, remove $lock and rerun. Nothing was changed"
    # The guard holds current contenders out; the legacy gate holds older ones
    # out, from before the final owner check until the replacement is published.
    if [[ -z "$REKEY_TAKEOVER_GATE" ]]; then
      if rekey_lock_mkdir "$lock.takeover"; then
        REKEY_TAKEOVER_GATE="$lock.takeover"
      elif [[ "$?" == 1 ]]; then
        rekey_lock_refuse "another run (possibly an older configure-rds.sh) is recovering the re-key lock $lock: $lock.takeover exists. Rerun once it is done; if no run is, check that $lock/owner is gone or dead, remove $lock.takeover, and rerun. Nothing was changed"
      else
        rekey_lock_refuse "could not create the takeover gate $lock.takeover; nothing was changed"
      fi
    fi
    # The guard holds all local contenders out while we recheck the owner.
    again="$(cat "$lock/owner" 2>/dev/null || true)"
    if [[ "$again" == "$owner" ]]; then
      info "taking over the re-key lock of run ${owner%% *} on $(uname -n) (no longer running)"
      stale="$lock.stale.$nonce"
      mv "$lock" "$stale" || rekey_lock_refuse "could not retire the dead re-key lock $lock; nothing was changed"
      rm -rf "$stale" || rekey_lock_refuse "could not remove retired re-key lock $stale; nothing was changed"
    fi
  done
  rekey_lock_refuse "could not take the re-key lock $lock; nothing was changed"
}
rekey_lock_release() { # only our own lock: a replacement owner's is left alone
  [[ -n "${REKEY_LOCK_HELD:-}" ]] || return 0
  if ! rekey_guard_acquire 1; then
    if [[ "$REKEY_GUARD_ERROR" == busy ]]; then
      printf 'WARNING: re-key guard busy for 10 s; leaving %s in place for dead-owner recovery\n' "$REKEY_LOCK_HELD" >&2
    else
      printf 'WARNING: re-key guard not usable (check python3 and state directory permissions); leaving %s in place for dead-owner recovery\n' "$REKEY_LOCK_HELD" >&2
    fi
    return 1
  fi
  if [[ "$(cat "$REKEY_LOCK_HELD/owner" 2>/dev/null || true)" == "$REKEY_LOCK_TOKEN" ]]; then
    local stale="$REKEY_LOCK_HELD.stale.${REKEY_LOCK_TOKEN##* }"
    if ! mv "$REKEY_LOCK_HELD" "$stale"; then
      printf 'WARNING: could not retire the re-key lock %s; leaving it in place for dead-owner recovery\n' "$REKEY_LOCK_HELD" >&2
      rekey_guard_release
      return 1
    fi
    if ! rm -rf "$stale"; then
      printf 'WARNING: could not remove retired re-key lock %s; remove it after checking its owner\n' "$stale" >&2
      rekey_guard_release
      return 1
    fi
  fi
  rekey_guard_release
  REKEY_LOCK_HELD=""
}
# scrub_local_credentials: every local copy of a password this run made under
# $WORK: the master login (admin.json, admin.pw) and the password scratch
# directories of the master, re-key and verify Secrets. EXIT calls it before any
# step that talks to the cluster, so an interrupted or exiting Secret cleanup
# can no longer leave a password on disk.
scrub_local_credentials() {
  [[ -n "${WORK:-}" ]] || return 0
  rm -rf "$WORK/admin.json" "$WORK/admin.pw" "$WORK/master-secret" "$WORK/rekey-secret" "$WORK/verify-secret"
}
rekey_exit_cleanup() {
  local status=$?
  trap - EXIT
  scrub_local_credentials || printf 'WARNING: could not remove a temporary password file under %s\n' "$WORK" >&2
  master_secret_delete || true
  login_secret_delete || true
  rm -rf "$WORK" ${CHART_DIR:+"$CHART_DIR"} || printf 'WARNING: could not remove temporary installer files\n' >&2
  rekey_lock_release || printf 'WARNING: the re-key lock remains for dead-owner recovery\n' >&2
  exit "$status"
}
# rekey_retire_journal <pend>: one rename takes the finished journal out of the
# pending path (interrupted before it, the complete journal replays; after it,
# none is pending); the renamed copy is then deleted.
# rekey_sweep_done: removes retired journal copies a run left behind when it
# stopped between the rename and the delete (their passwords are already saved
# and read back in $STATE_DIR/passwords). Until then they sit in the 0700
# rekey-pending folder with their 0600 files.
rekey_sweep_done() {
  local d
  for d in "$STATE_DIR"/rekey-pending/.done-*; do
    [[ -e "$d" ]] || continue
    rm -rf "$d" || info "could not remove the retired journal copy $d (saved passwords); remove it by hand"
  done
}
rekey_retire_journal() {
  local done_dir="$STATE_DIR/rekey-pending/.done-$$-$RANDOM$RANDOM"
  mv "$1" "$done_dir" || die "every password is saved and read back, but the journal $1 could not be retired; remove it, then rerun"
  rm -rf "$done_dir"
}
rekey_logins() {
  local pend roles=() r master job=agent-relay-rekey-logins sd ok_all=1 state
  rekey_lock_acquire
  rekey_sweep_done
  pend="$(rekey_dir)"
  if rekey_pending; then
    cmp -s "$pend/target" <(rekey_target) || die "the pending re-key journal $pend is for another target; nothing was changed"
    while read -r r; do [[ -n "$r" ]] && roles+=("$r"); done <"$pend/roles"
    if (( $# )) && [[ "$*" != "${roles[*]}" ]]; then
      die "a re-key of other logins is pending ($pend: ${roles[*]}); finish it first: rerun with --rekey-missing-logins"
    fi
    info "resuming the pending re-key in $pend (its passwords are reused, never regenerated)"
  else
    roles=("$@")
  fi
  (( ${#roles[@]} )) || die "no login to re-key"
  [[ -s "$WORK/admin.json" ]] || die "the master login is not loaded"
  master="$(jq -r .username "$WORK/admin.json")"
  for r in "${roles[@]}"; do
    [[ "$r" =~ ^[a-z_][a-z0-9_]{0,62}$ ]] || die "not a login name: $r"
    in_list "$r" "${DEDICATED_LOGINS[@]}" || die "$r is not one of the release's dedicated logins; --rekey-missing-logins changes only those (${DEDICATED_LOGINS[*]}). Nothing was changed"
    [[ "$r" != "$master" && "$r" != "${RDS_ADMIN_USER:-postgres}" ]] || die "$r is the master login: it is never re-keyed here (rotate it in RDS and Secrets Manager). Nothing was changed"
  done
  log "Re-keying ${#roles[@]} dedicated login(s) on $RDS_HOST: ${roles[*]}"
  # The journal first, before any SQL: from here on a rerun reuses these passwords.
  mkdir -p "$pend"; chmod 700 "$STATE_DIR/rekey-pending" "$pend"
  if [[ ! -s "$pend/journal" ]]; then
    rekey_target >"$pend/target"
    printf '%s\n' "${roles[@]}" >"$pend/roles"
    # No journal yet, so no SQL ran: a password file an interrupted attempt left
    # incomplete is replaced. Each one is written to a temp file, checked, then
    # renamed into place; once the journal exists they are never regenerated.
    for r in "${roles[@]}"; do
      [[ "$(cat "$pend/pw-$r" 2>/dev/null)" =~ ^[0-9a-f]{48}$ ]] && continue
      if ! { ( umask 077; openssl rand -hex 24 | tr -d '\n' >"$pend/.pw-$r.tmp" ) \
             && [[ "$(cat "$pend/.pw-$r.tmp")" =~ ^[0-9a-f]{48}$ ]] && mv -f "$pend/.pw-$r.tmp" "$pend/pw-$r"; }; then
        die "could not generate a password for $r; nothing was changed in the database"
      fi
    done
    printf 'state=pending\nstarted=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$pend/journal"
    chmod 600 "$pend"/*
    info "pending journal: $pend (new passwords generated once; reused by every rerun until this finishes)"
  fi
  sd="$WORK/rekey-secret"; rm -rf "$sd"; mkdir -p "$sd"
  jq -jr .username "$WORK/admin.json" >"$sd/PGUSER"; jq -jr .password "$WORK/admin.json" >"$sd/PGPASSWORD"
  printf '%s\n' "${roles[@]}" >"$sd/roles"
  for r in "${roles[@]}"; do cp "$pend/pw-$r" "$sd/pw-$r"; done
  state=Failed
  if run_login_job "$job" "$sd" 0; then state=Complete; fi
  for r in "${roles[@]}"; do grep -qE "^AUTH_OK $r( |$)" "$WORK/$job.log" || ok_all=0; done
  if [[ "$state" != Complete || "$ok_all" != 1 ]]; then
    die "not every login proved its new password (Job: $state; log above).$(digest_nologin_remedy "$WORK/$job.log") The pending passwords stay in $pend and nothing was saved: fix the cause, then rerun with --rekey-missing-logins (it reuses them and converges)"
  fi
  # Publish: copy, read back, and only then drop the journal.
  mkdir -p "$STATE_DIR/passwords"; chmod 700 "$STATE_DIR/passwords"
  for r in "${roles[@]}"; do
    { cp "$pend/pw-$r" "$STATE_DIR/passwords/.$r.new" && chmod 600 "$STATE_DIR/passwords/.$r.new" \
        && mv -f "$STATE_DIR/passwords/.$r.new" "$STATE_DIR/passwords/$r"; } \
      || die "every login signs in with its new password, but saving it to $STATE_DIR/passwords failed: the journal $pend is kept; fix the folder and rerun with --rekey-missing-logins"
  done
  for r in "${roles[@]}"; do
    cmp -s "$pend/pw-$r" "$STATE_DIR/passwords/$r" \
      || die "the saved password of $r does not read back as written: the journal $pend is kept; rerun with --rekey-missing-logins"
  done
  rekey_retire_journal "$pend"
  info "${#roles[@]} login(s) re-keyed: each signed in with its new password; saved in $STATE_DIR/passwords (read back), journal removed"
}

# --- First sign-in: the setup key ---------------------------------------------------
# mint_setup_key <svc> <port> <out.json>: POSTs the bootstrap token to
# relay-control's setup-key endpoint through a port-forward on a local port
# kubectl picks itself (":<port>"). The token goes only to the port named on our
# own kubectl's "Forwarding from 127.0.0.1:<n>" line: kubectl bound that port,
# so nothing else listens there (a fixed port such as 18787 could already be
# another program's). The token is read into a private header file, never
# argv. Prints the HTTP code ("" when no request was sent).
mint_setup_key() {
  local svc="$1" port="$2" out="$3" hdr="$WORK/setup-key.hdr" pfo="$WORK/port-forward.out" pf lp="" code="" _
  ( umask 077; { printf 'Authorization: Bearer '; k get secret agent-relay-secrets -o jsonpath='{.data.selfhost-bootstrap-token}' 2>/dev/null | base64 -d 2>/dev/null; printf '\n'; } >"$hdr" ) || true
  if [[ "$(wc -c <"$hdr" | tr -d ' ')" -le 23 ]]; then rm -f "$hdr"; return 0; fi
  : >"$pfo"
  k port-forward --address 127.0.0.1 "svc/$svc" ":$port" >"$pfo" 2>&1 &
  pf=$!
  for _ in $(seq 1 "${PF_WAIT_LOOPS:-40}"); do
    if [[ "$(cat "$pfo")" =~ Forwarding\ from\ 127\.0\.0\.1:([0-9]+)\ -\> ]]; then lp="${BASH_REMATCH[1]}"; break; fi
    kill -0 "$pf" 2>/dev/null || break
    sleep 0.5
  done
  if [[ -n "$lp" ]] && kill -0 "$pf" 2>/dev/null; then
    local ready=0
    for _ in $(seq 1 20); do
      curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$lp/" 2>/dev/null && { ready=1; break; }
      kill -0 "$pf" 2>/dev/null || break
      sleep 1
    done
    # No readiness answer: no POST; the outer retry starts a new forward.
    if [[ "$ready" == 1 ]] && kill -0 "$pf" 2>/dev/null; then
      code="$(curl -sS --max-time 15 -o "$out" -w '%{http_code}' -X POST -H "@$hdr" "http://127.0.0.1:$lp/api/v1/installation/setup-key" 2>/dev/null || true)"
    fi
  fi
  rm -f "$hdr"
  pkill -P "$pf" 2>/dev/null || true
  kill "$pf" 2>/dev/null || true
  wait "$pf" 2>/dev/null || true
  printf '%s' "$code"
}
# ---------------------------------------------------------------------------
if [[ "${CONFIGURE_RDS_LIB_ONLY:-0}" == 1 ]]; then
  k() { kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" "$@"; }
  return 0 2>/dev/null || exit 0
fi


: "${RDS_HOST:?set RDS_HOST to the RDS endpoint hostname}"
[[ "$RDS_HOST" =~ ^[A-Za-z0-9.-]+$ ]] || die "RDS_HOST must be a hostname"
if [[ -z "${AWS_REGION:-}" ]]; then
  AWS_REGION="$(sed -nE 's/.*\.([a-z]{2}(-gov)?-[a-z]+-[0-9])\.rds\.amazonaws\.com$/\1/p' <<<"$RDS_HOST")"
  [[ -n "$AWS_REGION" ]] || die "could not read the region from RDS_HOST; set AWS_REGION"
fi
export AWS_REGION RDS_HOST
NAMESPACE="${NAMESPACE:-agent-relay}"; RELEASE="${RELEASE:-agent-relay}"
export NAMESPACE RELEASE
VALUES="${VALUES:-values.yaml}"
[[ "$CHECK_ONLY" == 1 || -f "$VALUES" ]] || die "values file $VALUES not found; run from the folder that holds it or set VALUES=<path>"
STATE_DIR="${STATE_DIR:-$HOME/.agent-relay-install}"; export STATE_DIR
mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
if [[ -z "${KUBE_CONTEXT:-}" ]]; then KUBE_CONTEXT="$(kubectl config current-context 2>/dev/null || true)"; fi
[[ -n "$KUBE_CONTEXT" ]] || die "no kubectl context; connect to the cluster VPN and set up kubeconfig first"
export KUBE_CONTEXT
k() { kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" "$@"; }

# rds-setup.sh: pinned and verified, or this checkout's own. Sets RDS_SETUP and
# PSQL_IMAGE (the pinned psql image its Jobs use; every Job here uses it too).
fetch_rds_setup() {
  mkdir -p "$WORK/selfhost"
  if [[ "$CHECKOUT" == 1 ]]; then
    cp "$SCRIPT_DIR/rds-setup.sh" "$SCRIPT_DIR/rds-session-erase-search.sql" "$WORK/selfhost/"
  else
    curl -fsSL "$RAW/$RDS_SETUP_COMMIT/scripts/selfhost/rds-setup.sh" -o "$WORK/selfhost/rds-setup.sh" || die "could not download rds-setup.sh"
    [[ "$(sha256 "$WORK/selfhost/rds-setup.sh")" == "$RDS_SETUP_SHA256" ]] || die "rds-setup.sh checksum mismatch; not running it"
    curl -fsSL "$RAW/$RDS_SETUP_COMMIT/$ERASE_SQL_PATH" -o "$WORK/selfhost/rds-session-erase-search.sql" || die "could not download $ERASE_SQL_PATH"
  fi
  chmod 700 "$WORK/selfhost/rds-setup.sh"
  RDS_SETUP="$WORK/selfhost/rds-setup.sh"
  PSQL_IMAGE="$(sed -nE 's/^PSQL_IMAGE="\$\{PSQL_IMAGE:-(.*)\}"$/\1/p' "$RDS_SETUP" | head -n1)"
  [[ "$PSQL_IMAGE" == *@sha256:* ]] || die "could not read the pinned psql image from rds-setup.sh"
}
# load_master_login: the master login from RDS_ADMIN_SECRET_ARN into $WORK/admin.json (0600).
load_master_login() {
  aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$RDS_ADMIN_SECRET_ARN" \
    --query SecretString --output text >"$WORK/admin.json" || { rm -f "$WORK/admin.json"; die "could not read the master login from $RDS_ADMIN_SECRET_ARN"; }
  jq -e 'type == "object" and (.username | type == "string" and length > 0) and (.password | type == "string" and length > 0)' \
    "$WORK/admin.json" >/dev/null || { rm -f "$WORK/admin.json"; die "the master login secret needs non-empty username and password strings"; }
}
# ensure_rds_ca: the rds-ca ConfigMap the Jobs verify RDS against (kept when present).
ensure_rds_ca() {
  k get configmap rds-ca >/dev/null 2>&1 && return 0
  curl -fsS -o "$WORK/rds-ca.pem" "https://truststore.pki.rds.amazonaws.com/$AWS_REGION/$AWS_REGION-bundle.pem" \
    || die "could not download the RDS CA bundle for $AWS_REGION"
  k create configmap rds-ca --from-file=ca.crt="$WORK/rds-ca.pem" >/dev/null || die "could not create the rds-ca ConfigMap"
}
# database_check: the read-only check as the master (a Job). Prints each line and
# the decision; sets DB_CHECK (the lines) and DB_DECISION.
database_check() {
  local out ok=0
  ensure_rds_ca
  master_secret_create || die "could not create the master login's short-lived Secret $MASTER_JOB_SECRET"
  if master_job agent-relay-db-check "$(dbcheck_job_sh)" "-c default_transaction_read_only=on"; then ok=1; fi
  out="$(job_log agent-relay-db-check 50)"
  k delete job agent-relay-db-check --ignore-not-found >/dev/null 2>&1 || true
  master_secret_delete
  DB_CHECK="$(grep -E '^(SERVER|DB|CHECK_ERROR|DONE)' <<<"$out" || true)"
  if [[ "$ok" != 1 ]] || ! grep -qx DONE <<<"$DB_CHECK"; then
    DB_CHECK="$(grep -E '^(SERVER|DB|CHECK_ERROR)' <<<"$DB_CHECK" || true)"$'\n'"DB all ERROR the check Job did not complete"
    [[ -n "$out" ]] && printf '%s\n' "$out" | tail -n 5 | sed 's/^/      /'
  fi
  printf '%s\n' "$DB_CHECK" | grep -v '^DONE$' | sed '/^$/d; s/^/    /'
  DB_DECISION="$(db_decision <<<"$DB_CHECK")"
  info "decision: $DB_DECISION"
}

if [[ "$CHECK_ONLY" == 1 ]]; then
  WORK="$(mktemp -d)"; trap 'scrub_local_credentials; master_secret_delete; rm -rf "$WORK"' EXIT
  log "Database check (read-only; --check-databases)"
  info "kube context: $KUBE_CONTEXT, namespace $NAMESPACE, RDS host $RDS_HOST"
  ns_err="$(kubectl --context "$KUBE_CONTEXT" get namespace "$NAMESPACE" -o name 2>&1)" \
    || die "namespace $NAMESPACE is not reachable with context $KUBE_CONTEXT ($(head -c 160 <<<"$ns_err")); the check runs a Job there"
  fetch_rds_setup
  if [[ -n "${RDS_ADMIN_SECRET_ARN:-}" ]]; then
    load_master_login
  else
    user="${RDS_ADMIN_USER:-postgres}"
    if [[ -z "${RDS_ADMIN_PASSWORD:-}" ]]; then read -r -s -p "    Password for RDS user $user: " RDS_ADMIN_PASSWORD; echo; fi
    [[ -n "$RDS_ADMIN_PASSWORD" ]] || die "empty password"
    # The password goes through a private file, never argv; used only for this check.
    printf '%s' "$RDS_ADMIN_PASSWORD" >"$WORK/admin.pw"; unset RDS_ADMIN_PASSWORD
    jq -n --arg u "$user" --rawfile p "$WORK/admin.pw" '{username:$u,password:$p}' >"$WORK/admin.json"; rm -f "$WORK/admin.pw"
  fi
  database_check
  rm -f "$WORK/admin.json"
  case "$DB_DECISION" in
    "in place OK"*) exit 0 ;;
    UNKNOWN*) exit 1 ;;
    *) exit 2 ;;
  esac
fi

# The chart. The published OCI chart is pulled once, at the release's chart version,
# into a private folder, and installed from there: it already contains every
# subchart, so nothing is built and no checkout is needed. A chart directory must
# be the release's own (its tag checked out).
CHART_DIR="" CHART_PULLED=0
if [[ "${HELM_CHART:-}" == oci://* ]]; then
  [[ "$CHECKOUT" == 0 ]] || die "RELEASE_VERSION=checkout installs this checkout's chart directory; set HELM_CHART=<infra>/charts/agent-relay, not an OCI chart"
  command -v helm >/dev/null || die "helm is not installed"
  [[ "${HELM_CHART#oci://}" != *[:@]* ]] || die "set HELM_CHART without a tag or digest ($HELM_CHART); RELEASE_VERSION picks the chart version"
  MANIFEST_URL="https://github.com/AgentWorkforce/infra/releases/download/agent-relay-$RELEASE_VERSION/release-manifest.json"
  want="$(curl -fsSL "$MANIFEST_URL" | jq -r '.chart.version // empty')" || want=""
  [[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not read the chart version of release $RELEASE_VERSION from $MANIFEST_URL"
  if [[ -n "${HELM_CHART_VERSION:-}" && "$HELM_CHART_VERSION" != "$want" ]]; then
    die "HELM_CHART_VERSION is $HELM_CHART_VERSION but release $RELEASE_VERSION ships chart $want; unset HELM_CHART_VERSION or set RELEASE_VERSION to the release you install"
  fi
  CHART_DIR="$(mktemp -d)"; trap 'rm -rf "$CHART_DIR"' EXIT
  helm pull "$HELM_CHART" --version "$want" --untar --untardir "$CHART_DIR" >/dev/null \
    || die "helm pull $HELM_CHART --version $want failed"
  HELM_CHART="$CHART_DIR/${HELM_CHART##*/}"
  have="$(sed -nE 's/^version: *//p' "$HELM_CHART/Chart.yaml" 2>/dev/null | head -n1)"
  [[ "$have" == "$want" ]] || die "pulled chart is version ${have:-unknown}, expected $want"
  CHART_PULLED=1
  info "chart: ${HELM_CHART##*/} $want (release $RELEASE_VERSION), pulled from the OCI registry"
elif [[ "$CHECKOUT" == 0 && -n "${HELM_CHART:-}" && -f "${HELM_CHART}/Chart.yaml" ]]; then
  want="$(curl -fsSL "$RAW/agent-relay-$RELEASE_VERSION/charts/agent-relay/Chart.yaml" | sed -nE 's/^version: *//p' | head -n1)"
  have="$(sed -nE 's/^version: *//p' "$HELM_CHART/Chart.yaml" | head -n1)"
  [[ "$want" == "$have" ]] || die "chart $HELM_CHART is $have but release $RELEASE_VERSION is $want: install from oci://ghcr.io/agentworkforce/charts/agent-relay, or in your infra clone run  git fetch --tags && git checkout agent-relay-$RELEASE_VERSION"
fi
# Extra values files, checked now so a typo stops before anything changes. A path
# that doesn't exist is looked up in the chart (values-eks.yaml, or the checkout
# path charts/agent-relay/values-eks.yaml).
extra=()
for f in ${HELM_EXTRA_VALUES:-}; do
  if [[ -f "$f" ]]; then extra+=(-f "$f")
  elif [[ -n "${HELM_CHART:-}" && -f "$HELM_CHART/${f#charts/agent-relay/}" ]]; then extra+=(-f "$HELM_CHART/${f#charts/agent-relay/}")
  else die "values file $f not found (here or in the chart)"; fi
done
# Release pins: the values copied from examples/aws pin older image digests; mixing
# them with this release's chart breaks the install. Update them in place (backup kept).
cp "$VALUES" "$VALUES.bak-$(date +%Y%m%d%H%M%S)"
if [[ "$CHECKOUT" == 0 ]]; then
PINS_URL="$RAW/agent-relay-$RELEASE_VERSION/releases/agent-relay-$RELEASE_VERSION/pins.json"
PINS_JSON="$(curl -fsSL "$PINS_URL")" || die "could not download the release pins for $RELEASE_VERSION"
PINS_JSON="$PINS_JSON" python3 - "$VALUES" <<'PYPIN'
import json, os, re, sys
path = sys.argv[1]
pins = json.loads(os.environ["PINS_JSON"])["pins"]
lines = open(path).read().split("\n")
changed = 0
for pin in pins.values():
    repo, digest = pin["repository"], pin["digest"]
    for i, line in enumerate(lines):
        if re.search(r"repository:\s*" + re.escape(repo) + r"\b", line):
            for j in range(i, min(i + 3, len(lines))):
                m = re.search(r"sha256:[0-9a-f]{64}", lines[j])
                if m:
                    if m.group(0) != digest:
                        lines[j] = lines[j].replace(m.group(0), digest); changed += 1
                    break
open(path, "w").write("\n".join(lines))
print(f"    release pins applied: {changed} digest(s) updated")
PYPIN
fi
SERVICES_IMAGE="$(sed -nE 's/.*services-image:.*repository: *([^ ,}]+).*digest: *"?(sha256:[0-9a-f]{64}).*/\1@\2/p' "$VALUES" | head -n1)"
[[ "$SERVICES_IMAGE" == *@sha256:* ]] || die "could not find the services-image repository and digest in $VALUES"
export SERVICES_IMAGE

log "Settings"
info "kube context : $KUBE_CONTEXT"
info "namespace    : $NAMESPACE (release $RELEASE)"
info "RDS host     : $RDS_HOST ($AWS_REGION)"
info "release      : $RELEASE_VERSION"
info "values file  : $VALUES"
info "services img : $SERVICES_IMAGE"
info "state dir    : $STATE_DIR"
ADMIN_EMAIL_IN_VALUES="$(sed -nE 's/^[[:space:]]+adminEmail:[[:space:]]*"?([^"#[:space:]]+)"?.*/\1/p' "$VALUES" | head -n1)"
ADMIN_EMAIL="${ADMIN_EMAIL:-$ADMIN_EMAIL_IN_VALUES}"
info "first admin  : ${ADMIN_EMAIL:-<not set>}"
case "$ADMIN_EMAIL" in
  ""|*@example.com|*"<"*)
    printf '\n    WARNING: the first admin (relay-control.bootstrap.adminEmail) is "%s".\n' "${ADMIN_EMAIL:-unset}"
    printf '    That address becomes the owner. Set ADMIN_EMAIL=<real address> (or fix it in %s) and rerun.\n' "$VALUES"
    read -r -p "    Continue anyway? [y/N] " ok; [[ "$ok" == y || "$ok" == Y ]] || die "set ADMIN_EMAIL first";;
esac
WORK="$(mktemp -d)"
# Retry cleanup of any short-lived Secret this run still owns.
trap 'rekey_exit_cleanup' EXIT
# One run per STATE_DIR, from before the first change to the end (released on
# EXIT): the backup, a --reset-databases drop, the saved-login check, any re-key
# and the Secret writes never interleave with another run's.
rekey_lock_acquire

# The install diagnostic (scripts/support/diagnose-install.py): the copy next to
# this script (a release checkout), else the release's own, else the old pin.
# Its --only sections need a release that has them; older copies skip those steps.
DIAG="$WORK/diagnose-install.py"
if [[ -f "$SCRIPT_DIR/../support/diagnose-install.py" ]]; then
  cp "$SCRIPT_DIR/../support/diagnose-install.py" "$DIAG"
elif ! curl -fsSL "$RAW/agent-relay-$RELEASE_VERSION/scripts/support/diagnose-install.py" -o "$DIAG" 2>/dev/null; then
  if ! { curl -fsSL "$DIAG_URL" -o "$DIAG" && [[ "$(sha256 "$DIAG")" == "$DIAG_SHA256" ]]; }; then rm -f "$DIAG"; fi
fi
DIAG_SECTIONS=0
if [[ -s "$DIAG" ]] && python3 "$DIAG" --help 2>/dev/null | grep -q -- '--only'; then DIAG_SECTIONS=1; fi
# One bearer token for every kubectl/helm call. With an exec credential plugin
# (aws eks get-token behind a slow credential_process) each kubectl call runs the
# plugin: ~14s a call against 0.2s with a token. The diagnostic runs the plugin
# once and writes a kubeconfig holding the token to $WORK (mode 0600, removed at
# exit, never printed, never exported); it is refreshed before it expires. No exec
# plugin, an older diagnostic, or NO_TOKEN_CACHE=1: kubectl keeps its own auth.
TOKEN_KC="$WORK/kubeconfig-token"
refresh_token() {
  [[ -e "$WORK/token-off" || ! -s "$DIAG" || "${NO_TOKEN_CACHE:-0}" == 1 ]] && return 0
  local due out
  due="$(cat "$WORK/token-refresh" 2>/dev/null || echo 0)"
  (( $(date +%s) < due )) && return 0
  if out="$(python3 "$DIAG" --context "$KUBE_CONTEXT" --write-token-kubeconfig "$TOKEN_KC" 2>/dev/null)" \
      && [[ "$out" =~ ^TOKEN_KUBECONFIG\ ([0-9]+)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}" >"$WORK/token-refresh"
    if [[ ! -e "$WORK/token-on" ]]; then : >"$WORK/token-on"; info "using one cached cluster token for kubectl and helm (exec credential plugin)"; fi
  else
    # No exec plugin, an older diagnostic, or the plugin failed here: kubectl's own
    # auth from now on (state in files, so a failure inside $(...) sticks too).
    : >"$WORK/token-off"
  fi
}
# KUBECONFIG is chosen per call, never exported: a fallback decided inside a
# $(...) subshell then applies to every later call as well.
with_kube_auth() {
  refresh_token
  if [[ -e "$WORK/token-on" && ! -e "$WORK/token-off" ]]; then KUBECONFIG="$TOKEN_KC" "$@"; else "$@"; fi
}
kubectl() { with_kube_auth command kubectl "$@"; }
helm() { with_kube_auth command helm "$@"; }
# Waits that can outlast one cached token (rollout status, helm test) keep
# kubectl's own auth, like rds-setup.sh: the exec plugin renews as they run.
k_long() { command kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" "$@"; }
# The diagnostic reads the context's own exec config (the EKS cluster name) and
# caches its own token, so it gets the original kubeconfig.
diag() { python3 "$DIAG" --context "$KUBE_CONTEXT" --namespace "$NAMESPACE" --release "$RELEASE" "$@"; }
refresh_token

# Before anything changes: a verified backup of the install Secrets, or proof
# that there is no install yet. No backup, no change.
log "Backing up the install Secrets (private, verified) before anything changes"
guard_backup before
BEFORE_BACKUP="$BACKUP_FILE"

if ! ns_err="$(kubectl --context "$KUBE_CONTEXT" get namespace "$NAMESPACE" -o name 2>&1)"; then
  # A fresh install: the cluster answered and the namespace isn't there yet.
  if grep -q '(NotFound)' <<<"$ns_err"; then
    kubectl --context "$KUBE_CONTEXT" create namespace "$NAMESPACE" >/dev/null || die "could not create namespace $NAMESPACE"
    info "created namespace $NAMESPACE"
  else
    die "cannot reach namespace $NAMESPACE with context $KUBE_CONTEXT (cluster VPN on?)"
  fi
fi

CREATED_ASSOCIATIONS=""
# Restarts still owed for associations created earlier (this run or a previous one,
# whose rollout restart failed): kept in STATE_DIR until they succeed.
PENDING_RESTARTS_FILE="$STATE_DIR/pending-pod-identity-restarts"
RESTART_DEPLOYMENTS="$(cat "$PENDING_RESTARTS_FILE" 2>/dev/null || true)"
# pod_identity <when>: check (and with POD_IDENTITY_ROLES create) the EKS Pod Identity
# association of every ServiceAccount the release's workloads use for S3 or OpenSearch.
pod_identity() {
  local rc=0 out
  if [[ "$DIAG_SECTIONS" != 1 ]]; then
    [[ "${POD_IDENTITY_STRICT:-0}" == 1 ]] && die "Pod Identity can't be checked ($1): this release's diagnostic has no --only, and POD_IDENTITY_STRICT=1"
    info "Pod Identity: not checked ($1): this release's diagnostic has no --only"
    return 0
  fi
  # Associations only here; the final diagnostic also simulates each role's IAM policy.
  out="$(diag --only pod-identity --no-iam-simulate ${POD_IDENTITY_ROLES:+--create-pod-identity "$POD_IDENTITY_ROLES"} 2>&1)" || rc=$?
  { grep -vE '^(CREATED|RESULT)' <<<"$out" | sed 's/^/    /'; } || true
  while read -r _ sa role deps; do
    info "created the Pod Identity association for $sa ($role)"
    CREATED_ASSOCIATIONS="$CREATED_ASSOCIATIONS $sa"
    RESTART_DEPLOYMENTS="$RESTART_DEPLOYMENTS ${deps//,/ }"
  done < <(grep '^CREATED ' <<<"$out" || true)
  case "$rc" in
    0) info "Pod Identity: every ServiceAccount that needs AWS has an association ($1)" ;;
    1) restart_created   # what was created is kept: restart its pods before stopping
       local done_note="Nothing has been changed yet."
       [[ -z "$CREATED_ASSOCIATIONS" ]] || done_note="Only Pod Identity associations have been created so far:$CREATED_ASSOCIATIONS."
       [[ "$1" == "before any change" ]] || done_note="helm has already installed the release; the run stops before the migration wait.${CREATED_ASSOCIATIONS:+ Created in this run:$CREATED_ASSOCIATIONS.}"
       die "Pod Identity associations are missing ($1). $done_note Run each 'Next:' line above (the role needs the access listed), or rerun with POD_IDENTITY_ROLES=\"<sa>=<role ARN>,...\" to create them, then rerun this script." ;;
    *) if [[ "${POD_IDENTITY_STRICT:-0}" == 1 ]]; then die "Pod Identity could not be checked ($1) and POD_IDENTITY_STRICT=1"; fi
       info "Pod Identity: could not be checked ($1); the lines above say how to check by hand. Continuing (POD_IDENTITY_STRICT=1 to stop)." ;;
  esac
}
restart_created() {
  local d failed=""
  for d in $RESTART_DEPLOYMENTS; do
    if k rollout restart "deployment/$d" >/dev/null 2>&1; then
      info "restarted $d (new Pod Identity association)"
    else
      info "could not restart $d: kubectl --context $KUBE_CONTEXT -n $NAMESPACE rollout restart deployment/$d"
      failed="$failed $d"
    fi
  done
  RESTART_DEPLOYMENTS="$failed"   # still pending: the final table fails until they restart
  if [[ -n "${failed// /}" ]]; then printf '%s\n' "$failed" >"$PENDING_RESTARTS_FILE"; else rm -f "$PENDING_RESTARTS_FILE"; fi
}

# 0. Pod Identity preflight: before anything destructive (including --reset-databases).
log "0/8 Pod Identity preflight"
pod_identity "before any change"
restart_created

# 1. Master login in Secrets Manager -----------------------------------------
if [[ -z "${RDS_ADMIN_SECRET_ARN:-}" ]]; then
  log "1/8 Storing the RDS master login in AWS Secrets Manager (agent-relay/rds-admin)"
  user="${RDS_ADMIN_USER:-postgres}"
  if [[ -z "${RDS_ADMIN_PASSWORD:-}" ]]; then
    read -r -s -p "    Password for RDS user $user: " RDS_ADMIN_PASSWORD; echo
  fi
  [[ -n "$RDS_ADMIN_PASSWORD" ]] || die "empty password"
  # Through a private file, never argv.
  printf '%s' "$RDS_ADMIN_PASSWORD" >"$WORK/admin.pw"; unset RDS_ADMIN_PASSWORD
  jq -n --arg u "$user" --rawfile p "$WORK/admin.pw" '{username:$u,password:$p}' > "$WORK/admin.json"; rm -f "$WORK/admin.pw"
  if RDS_ADMIN_SECRET_ARN="$(aws secretsmanager describe-secret --region "$AWS_REGION" --secret-id agent-relay/rds-admin --query ARN --output text 2>/dev/null)"; then
    aws secretsmanager put-secret-value --region "$AWS_REGION" --secret-id "$RDS_ADMIN_SECRET_ARN" \
      --secret-string "file://$WORK/admin.json" >/dev/null
    info "updated existing secret"
  else
    RDS_ADMIN_SECRET_ARN="$(aws secretsmanager create-secret --region "$AWS_REGION" --name agent-relay/rds-admin \
      --secret-string "file://$WORK/admin.json" --query ARN --output text)"
    info "created secret"
  fi
  rm -f "$WORK/admin.json"
else
  log "1/8 Using existing Secrets Manager secret"
fi
export RDS_ADMIN_SECRET_ARN

fetch_rds_setup
load_master_login

# Database check (read-only) ---------------------------------------------------
log "Database check: what the master login owns, and data (read-only)"
database_check
REOWN_NEEDED=0
cast_ctl_owned=$(( $(master_owned relaycontrol <<<"$DB_CHECK") + $(master_owned relaycast <<<"$DB_CHECK") ))
hoop_owned="$(master_owned hoopdb <<<"$DB_CHECK")"
[[ "$REOWN" != 1 || "$hoop_owned" == 0 ]] || die "hoopdb holds $hoop_owned object(s) owned by the master; --reown-master-objects applies only to relaycontrol and relaycast"
case "$DB_DECISION" in
  "in place OK"*) ;;
  UNKNOWN*) die "the database check could not decide (above). Nothing was changed. Rerun once the check Job can reach the database (--check-databases runs only the check)" ;;
  *)
    if [[ "$cast_ctl_owned" == 0 ]]; then
      info "relaycontrol and relaycast hold no master-owned object; hoopdb's ($hoop_owned) are the legacy administrator-owned HoopDb layout rds-setup.sh keeps"
    elif [[ "$RESET" == 1 ]]; then
      info "--reset-databases: step 2 drops these databases"
    elif [[ "$REOWN" == 1 ]]; then
      REOWN_NEEDED=1
      info "--reown-master-objects: after step 3 they become control_owner's / relaycast_owner's, in place (nothing dropped)"
    else
      die "$DB_DECISION. Nothing was changed. relay-control's and relaycast's migrations run as their dedicated owners and cannot change master-owned tables: rerun with --reown-master-objects (keeps every row), or, only if nothing is stored, --reset-databases"
    fi ;;
esac

# A reset drops all three databases: never one whose key tables hold rows
# beyond the install seed, whoever owns them.
if [[ "$RESET" == 1 ]]; then
  case "$(key_table_data <<<"$DB_CHECK")" in
    data) die "--reset-databases would drop data: key tables hold rows beyond an install seed (above). Nothing was changed.$([[ "$cast_ctl_owned" == 0 ]] || echo " --reown-master-objects keeps every row;") use a new PostgreSQL 16+ instance otherwise" ;;
    unknown) die "--reset-databases refused: some key-table row counts could not be read (above), and an unreadable table is treated as data. Nothing was changed. Rerun once every count can be read, or use a new PostgreSQL 16+ instance" ;;
  esac
fi

# 2. Optional reset ---------------------------------------------------------
if [[ "$RESET" == 1 ]]; then
  log "2/8 Resetting databases relaycontrol, relaycast and hoopdb"
  info "This DROPS those three databases on $RDS_HOST. Only do this for an install with no data."
  read -r -p "    Type RESET to continue: " answer
  [[ "$answer" == RESET ]] || die "not confirmed"
  ensure_rds_ca
  k delete job agent-relay-db-preflight agent-relay-db-reset --ignore-not-found >/dev/null
  master_secret_create || die "could not create the master login's short-lived Secret $MASTER_JOB_SECRET; nothing was dropped"
  # The checks both Jobs run first: PostgreSQL 16+ (PG_TOO_OLD, exit 3) and every
  # existing database owned by a role the master can act as (NOT_OWNER, exit 4).
  db_checks_sh() { cat <<'SH'
set -e
v=$(psql -XAtc "select current_setting('server_version_num')")
if [ "$v" -lt 160000 ]; then echo PG_TOO_OLD $((v/10000)); exit 3; fi
for db in relaycontrol relaycast hoopdb; do
  o=$(psql -XAtc "select pg_has_role(current_user, datdba, 'MEMBER') from pg_database where datname = '$db'")
  if [ "$o" = f ]; then echo NOT_OWNER $db; exit 4; fi
done
SH
  }
  db_drop_sh() { cat <<'SH'
for db in relaycontrol relaycast hoopdb; do psql -X -v ON_ERROR_STOP=1 -c "DROP DATABASE IF EXISTS $db WITH (FORCE)"; echo dropped $db; done
SH
  }
  db_job() { master_job "$1" "$2" "$3"; }
  # db_refused <job log> <what changed>: dies with the reason when the checks refused.
  db_refused() {
    if grep -q NOT_OWNER <<<"$1"; then
      die "database $(sed -n 's/.*NOT_OWNER //p' <<<"$1" | head -n1) is owned by a login the RDS master cannot act as (the dedicated hoopdb_owner layout from an earlier run of this script). Nothing was dropped$2. --reset-databases only resets an install whose databases the master owns; rerun without it (existing logins and keys are kept), or use a fresh RDS instance."
    fi
    if grep -q PG_TOO_OLD <<<"$1"; then
      die "the RDS instance runs PostgreSQL $(sed -n 's/.*PG_TOO_OLD //p' <<<"$1" | head -n1); Agent Relay needs PostgreSQL 16 or later. Nothing was dropped$2. Use a PostgreSQL 16+ RDS instance, 17 or 18 recommended (a small dedicated one is fine) and rerun with its RDS_HOST."
    fi
  }
  # Never fatal: a failed cleanup must not skip the replica restore below.
  drop_reset_secret() { master_secret_delete; }
  # stop_job <name>: deletes the Job and waits for its pods; 0 only once the delete
  # succeeded and neither the Job nor any of its pods is left.
  stop_job() {
    local left
    k delete job "$1" --ignore-not-found --cascade=foreground --wait=true --timeout=120s >/dev/null 2>&1 || return 1
    left="$(k get job "$1" --ignore-not-found -o name 2>/dev/null)" || return 1
    [[ -z "$left" ]] || return 1
    left="$(k get pods -l "job-name=$1" -o name 2>/dev/null)" || return 1
    [[ -z "$left" ]]
  }

  # Read-only preflight, before anything changes: a refused reset leaves the
  # databases and the running release exactly as they were.
  info "Checking the PostgreSQL version and database ownership (read-only) before changing anything"
  if ! db_job agent-relay-db-preflight "$(db_checks_sh)
echo PREFLIGHT_OK" "-c default_transaction_read_only=on"; then
    out="$(job_log agent-relay-db-preflight 20)"
    stop_job agent-relay-db-preflight || true   # read-only either way
    drop_reset_secret
    db_refused "$out" " and no deployment was scaled down"
    printf '%s\n' "$out"; die "the database preflight failed; nothing was dropped and no deployment was scaled down"
  fi
  k delete job agent-relay-db-preflight --ignore-not-found >/dev/null || true

  # Record each deployment's replicas so a failed reset can put them back.
  deploys="$(k get deployments -l "app.kubernetes.io/instance=$RELEASE" -o json)" \
    || { drop_reset_secret; die "could not list the release's deployments; nothing was dropped and no deployment was scaled down"; }
  REPLICAS="$(jq -r '.items[] | "\(.metadata.name) \(.spec.replicas // 1)"' <<<"$deploys")"
  # restore_replicas [print]: puts every recorded deployment back (with "print", only
  # prints the commands); 0 only when every one was restored.
  restore_replicas() {
    local name n failed=0
    while read -r name n; do
      [[ -n "$name" ]] || continue
      if [[ "${1:-}" == print ]]; then
        info "to restore $name: kubectl --context $KUBE_CONTEXT -n $NAMESPACE scale deployment/$name --replicas=$n"
      elif ! k scale "deployment/$name" --replicas="$n" >/dev/null 2>&1; then
        info "could not restore $name: kubectl --context $KUBE_CONTEXT -n $NAMESPACE scale deployment/$name --replicas=$n"
        failed=1
      fi
    done <<<"$REPLICAS"
    [[ "${1:-}" != print && "$failed" == 0 ]] || return 1
    info "restored the release's deployments to their earlier replica counts"
  }
  info "Scaling the release's deployments to 0 so nothing reconnects"
  reset_refuse() {
    drop_reset_secret
    restore_replicas || true
    die "$1; nothing was dropped"
  }
  if [[ -n "$REPLICAS" ]]; then
    k scale deployment -l "app.kubernetes.io/instance=$RELEASE" --replicas=0 >/dev/null || reset_refuse "scale-down failed"
  fi
  # Include terminating pods and Jobs. A live writer must finish before the final check.
  for attempt in $(seq 1 60); do
    scaled="$(k get deployments -l "app.kubernetes.io/instance=$RELEASE" -o json)" || reset_refuse "could not check deployment replicas"
    jq -e '(.items | type == "array") and all(.items[]; .spec.replicas == 0)' <<<"$scaled" >/dev/null || reset_refuse "a deployment is not scaled down"
    pods="$(k get pods -l "app.kubernetes.io/instance=$RELEASE" -o json)" || reset_refuse "could not check release pods"
    if jq -e '(.items | type == "array") and all(.items[]; .status.phase == "Succeeded" or .status.phase == "Failed")' <<<"$pods" >/dev/null; then break; fi
    [[ "$attempt" != 60 ]] || reset_refuse "release pods did not stop"
    sleep 2
  done
  reset_controllers_quiet || reset_refuse "release has an unfenced controller or pending work, or its controllers could not be verified"
  db_job agent-relay-db-check "$(dbcheck_job_sh)" "-c default_transaction_read_only=on" || reset_refuse "final database check failed"
  final_check="$(job_log agent-relay-db-check 50)"
  if ! grep -qx DONE <<<"$final_check" || [[ "$(db_decision <<<"$final_check")" == UNKNOWN* ]] ||
     [[ -n "$(key_table_data <<<"$final_check")" ]]; then
    reset_refuse "final database check found data or unreadable counts"
  fi
  reset_controllers_quiet || reset_refuse "release controllers changed before reset"
  if ! db_job agent-relay-db-reset "$(db_checks_sh)
$(db_drop_sh)" ""; then
    out="$(job_log agent-relay-db-reset 20)"
    # A Job that timed out may still be dropping: stop it before anything reconnects.
    if stop_job agent-relay-db-reset; then
      drop_reset_secret
      if restore_replicas; then back="the deployments were scaled back up"
      else back="some deployments are still at 0: run each 'could not restore' command above"; fi
    else
      drop_reset_secret
      restore_replicas print || true
      back="the reset Job could not be confirmed stopped, so the deployments were left at 0 (it could still drop a database the services reconnect to): delete it (kubectl --context $KUBE_CONTEXT -n $NAMESPACE delete job agent-relay-db-reset --cascade=foreground --wait), and once both 'get job agent-relay-db-reset' and 'get pods -l job-name=agent-relay-db-reset' list nothing, run each 'to restore' command above"
    fi
    db_refused "$out" "; $back"
    printf '%s\n' "$out"
    die "database reset failed; the databases listed as 'dropped' above are gone, the others were kept (unless the Job was stopped mid-drop); $back."
  fi
  job_log agent-relay-db-reset 10
  master_secret_delete
  info "Old failed Jobs from earlier attempts are removed so Helm can re-run them"
  k delete job -l "app.kubernetes.io/instance=$RELEASE" --ignore-not-found >/dev/null || true
else
  log "2/8 Keeping existing databases (pass --reset-databases to start clean)"
fi

# 3. pre ----------------------------------------------------------------------
log "3/8 Creating databases, service logins and credential files (rds-setup.sh pre)"
# An unfinished re-key means the saved passwords may not be the database's:
# never write Secrets from them.
if rekey_pending; then
  [[ "$REKEY" == 1 ]] || die "an unfinished login re-key is pending ($(rekey_dir)): the saved passwords may not be the ones the database has. Nothing was changed: rerun with --rekey-missing-logins to finish it (it reuses the same passwords)"
  rekey_logins
fi
# rds-setup.sh keeps kubectl's own auth: its Jobs can outlast one cached token.
run_pre() {
  local rc
  set +e
  NAMESPACE="$NAMESPACE" "$RDS_SETUP" pre 2>&1 | tee "$WORK/pre.log"
  rc=${PIPESTATUS[0]}
  set -e
  return "$rc"
}
# Every run clears retired journal copies an interrupted re-key left behind.
rekey_sweep_done
if ! run_pre; then
  # The dedicated logins exist, but their passwords were saved on another machine.
  missing="$(sed -n 's/.*STATE_DIR lacked saved passwords for: *\([^;]*\);.*/\1/p' "$WORK/pre.log" | tail -n1)"
  [[ -n "$missing" ]] || die "rds-setup.sh pre failed (above)"
  if [[ "$REKEY" != 1 ]]; then
    die "the dedicated logins exist but $STATE_DIR/passwords has no saved password for: $missing (the install ran from another machine). Nothing was changed. Either run this script on that machine, or copy its $STATE_DIR/passwords here (mode 0600 files), or rerun with --rekey-missing-logins: new passwords for exactly those logins, verified by signing in, then every Secret is rewritten with them"
  fi
  read -r -a missing_roles <<<"$missing"
  rekey_roles=()
  for r in "${missing_roles[@]}"; do
    if [[ "$r" == bulls96_session_erase_search ]]; then
      mkdir -p "$STATE_DIR/passwords"; chmod 700 "$STATE_DIR/passwords"
      # The pinned pre helper requires a local file even for this NOLOGIN role.
      eraser_placeholder "$STATE_DIR/passwords/$r" || die "could not prepare the unused eraser password file"
    elif [[ "$r" == "$DIGEST_NARRATIVE_ROLE" ]] && digest_narrative_login_optional; then
      mkdir -p "$STATE_DIR/passwords"; chmod 700 "$STATE_DIR/passwords"
      # NOLOGIN by default and read by no Secret: a local file satisfies pre, no re-key.
      eraser_placeholder "$STATE_DIR/passwords/$r" || die "could not prepare the unused digest narrative password file"
    else rekey_roles+=("$r"); fi
  done
  (( ${#rekey_roles[@]} == 0 )) || rekey_logins "${rekey_roles[@]}"
  run_pre || die "rds-setup.sh pre failed after the re-key (above); the new passwords are saved in $STATE_DIR/passwords"
fi
# Saved passwords another machine has since re-keyed would overwrite working
# Secrets: on the dedicated layout every one must sign in before step 4.
if [[ "$(cat "$STATE_DIR/hoopdb-layout" 2>/dev/null)" == dedicated-owner ]]; then
  info "checking that every saved dedicated-login password signs in"
  ensure_rds_ca
  verify_saved_logins >"$WORK/stale" || die "could not check the saved passwords (sign-in inconclusive or cleanup failed; above). Nothing after step 3 ran"
  stale="$(cat "$WORK/stale")"
  if [[ -n "$stale" ]]; then
    [[ "$REKEY" == 1 ]] || die "the saved passwords of these logins no longer sign in: $stale (another machine re-keyed them, or they were changed by hand). No Secret was written. Copy that machine's $STATE_DIR/passwords here, or rerun with --rekey-missing-logins to give exactly those logins new passwords"
    # shellcheck disable=SC2086
    rekey_logins $stale
    run_pre || die "rds-setup.sh pre failed after the re-key (above); the new passwords are saved in $STATE_DIR/passwords"
  fi
  info "every saved dedicated-login password signs in"
fi
if [[ "$REOWN_NEEDED" == 1 ]]; then
  log "Re-owning the master login's objects in relaycontrol and relaycast (--reown-master-objects)"
  reown_sql >"$WORK/reown.sql"
  k delete configmap agent-relay-db-reown --ignore-not-found >/dev/null 2>&1 || true
  k create configmap agent-relay-db-reown --from-file=reown.sql="$WORK/reown.sql" >/dev/null || die "could not create the re-own ConfigMap; nothing was re-owned"
  master_secret_create || die "could not create the master login's short-lived Secret $MASTER_JOB_SECRET; nothing was re-owned"
  reown_ok=0
  MASTER_JOB_SECONDS=900 master_job agent-relay-db-reown "REOWN_TARGETS='$REOWN_TARGETS'
$(reown_job_sh)" "" agent-relay-db-reown && reown_ok=1
  reown_out="$(job_log agent-relay-db-reown 50)"
  k delete job agent-relay-db-reown --ignore-not-found >/dev/null 2>&1 || true
  k delete configmap agent-relay-db-reown --ignore-not-found >/dev/null 2>&1 || true
  master_secret_delete
  grep -E '^REOWN' <<<"$reown_out" | sed 's/^/    /' || true
  [[ "$reown_ok" == 1 ]] && ! grep -q '^REOWN_FAIL' <<<"$reown_out" \
    || die "the re-own did not complete (above): a failed database's transaction was rolled back, so its objects are as they were; nothing after step 3 ran. Rerun once the cause is fixed"
  info "checking again (read-only)"
  database_check
  [[ "$DB_DECISION" != UNKNOWN* ]] \
    || die "the database check after the re-own could not decide (above), so the re-own is not proven; nothing after step 3 ran. Rerun this script with --reown-master-objects"
  [[ "$(( $(master_owned relaycontrol <<<"$DB_CHECK") + $(master_owned relaycast <<<"$DB_CHECK") ))" == 0 ]] \
    || die "after the re-own the master login still owns objects in relaycontrol or relaycast (above); nothing after step 3 ran"
  ok_line="re-owned: the master login owns no object in relaycontrol or relaycast any more"
  info "$ok_line"
fi
# With global.rdsCa.bundle the chart renders rds-ca and pins its hash, and
# refuses an rds-ca it does not own. pre (re)creates rds-ca for its own Jobs, so
# step 5 deletes that copy just before helm upgrade creates the chart's
# (running pods keep their mounted copy). Whether the values turn it on is
# decided there, from the rendered chart with every values file.
release_rds_ca() { # $@: helm template args; prints the bundle the chart would render, or nothing
  # The full render, errors shown: a values mistake stops here with the chart's message.
  local out
  out="$(helm template "$RELEASE" "$@")" || die "helm template failed with these values (see above); nothing was upgraded"
  sed -n 's/^[[:space:]]*agentworkforce.dev\/rds-ca-bundle:[[:space:]]*"\{0,1\}\([a-z0-9-]*\)"\{0,1\}.*/\1/p' <<<"$out" | head -n1
}
# Clears the way for the chart's rds-ca: deletes the copy rds-setup.sh pre made,
# keeps this release's own (unless pre rewrote its bytes), refuses another release's.
clear_rds_ca() {
  local live owner pinned actual
  live="$(k get configmap rds-ca -o json --ignore-not-found)"
  [[ -n "$live" ]] || return 0
  owner="$(jq -r '.metadata.annotations["meta.helm.sh/release-name"] // empty' <<<"$live")"
  pinned="$(jq -r '.metadata.annotations["agentworkforce.dev/rds-ca-sha256"] // empty' <<<"$live")"
  if [[ -n "$pinned" ]]; then
    [[ "$owner" == "$RELEASE" ]] || die "rds-ca in $NAMESPACE belongs to Helm release '$owner', not $RELEASE"
    actual="$(sha256 <(jq -j '.data["ca.crt"] // empty' <<<"$live"))"
    if [[ "$actual" == "$pinned" ]]; then info "rds-ca: already managed by this release; kept"; return 0; fi
  fi
  k delete configmap rds-ca >/dev/null
  info "rds-ca: removed the copy rds-setup.sh pre wrote, so helm creates the chart's (running pods keep theirs)"
}
FILES="$STATE_DIR/secret-files"
[[ -d "$FILES" ]] || die "rds-setup.sh pre wrote no credential files under $FILES"

# 4. Secrets ------------------------------------------------------------------
log "4/8 Writing the install Secrets (examples/aws/secrets 01-05)"
# Running pods keep the credentials they started with, so a run that changes a
# Secret owes the release's Deployments a restart. It is recorded before any
# Secret is written and cleared only once the restart succeeded: a run that
# stops in between (a failed helm upgrade) leaves it to the next run.
restart_target="$(printf '%s\n' "$KUBE_CONTEXT" "$NAMESPACE" "$RELEASE" | sha256_stdin)"
SECRET_RESTART_FILE="$STATE_DIR/pending-secret-restart-$restart_target"
legacy_restart="$STATE_DIR/pending-secret-restart"
# Old markers lack a cluster identity. Conservatively restart matching releases
# and leave the legacy marker for the operator to retire after migration.
legacy_owed=0
if [[ "$legacy_restart" -nt "$SECRET_RESTART_FILE.legacy-handled" ]] && grep -Fxq "release=$RELEASE namespace=$NAMESPACE" "$legacy_restart"; then
  legacy_owed=1
  printf 'legacy restart owed\n' >"$SECRET_RESTART_FILE"
fi
RESTART_OWED=$legacy_owed; [[ -s "$SECRET_RESTART_FILE" ]] && RESTART_OWED=1
[[ -z "$BEFORE_BACKUP" ]] || printf 'release=%s namespace=%s\n' "$RELEASE" "$NAMESPACE" >"$SECRET_RESTART_FILE"
# Application keys (the install guide's step 10). A key the cluster holds is
# never replaced, and never written at all: data encrypted under
# selfhost-encryption-key and SUMMARY_MASTER_KEYS is unreadable without the
# original. What the cluster holds is read from the verified backup above, not
# from a fresh read that could fail and look like "no key". A local copy is
# never deleted; one that differs from the deployed key is reported and left
# alone. A missing key is taken from the credential files, else generated.
mkdir -p "$FILES/agent-relay-secrets" "$FILES/agent-relay-ingest-edge-runtime"
generated=0 KEEP_KEYS=" "
for key in "${APP_KEYS[@]}"; do
  f="$FILES/agent-relay-secrets/$key"
  if backup_has_key "$key"; then
    KEEP_KEYS="$KEEP_KEYS$key "
    if [[ -s "$f" ]] && ! { backup_key_to "$key" "$WORK/deployed-key" && cmp -s "$WORK/deployed-key" "$f"; }; then
      info "WARNING: $f is not the deployed $key: the deployed key is kept, and that file is left as it is (not this install's key)"
    fi
    rm -f "$WORK/deployed-key"
    continue
  fi
  if [[ ! -s "$f" ]]; then
    if [[ "$key" == SUMMARY_MASTER_KEYS ]]; then printf 'k1:%s' "$(openssl rand -hex 32)" >"$f"; else openssl rand -hex 32 | tr -d '\n' >"$f"; fi
    chmod 600 "$f"; generated=$((generated + 1))
    [[ -s "$f" ]] || die "openssl rand produced no output for $key; nothing was written to the cluster"
  fi
done
info "application keys: $generated generated, $(( $(wc -w <<<"$KEEP_KEYS") )) kept from the cluster, the rest from $FILES"
# The ingest edge's introspect-secret must equal relaycontrol-introspect-secret:
# the deployed one (from the verified backup), else the credential file.
if [[ "$KEEP_KEYS" == *" relaycontrol-introspect-secret "* ]]; then
  backup_key_to relaycontrol-introspect-secret "$FILES/agent-relay-ingest-edge-runtime/introspect-secret" \
    || die "could not read relaycontrol-introspect-secret from the backup $BEFORE_BACKUP (the ingest edge's introspect-secret must equal it)"
elif [[ -s "$FILES/agent-relay-secrets/relaycontrol-introspect-secret" ]]; then
  cp "$FILES/agent-relay-secrets/relaycontrol-introspect-secret" "$FILES/agent-relay-ingest-edge-runtime/introspect-secret"
else
  die "no relaycontrol-introspect-secret (the ingest edge's introspect-secret must equal it)"
fi
chmod 600 "$FILES/agent-relay-ingest-edge-runtime/introspect-secret"
# Commit the shared application keys before copying their dependent values.
secret_dirs=("$FILES/agent-relay-secrets/")
for dir in "$FILES"/*/; do [[ "$dir" == "${secret_dirs[0]}" ]] || secret_dirs+=("$dir"); done
for dir in "${secret_dirs[@]}"; do
  secret="$(basename "$dir")"
  [[ "$secret" == session-erase-search-runtime ]] && continue   # optional feature, not mounted
  args=()
  for f in "$dir"*; do
    [[ -f "$f" ]] || continue
    # A key the cluster already holds is never written (its local copy may differ).
    [[ "$secret" == agent-relay-secrets && "$KEEP_KEYS" == *" $(basename "$f") "* ]] && continue
    args+=(--from-file="$(basename "$f")=$f")
  done
  [[ ${#args[@]} -gt 0 ]] || continue
  # An install Secret is written only against the state the backup holds: in the
  # backup, its live data must still equal it and the patch carries its
  # resourceVersion; absent from it, it is created (a conflict stops the run).
  if in_list "$secret" "${INSTALL_SECRETS[@]}"; then
    if [[ -n "$BEFORE_BACKUP" ]] && jq -e --arg n "$secret" '.items[] | select(.metadata.name == $n)' "$BEFORE_BACKUP" >/dev/null; then
      k get secret "$secret" -o json >"$WORK/live.json" || die "could not reread $secret"
      jq -e --slurpfile live "$WORK/live.json" --arg n "$secret" '.items[] | select(.metadata.name == $n) | .data == ($live[0].data // {})' "$BEFORE_BACKUP" >/dev/null || die "$secret changed after backup (another writer?); nothing of it was written. Rerun to take a fresh backup"
      rv="$(jq -er '.metadata.resourceVersion | strings | select(length > 0)' "$WORK/live.json")" || die "missing resourceVersion on $secret"
      k create secret generic "$secret" "${args[@]}" --dry-run=client -o json | jq --arg rv "$rv" '{metadata:{resourceVersion:$rv}, data}' >"$WORK/patch.json"
      k patch secret "$secret" --type merge --patch-file "$WORK/patch.json" >/dev/null || die "conditional update of $secret failed (it changed after the backup?); rerun with a fresh backup"
      rm -f "$WORK/live.json" "$WORK/patch.json"
      info "updated $secret (${#args[@]} key(s); other keys kept)"
    else
      k create secret generic "$secret" "${args[@]}" >/dev/null || die "could not create $secret (it appeared after the backup?); rerun with a fresh backup"
      info "created $secret"
    fi
  elif k get secret "$secret" >/dev/null 2>&1; then
    k create secret generic "$secret" "${args[@]}" --dry-run=client -o json | jq '{data}' > "$WORK/patch.json"
    k patch secret "$secret" --type merge --patch-file "$WORK/patch.json" >/dev/null
    rm -f "$WORK/patch.json"
    info "updated $secret (${#args[@]} key(s); other keys kept)"
  else
    k create secret generic "$secret" "${args[@]}" >/dev/null
    info "created $secret"
  fi
done
# Every application key the cluster held is still exactly what it was.
for key in $KEEP_KEYS; do
  backup_key_to "$key" "$WORK/key-before" || die "could not read $key from the backup $BEFORE_BACKUP"
  k get secret agent-relay-secrets -o jsonpath="{.data.$key}" 2>/dev/null | base64 -d >"$WORK/key-after" 2>/dev/null || true
  cmp -s "$WORK/key-before" "$WORK/key-after" \
    || die "the deployed $key is not what it was before this run: restore agent-relay-secrets from $BEFORE_BACKUP (kubectl --context $KUBE_CONTEXT replace -f $BEFORE_BACKUP) before anything else"
done
rm -f "$WORK/key-before" "$WORK/key-after"
# A second verified backup, of the Secrets as written (new keys included).
AFTER_BACKUP="" AFTER_BACKUP_FAILED=0 SECRETS_CHANGED=""
abrc=0; backup_install_secrets after-secrets || abrc=$?
if [[ "$abrc" == 0 ]]; then
  AFTER_BACKUP="$BACKUP_FILE"
  # Which Secrets this run changed: their running readers must restart.
  if [[ -n "$BEFORE_BACKUP" ]]; then
    for name in "${INSTALL_SECRETS[@]}"; do
      a="$(jq -S -c --arg n "$name" '.items[] | select(.metadata.name == $n) | .data' "$BEFORE_BACKUP" | sha256_stdin)"
      b="$(jq -S -c --arg n "$name" '.items[] | select(.metadata.name == $n) | .data' "$AFTER_BACKUP" | sha256_stdin)"
      [[ "$a" == "$b" ]] || SECRETS_CHANGED="$SECRETS_CHANGED $name"
    done
  fi
else
  AFTER_BACKUP_FAILED=1
  info "WARNING: no verified backup of the Secrets as written (above); the run ends non-zero. Take one before anything else: rerun this script, or kubectl get secret -o json into a private file"
fi
for key in "${ENCRYPTION_KEYS[@]}"; do
  if [[ "$KEEP_KEYS" != *" $key "* && -s "$FILES/agent-relay-secrets/$key" ]]; then
    info "NEW $key: data encrypted with it is lost without it. Copies: ${AFTER_BACKUP:-$FILES/agent-relay-secrets/$key} (keep one in your secret store)"
  fi
done
# Pin the CA: every caSha256/sha256 in VALUES that holds a 64-hex value takes
# the rds-ca bundle's sha256 (a chart that computes it itself has none: no-op).
CA_SHA="$(cat "$STATE_DIR/rds-ca.sha256" 2>/dev/null || true)"
if [[ "$CA_SHA" =~ ^[0-9a-f]{64}$ ]]; then
  n="$(CA_SHA="$CA_SHA" python3 - "$VALUES" <<'PYCA'
import os, re, sys
p = sys.argv[1]; sha = os.environ["CA_SHA"]
s = open(p).read()
s, n = re.subn(r'^(\s*(?:caSha256|sha256):\s*"?)[0-9a-f]{64}("?)', lambda m: m.group(1) + sha + m.group(2), s, flags=re.M)
open(p, "w").write(s); print(n)
PYCA
)"
  info "rds-ca sha256 pinned in $VALUES ($n value(s))"
fi
info "rds-ca hash, only for values without global.rdsCa.bundle (every caSha256/sha256 under rds-ca): $(cat "$STATE_DIR/rds-ca.sha256" 2>/dev/null || echo unknown)"
info "  simpler: set global.rdsCa.bundle: $AWS_REGION and drop those hashes; the chart then manages rds-ca"

# 5. helm upgrade -------------------------------------------------------------
# rds-setup.sh pre writes the HoopDb layout (which Secret holds the migration
# owner, and rdsLayout). Earlier versions passed it as an extra -f overlay plus
# --set-string flags, which a later plain helm upgrade silently dropped (the
# HoopDb migrate Job then fails with rds_profile_unproven). Write every setting
# this install needs into VALUES instead (a .bak copy is kept), so the
# documented -f files alone keep working.
LAYOUT_VALUES="$STATE_DIR/hoopdb-layout-values.yaml"
[[ -s "$LAYOUT_VALUES" ]] || die "rds-setup.sh pre did not write $LAYOUT_VALUES"
log "5/8 Helm upgrade"
layout_get() { sed -nE "s/^ *$1: *\"?([^\" #]+)\"?.*/\1/p" "$LAYOUT_VALUES" | head -n"${2:-1}" | tail -n1; }
OVERLAY_ARGS=()
if LAYOUT_SETTINGS="$(jq -n \
      --arg ms "$(layout_get existingSecret 1)" --arg mk "$(layout_get key 1)" --arg rl "$(layout_get rdsLayout)" \
      --arg bs "$(layout_get existingSecret 2)" --arg bk "$(layout_get key 2)" --arg email "$ADMIN_EMAIL" \
      --argjson rbac "$([[ "$STATUS_RBAC" == 1 ]] && echo true || echo false)" '
      [ [["sessions-pipeline","worker","migrations","hoopdb","existingSecret"], $ms],
        [["sessions-pipeline","worker","migrations","hoopdb","key"], $mk],
        [["sessions-pipeline","worker","migrations","rdsLayout"], $rl],
        [["sessions-pipeline","searchIndexer","bootstrap","existingSecret"], $bs],
        [["sessions-pipeline","searchIndexer","bootstrap","key"], $bk],
        [["relay-control","bootstrap","adminEmail"], $email],
        [["databaseGuard","statusTest","rbac","create"], $rbac] ]
      | map(select(.[1] != ""))')" \
   && LAYOUT_SETTINGS="$LAYOUT_SETTINGS" python3 - "$VALUES" <<'PYSET'
import json, os, re, sys
path = sys.argv[1]
lines = open(path).read().split("\n")
KEY = lambda k: re.compile(r"^(\s*)" + re.escape(k) + r"\s*:(\s|$)")

def scalar(v):
    if isinstance(v, bool): return "true" if v else "false"
    return json.dumps(v) if re.search(r"[:#{}\[\],&*!|>'\"%@`]|^\s|\s$", v) or v in ("", "true", "false", "null") else v

def set_path(keys, value):
    """Set keys (block-style YAML) to value; create missing keys. False if unsupported."""
    start, end, parent_indent = 0, len(lines), -1
    for depth, key in enumerate(keys):
        child_indent, found, i = None, None, start
        while i < end:
            l = lines[i]; st = l.lstrip(" ")
            if not st or st.startswith("#"): i += 1; continue
            ind = len(l) - len(st)
            if ind <= parent_indent: break
            if child_indent is None: child_indent = ind
            if ind == child_indent and KEY(key).match(l): found = i; break
            i += 1
        block_end = i if found is None else None
        if found is None:
            indent = child_indent if child_indent is not None else parent_indent + 2
            ins = start if child_indent is None else block_end
            # Insert after the parent block's last entry: before trailing blank
            # lines and before comments that belong to the next key.
            while ins > start and (not lines[ins - 1].strip() or lines[ins - 1].lstrip().startswith("#")): ins -= 1
            new = []
            for d, k in enumerate(keys[depth:]):
                pad = " " * (indent + 2 * d)
                new.append(pad + k + (": " + scalar(value) if d == len(keys) - depth - 1 else ":"))
            lines[ins:ins] = new
            return True
        rest = lines[found].split(":", 1)[1].strip()
        if depth == len(keys) - 1:
            if rest.startswith(("{", "[", "&", "*", "|", ">")): return False
            m = KEY(key).match(lines[found])
            lines[found] = m.group(1) + key + ": " + scalar(value)
            return True
        if rest and not rest.startswith("#"): return False   # flow mapping or scalar where a block is needed
        # The block of this key runs until the next line indented at or above it.
        start, parent_indent = found + 1, child_indent
        j = start
        while j < len(lines):
            l = lines[j]; st = l.lstrip(" ")
            if st and not st.startswith("#") and len(l) - len(st) <= parent_indent: break
            j += 1
        end = j
    return False

ok = all(set_path(k, v) for k, v in json.loads(os.environ["LAYOUT_SETTINGS"]))
if not ok: sys.exit(3)
open(path, "w").write("\n".join(lines))
PYSET
then
  info "wrote the HoopDb layout, first admin and status-test settings into $VALUES (backup kept):"
  info "a plain helm upgrade with your documented -f files keeps this install's settings"
else
  OVERLAY_ARGS=(-f "$LAYOUT_VALUES" --set-string "relay-control.bootstrap.adminEmail=$ADMIN_EMAIL"
    --set "databaseGuard.statusTest.rbac.create=$([[ "$STATUS_RBAC" == 1 ]] && echo true || echo false)")
  info "WARNING: could not write the layout settings into $VALUES (it uses a YAML shape this script does not edit)."
  info "Every later helm upgrade MUST end with: -f $LAYOUT_VALUES --set-string relay-control.bootstrap.adminEmail=$ADMIN_EMAIL"
  info "or the HoopDb migrate Job fails with rds_profile_unproven. Better: copy those settings into $VALUES yourself."
fi
if [[ -n "${HELM_CHART:-}" ]]; then
  command -v helm >/dev/null || die "helm is not installed"
  if [[ -d "$HELM_CHART" && "$CHART_PULLED" == 0 ]]; then
    info "refreshing chart dependencies, nested charts first (stale or missing subcharts drop workloads)"
    # Public chart repositories the nested charts depend on; added only if missing.
    known="$(helm repo list -o json 2>/dev/null | jq -r '.[].url' 2>/dev/null || true)"
    while read -r url; do
      [[ -z "$url" ]] && continue
      grep -qxF "${url%/}" <<<"$(sed 's#/$##' <<<"$known")" && continue
      name="$(sed -E 's#https?://##; s#[^A-Za-z0-9]+#-#g; s#-+$##' <<<"$url")"
      helm repo add "$name" "$url" >/dev/null && info "added chart repository $url"
    done < <(cat "$HELM_CHART"/Chart.yaml "$HELM_CHART"/../*/Chart.yaml 2>/dev/null \
             | sed -nE 's/^[[:space:]]*repository:[[:space:]]*"?(https:\/\/[^"[:space:]]+)"?.*/\1/p' | sort -u)
    while read -r dep; do
      d="$HELM_CHART/${dep#file://}"
      if [[ -f "$d/Chart.yaml" ]] && grep -q 'repository: file://' "$d/Chart.yaml"; then
        helm dependency build "$d" >/dev/null
      fi
    done < <(sed -nE 's/^[[:space:]]*repository:[[:space:]]*"?(file:\/\/[^"[:space:]]+)"?.*/\1/p' "$HELM_CHART/Chart.yaml")
    helm dependency build "$HELM_CHART" >/dev/null
  fi
  bundle="$(release_rds_ca "$HELM_CHART" -n "$NAMESPACE" ${extra[@]+"${extra[@]}"} -f "$VALUES" ${OVERLAY_ARGS[@]+"${OVERLAY_ARGS[@]}"})"
  if [[ -n "$bundle" ]]; then
    info "rds-ca: managed by the chart (global.rdsCa.bundle=$bundle)"
    clear_rds_ca
  fi
  helm_upgrade() {
    helm --kube-context "$KUBE_CONTEXT" upgrade --install "$RELEASE" "$HELM_CHART" -n "$NAMESPACE" \
      ${extra[@]+"${extra[@]}"} -f "$VALUES" ${OVERLAY_ARGS[@]+"${OVERLAY_ARGS[@]}"}
  }
  # A migrate Job keeps its name (a hash of its pod template) when only a
  # Secret changes, so Helm never runs a failed one again: one that failed on
  # the old credentials (e.g. as the master login) would stay failed. Delete
  # this release's failed Jobs (never a running or completed one) so the
  # upgrade creates them again with the Secrets just written.
  failed_jobs="$(k get jobs -l "app.kubernetes.io/instance=$RELEASE" -o json 2>/dev/null \
    | jq -r '.items[] | select(any(.status.conditions[]?; .type == "Failed" and .status == "True")) | .metadata.name' || true)"
  for j in $failed_jobs; do
    if k delete job "$j" --ignore-not-found --wait=true --timeout=120s >/dev/null 2>&1; then
      info "deleted the failed Job $j: helm runs it again with the Secrets above"
    else
      info "could not delete the failed Job $j; helm will not run it again until it is gone: kubectl --context $KUBE_CONTEXT -n $NAMESPACE delete job $j"
    fi
  done
  if ! helm_upgrade; then
    log "helm refused or failed"
    info "An AR_DB_LOGIN message above names each Secret key whose login is wrong. If it says"
    info "a pre-install/pre-upgrade hook failed, read why with:"
    info "  kubectl --context $KUBE_CONTEXT -n $NAMESPACE logs job/$RELEASE-db-guard"
    info "and, for OpenSearch (Pod Identity, security group, FGAC), the search preflight:"
    info "  kubectl --context $KUBE_CONTEXT -n $NAMESPACE logs -l app.kubernetes.io/name=search-preflight --prefix --tail=-1"
    info "  (POD_IDENTITY_ROLES=\"<sa>=<role ARN>,...\" creates missing associations before Helm, also on a fresh install)"
    die "helm upgrade did not complete; nothing after it ran"
  fi
else
  info "HELM_CHART is not set. In another terminal, run the same helm upgrade you used for the install."
  info "Next time, set HELM_CHART=oci://ghcr.io/agentworkforce/charts/agent-relay and this step runs it for you."
  info "From an infra clone, first refresh the chart dependencies, e.g.:"
  info "  scripts/selfhost/helm-deps.sh   # builds charts/sessions-pipeline then charts/agent-relay; no helm repo add"
  info "  (a release without scripts/selfhost/helm-deps.sh, such as agent-relay-2026.11.18 and earlier, needs instead:"
  info "   helm repo add cnpg https://cloudnative-pg.github.io/charts; helm repo add minio https://charts.min.io/"
  info "   helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts"
  info "   helm dependency build charts/sessions-pipeline && helm dependency build charts/agent-relay)"
  info "  helm upgrade $RELEASE <chart> -n $NAMESPACE <your -f files> -f $VALUES ${OVERLAY_ARGS[*]}"
  info "If your values set global.rdsCa.bundle and the install stops on rds-ca, run the"
  info "kubectl delete configmap rds-ca it prints, then helm upgrade again (the chart creates its own)."
  read -r -p "    Press Enter once helm upgrade has finished... " _
fi

# Running pods keep the credentials they started with: restart the release's
# Deployments when this run changed a Secret they read (an existing install).
if [[ -n "$BEFORE_BACKUP" && -z "${SECRETS_CHANGED// /}" && "$RESTART_OWED" == 0 && "$AFTER_BACKUP_FAILED" == 0 ]]; then
  rm -f "$SECRET_RESTART_FILE"   # nothing changed and nothing was owed
fi
if [[ -s "$SECRET_RESTART_FILE" && ( -n "${SECRETS_CHANGED// /}" || "$RESTART_OWED" == 1 || "$AFTER_BACKUP_FAILED" == 1 ) ]]; then
  if k rollout restart deployment -l "app.kubernetes.io/instance=$RELEASE" >/dev/null 2>&1; then
    [[ "$legacy_owed" == 0 ]] || touch "$SECRET_RESTART_FILE.legacy-handled"
    rm -f "$SECRET_RESTART_FILE"
    why="${SECRETS_CHANGED:+this run changed Secret(s)$SECRETS_CHANGED}"
    [[ "$RESTART_OWED" == 0 ]] || why="${why:+$why; }an earlier run changed Secrets and stopped before restarting them"
    info "restarted the release's Deployments: ${why:-the Secrets could not be compared}"
  else
    info "could not restart the release's Deployments after changing Secret(s)$SECRETS_CHANGED: kubectl --context $KUBE_CONTEXT -n $NAMESPACE rollout restart deployment -l app.kubernetes.io/instance=$RELEASE"
  fi
fi

# A fresh install had no workloads to check before helm (automatic or manual
# helm path): check them now, creating any POD_IDENTITY_ROLES names.
pod_identity "after helm"
restart_created

# 6. Wait for the HoopDb migration -------------------------------------------
log "6/8 Waiting for the HoopDb migration Job"
MIGRATION_JOB=""
for _ in $(seq 1 60); do
  MIGRATION_JOB="$(k get jobs -l "app.kubernetes.io/instance=$RELEASE" -o json \
    | jq -r '[.items[] | select(.metadata.name | test("worker-migrate"))] | sort_by(.metadata.creationTimestamp) | last | .metadata.name // empty')"
  [[ -n "$MIGRATION_JOB" ]] && break
  sleep 5
done
[[ -n "$MIGRATION_JOB" ]] || die "no worker-migrate Job appeared for release $RELEASE"
info "job: $MIGRATION_JOB"
if ! wait_job "$MIGRATION_JOB" 1200; then
  k logs "job/$MIGRATION_JOB" --tail=30 2>/dev/null | grep -v -i -E 'password|postgres(ql)?://' || true
  die "HoopDb migration Job $MIGRATION_JOB did not complete; the diagnostic below explains why: python3 diagnose-install.py --scope cluster"
fi
info "migration complete"

# 7. post + restart ------------------------------------------------------------
log "7/8 Activating read API, ingest and search logins (rds-setup.sh post)"
NAMESPACE="$NAMESPACE" RELEASE="$RELEASE" MIGRATION_JOB="$MIGRATION_JOB" "$RDS_SETUP" post
for d in read-api ingest-edge search-indexer; do
  k rollout restart "deployment/$RELEASE-$d" >/dev/null 2>&1 && info "restarted $RELEASE-$d" || info "no deployment $RELEASE-$d (skipped)"
done
# The search bootstrap Job ran before post activated its login, so it may have
# failed; delete it and let helm recreate it (the install guide's step 13).
failed_boot="$(k get jobs -o json | jq -r '.items[] | select(.metadata.name | test("search-indexer-bootstrap")) | select((.status.succeeded // 0) == 0) | .metadata.name')"
if [[ -n "$failed_boot" && -n "${HELM_CHART:-}" ]]; then
  for j in $failed_boot; do
    # Keep its reason before the Job (and its Pod) is gone: the guard's one line
    # in the termination message, else the log's last lines.
    why="$(k get pods -l "job-name=$j" -o jsonpath='{range .items[*]}{.status.containerStatuses[*].state.terminated.message}{end}' 2>/dev/null | head -n1)"
    [[ -n "$why" ]] || why="$(k logs "job/$j" --tail=3 2>/dev/null | grep -v -i -E 'password|postgres(ql)?://' | tail -n1 || true)"
    [[ -n "$why" ]] && info "$j: ${why:0:300}"
    k delete job "$j" >/dev/null && info "deleted $j to rerun it"
  done
  helm_upgrade >/dev/null || die "helm upgrade (search bootstrap rerun) failed"
  boot="$(k get jobs -o name | grep search-indexer-bootstrap | head -n1)"
  state=""
  if [[ -n "$boot" ]]; then
    if wait_job "$boot" 600; then state=Complete; else state="$(k get "$boot" -o jsonpath='{.status.failed}' 2>/dev/null | grep -q . && echo Failed || echo "still running")"; fi
  fi
  if [[ "$state" == Complete ]]; then
    info "search bootstrap completed"
  else
    info "search bootstrap did not complete (${state:-still running}); its last lines:"
    k logs "$boot" --tail=8 2>/dev/null | grep -v -i -E 'password|postgres(ql)?://' | cut -c1-240 | sed 's/^/      /' || true
  fi
elif [[ -n "$failed_boot" ]]; then
  info "delete the search-indexer-bootstrap Job and run your helm upgrade again so it reruns"
fi

# 8. Diagnostic -----------------------------------------------------------------
log "8/8 Install status (helm test)"
# Crash-looping Deployments never finish rolling out; helm test says why.
k_long rollout status deployment -l "app.kubernetes.io/instance=$RELEASE" --timeout=300s >/dev/null 2>&1 || true
STATUS_VERDICT=""
# Its exit status is part of the verdict: a failed test Pod (the search preflight's
# reader or indexer check) fails the run even when the status table says HEALTHY.
HELM_TEST_RC=0
command helm --kube-context "$KUBE_CONTEXT" test "$RELEASE" -n "$NAMESPACE" --logs --timeout 5m >"$WORK/status.txt" 2>&1 || HELM_TEST_RC=$?
sed -n '/^Agent Relay install status/,/^\(HEALTHY\|UNHEALTHY\)/p' "$WORK/status.txt"
STATUS_VERDICT="$(grep -oE '^(HEALTHY|UNHEALTHY)' "$WORK/status.txt" | tail -n1 || true)"
[[ -n "$STATUS_VERDICT" ]] || { info "helm test printed no status table:"; tail -n 5 "$WORK/status.txt" | sed 's/^/      /'; }
# The sessions-pipeline search preflight's test Pods (searchPreflight.helmTest):
# one line per OpenSearch problem, with its fix.
grep -E '^(FAIL|WARN|RESULT) (indexer|reader)' "$WORK/status.txt" >"$WORK/preflight.txt" || true
sed 's/^/    search preflight: /' "$WORK/preflight.txt"
# The full diagnostic, after the rollouts: migrations, Secrets, database logins
# and CA, Pod Identity, the search bootstrap and a signed OpenSearch request
# from inside the cluster, S3, and every Deployment. Its JSON feeds the table.
DIAG_RC=""
if command -v python3 >/dev/null && [[ -s "$DIAG" ]]; then
  log "Install diagnostic (Pod Identity, search, workloads)"
  DIAG_RC=0
  diag --scope all --values "$VALUES" --output "$WORK/diagnostic.json" >"$WORK/diagnostic.txt" 2>&1 || DIAG_RC=$?
  { sed -n '/^Likely problems/,$p' "$WORK/diagnostic.txt" | grep -v '^Report written' | sed 's/^/    /'; } || true
else
  info "support diagnostic skipped (python3 or download unavailable)"
fi

# First sign-in ----------------------------------------------------------------
log "First sign-in"
DASHBOARD="$(sed -nE 's/^[[:space:]]+dashboardUrl:[[:space:]]*"?([^"#[:space:]]+)"?.*/\1/p' "$VALUES" | head -n1)"
# Short-form values have no dashboardUrl line: site.domain derives it.
if [[ -z "$DASHBOARD" ]]; then
  SITE_DOMAIN="$(sed -nE 's/^[[:space:]]+domain:[[:space:]]*"?([^"#[:space:]]+)"?.*/\1/p' "$VALUES" | head -n1)"
  [[ -z "$SITE_DOMAIN" ]] || DASHBOARD="https://$SITE_DOMAIN/"
fi
SVC="$(k get svc -l app.kubernetes.io/name=relay-control -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
PORT="$(k get svc "$SVC" -o jsonpath='{.spec.ports[?(@.name=="http")].port}' 2>/dev/null || true)"
MINTED="" code=""
# relay-control may still be rolling out: wait for the rollout, then retry the
# port-forward and the request until the API answers. The local port is one
# kubectl picks and binds itself (never a fixed one another program could hold),
# and the token goes only there, from a private header file.
HAVE_TOKEN="$(k get secret agent-relay-secrets -o jsonpath='{.data.selfhost-bootstrap-token}' 2>/dev/null | wc -c | tr -d ' ' || true)"
if [[ -n "$SVC" && -n "$PORT" && "${HAVE_TOKEN:-0}" -gt 0 ]]; then
  k_long rollout status "deployment/$SVC" --timeout=600s >/dev/null 2>&1 || info "relay-control is not rolled out yet; trying anyway"
  for attempt in 1 2 3 4 5 6; do
    code="$(mint_setup_key "$SVC" "$PORT" "$WORK/setup-key.json")"
    [[ "$code" == 201 || "$code" == 409 ]] && break
    info "relay-control did not answer yet (attempt $attempt/6, HTTP ${code:-none}); retrying in 15s"
    sleep 15
  done
  if [[ "$code" == 201 ]]; then MINTED="$(jq -r .setupKey "$WORK/setup-key.json")"; EXP="$(jq -r .expiresAt "$WORK/setup-key.json")"
  elif [[ "$code" == 409 ]]; then info "the first admin has already signed in; use your password (or Okta)"; fi
  rm -f "$WORK/setup-key.json"
fi
if [[ -n "$MINTED" ]]; then
  info "1. Open ${DASHBOARD:-<your dashboard URL>}login"
  info "2. Choose \"First-time setup: enter setup key\" and sign in as ${ADMIN_EMAIL:-the bootstrap admin}"
  info "   Setup key (single use, expires $EXP):"
  info "     $MINTED"
  info "3. Set a password (12+ characters). Then add people from Settings (temporary passwords) or Okta."
  info "Desktop app: click Sign in; the browser opens ${DASHBOARD:-the site}; sign in there and it returns to the app."
  info "On WSL without a browser, the app shows a URL and code to approve from any device."
elif [[ "$code" != 409 ]]; then
  info "Could not mint a setup key automatically. Read the configured one with:"
  info "  kubectl -n $NAMESPACE get secret agent-relay-secrets -o jsonpath='{.data.selfhost-setup-key}' | base64 -d"
fi

# Verdict --------------------------------------------------------------------
# One table by area, from the diagnostic's report and helm test. Exit 0 only when
# every row is PASS: never a clean result unless the checks ran and passed.
log "Result"
FINAL_RC=0
STATUS_VERDICT="$STATUS_VERDICT" HELM_TEST_RC="$HELM_TEST_RC" PREFLIGHT_LINES="$WORK/preflight.txt" \
  DIAG_RC="${DIAG_RC:-none}" PENDING_RESTARTS="$RESTART_DEPLOYMENTS" python3 - "$WORK/diagnostic.json" <<'PYTABLE' || FINAL_RC=$?
import json, os, sys
AREAS = [('migrations', ('jobs.',)), ('Secrets', ('credential',)),
         ('database logins + CA', ('database', 'cast.', 'control.', 'hoop.')),
         ('Pod Identity', ('podidentity',)), ('S3', ('ingest.',)), ('search bootstrap', ('search.bootstrap',)),
         ('OpenSearch auth', ('search.opensearch',)), ('workloads', ('deployments.', 'pods.', 'persistentvolumeclaims.')),
         ('values', ('values.',)), ('cluster', ('cluster',))]
try:
    checks = json.load(open(sys.argv[1])).get('checks', [])
except (OSError, ValueError):
    checks = []

def benign(c):
    """Known-benign UNKNOWNs on a healthy fresh install: nothing ingested yet, and an
    installer identity that may not call iam:SimulatePrincipalPolicy (the association
    itself was read). Any other cause (an unreadable association or role, a timeout)
    stays UNKNOWN."""
    return c['status'] == 'UNKNOWN' and (
        (c['check'] == 'ingest.pointers' and 'No sessions ingested yet' in c.get('detail', ''))
        or (c['check'].startswith('podidentity.') and c.get('detail', '').endswith(': not simulated (aws-access-denied).')))
noted = []
for c in checks:
    if benign(c):
        noted.append(c)
        c['status'], c['detail'] = 'PASS', c['detail'] + ' (expected; not a failure)'
rows = []
for area, prefixes in AREAS:
    mine = [c for c in checks if c['check'].startswith(prefixes)]
    if not mine:
        continue
    status = 'FAIL' if any(c['status'] == 'FAIL' for c in mine) else 'UNKNOWN' if any(c['status'] == 'UNKNOWN' for c in mine) else 'PASS'
    bad = [c for c in mine if c['status'] == status and status != 'PASS']
    detail = '; '.join((c.get('resource') + ': ' if c.get('resource') else '') + c['detail'] for c in bad[:3]) if bad else str(len(mine))+' check(s)'
    rows.append((area, status, detail[:220]))
covered = {c['check'] for _, prefixes in AREAS for c in checks if c['check'].startswith(prefixes)}
other = [c for c in checks if c['check'] not in covered]
if other:
    status = 'FAIL' if any(c['status'] == 'FAIL' for c in other) else 'UNKNOWN' if any(c['status'] == 'UNKNOWN' for c in other) else 'PASS'
    bad = [c for c in other if c['status'] == status and status != 'PASS']
    rows.append(('other checks', status, ('; '.join(c['check']+': '+c['detail'] for c in bad[:3]) if bad else str(len(other))+' check(s)')[:220]))
verdict, diag_rc = os.environ.get('STATUS_VERDICT', ''), os.environ.get('DIAG_RC', 'none')
pending = os.environ.get('PENDING_RESTARTS', '').split()
if pending:
    rows.append(('pod restarts', 'FAIL', 'not restarted after their Pod Identity association: ' + ', '.join(pending)))
helm_rc = os.environ.get('HELM_TEST_RC', '0')
status = {'HEALTHY': 'PASS', 'UNHEALTHY': 'FAIL'}.get(verdict, 'UNKNOWN')
detail = verdict or 'no status table (see above)'
if helm_rc != '0' and status != 'FAIL':
    # The status table passed but another test Pod failed (or none could run).
    status, detail = 'FAIL', (verdict + ' table, ' if verdict else '') + 'but helm test exited ' + helm_rc + ' (a test Pod failed; see above)'
rows.append(('helm test', status, detail))
# The search preflight's test Pods: any FAIL line fails the run, with its fix.
try:
    pre = [l.rstrip('\n') for l in open(os.environ.get('PREFLIGHT_LINES', '')) if l.strip()]
except OSError:
    pre = []
# searchPreflight.warnOnly: that role's Pod passed and its RESULT line says so; its
# FAIL lines are reported, not blocking.
warn_only = {l.split()[1].rstrip(':') for l in pre if l.startswith('RESULT ') and '(warnOnly: not blocking)' in l}
pre_fail = [l for l in pre if l.startswith('FAIL ') and l.split()[1] not in warn_only]
pre_reported = [l for l in pre if l.startswith('FAIL ') and l.split()[1] in warn_only]
if pre_fail:
    rows.append(('search preflight', 'FAIL', '; '.join(l.split(' | fix:')[0][5:] for l in pre_fail[:2])[:220]))
elif pre:
    warns = pre_reported + [l for l in pre if l.startswith('WARN ')]
    rows.append(('search preflight', 'PASS', (str(len(warns)) + ' warning(s): ' + warns[0][5:].split(' | fix:')[0] if warns else 'every check passed')[:220]))
if diag_rc in ('none', '3') or not checks:
    rows.append(('diagnostic', 'UNKNOWN', 'skipped or could not reach the cluster: workload checks did not run'))
elif diag_rc == '2' and all(c['status'] == 'PASS' for c in checks) and all(r[1] == 'PASS' for r in rows):
    pass  # exit 2 came only from the known-benign UNKNOWNs above
elif diag_rc not in ('0',) and all(r[1] == 'PASS' for r in rows):
    # A failed or partial diagnostic never becomes a healthy result.
    rows.append(('diagnostic', 'FAIL' if diag_rc == '1' else 'UNKNOWN', 'exited '+diag_rc+' (see its output above)'))
w = max(len(r[0]) for r in rows)
print('    %-*s  %-7s  %s' % (w, 'AREA', 'STATUS', 'DETAIL'))
for r in rows:
    print('    %-*s  %-7s  %s' % (w, r[0], r[1], r[2]))
# The known-benign UNKNOWNs counted as PASS above, said once so nobody wonders.
sims = [c for c in noted if c['check'].startswith('podidentity.')]
if sims:
    print('    noted: %d Pod Identity IAM simulation(s) not run: this login may not call iam:SimulatePrincipalPolicy '
          '(the associations themselves were read; expected, not a failure)' % len(sims))
if any(c['check'] == 'ingest.pointers' for c in noted):
    print('    noted: no sessions ingested yet, so S3 has nothing to check (expected on a new install)')
failed = [r for r in rows if r[1] != 'PASS']
if not failed:
    print('    HEALTHY: every area passed.')
    sys.exit(0)
print('    ' + ('UNHEALTHY' if any(r[1] == 'FAIL' for r in failed) else 'INCOMPLETE') + ': ' + ', '.join(r[0] for r in failed)
      + ' (details: the diagnostic and helm test output above).')
for l in pre_fail:
    print('    search preflight: ' + l)
sys.exit(1)
PYTABLE
if [[ "$AFTER_BACKUP_FAILED" == 1 ]]; then
  info "NOT DONE: there is no verified backup of the Secrets as written (step 4); take one before anything else"
  [[ "$FINAL_RC" != 0 ]] || FINAL_RC=1
fi
info "Secret backups (private; every value, the encryption keys included): ${BEFORE_BACKUP:-none (fresh install)}${AFTER_BACKUP:+, $AFTER_BACKUP}"
cp "$WORK/diagnostic.json" "$STATE_DIR/last-install-diagnostic.json" 2>/dev/null && info "report kept: $STATE_DIR/last-install-diagnostic.json"
info "Next:"
if [[ "$FINAL_RC" == 0 ]]; then
  info "  1. sign in with the setup key above; 2. create the load balancer (install guide step 14)."
else
  info "  1. fix each FAIL row (S3, OpenSearch and Pod Identity are fixed in AWS: the diagnostic above gives the exact command);"
  info "  2. rerun this script without --reset-databases: it keeps existing keys and logins, reruns helm,"
  info "     and deletes and reruns a failed search bootstrap itself (read a failed migration Job's log first);"
  info "  3. check again: python3 diagnose-install.py --scope all, and helm test $RELEASE -n $NAMESPACE --logs."
fi

log "Done. Credential files are private under $FILES; keep them, never commit or share them."
info "RDS rotates the master password if it is RDS-managed: before a later helm upgrade run rds-setup.sh refresh-admin"
exit "$FINAL_RC"
