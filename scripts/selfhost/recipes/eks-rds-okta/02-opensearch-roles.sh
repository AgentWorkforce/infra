#!/usr/bin/env bash
# 02  CHANGES OPENSEARCH SECURITY (two roles + two mappings). Only when FGAC is on.
# Creates relayhistory_indexer (write, incl. the _mget permission that releases
# before 2026.11.24 lacked) and relayhistory_reader (read-only), or, when they
# exist, ADDS the permissions the release needs to them (every other grant, the
# description and tenant permissions are kept). A role with a document or field
# filter (dls, fls, masked_fields) on these indices, or a reserved/static role, is
# refused before any write: widening it is the OpenSearch admin's call. ADDS the
# two IAM roles to their mappings (existing backend roles, and_backend_roles,
# users, hosts and description are kept), then reads everything back and fails
# unless both roles and both mappings are right.
#
# Who signs in to OpenSearch (their FGAC admin):
#   OS_AUTH=sigv4 (default)  the AWS credentials on this laptop are the FGAC master role
#   OS_AUTH=basic            the FGAC internal master user (asks for the password, hidden;
#                            OS_ADMIN_USER, default admin; or OS_ADMIN_PASSWORD_CMD prints it)
# Works without VPC access: a temporary socat pod in the cluster relays to the
# domain (alpine/socat:1.8.0.3 from Docker Hub; set RELAY_IMAGE to a mirrored
# copy if Docker Hub is blocked). The pod is deleted on exit.
#   bash 02-opensearch-roles.sh            # apply + verify
#   bash 02-opensearch-roles.sh --check    # verify only (no OpenSearch changes); exit 1 if not right
#   bash 02-opensearch-roles.sh --no-eraser [--check]
#                                          # the indexer/reader roles only: ERASER_ROLE_ARN is ignored,
#                                          # even when env.sh sets it (09-upgrade.sh runs it this way)
#
# Optional, for operator session erase in role mode (08-session-erase.sh, EKS Pod
# Identity): ERASER_ROLE_ARN=<the dedicated eraser IAM role> also creates/updates
# relayhistory_eraser (delete-by-query on relayhistory-* only: delete-by-query runs
# its own scrolled search and bulk deletes, so search is included, and scroll as a
# CLUSTER permission too: OpenSearch checks scroll at cluster level; no write,
# index creation, mapping or admin permission) and maps ONLY that role to it: a
# mapping that already names any other principal is refused, never merged. The
# role must match exactly (no extra permission, no document or field filter). The
# role covers the default relayhistory-* index prefix only. When the readback
# passes (also under --check) it records the verified mapping in
# $STATE_DIR/opensearch-eraser-mapping, a local file 08 --stage bytes reads.
# It never creates the IAM role itself.
source "$(dirname "$0")/lib.sh"
need aws kubectl curl jq
CHECK=0; NO_ERASER=0
for a in "$@"; do
  case "$a" in --check) CHECK=1 ;; --no-eraser) NO_ERASER=1 ;; *) die "unknown option $a (--check, --no-eraser)" ;; esac
done
OS_AUTH="${OS_AUTH:-sigv4}"
[[ "$OS_AUTH" == sigv4 || "$OS_AUTH" == basic ]] || die "OS_AUTH must be sigv4 or basic"
mkdir -p "$EVID"
EP="$(aws opensearch describe-domain --region "$AWS_REGION" --domain-name "$OPENSEARCH_DOMAIN" \
  --query 'DomainStatus.[Endpoints.vpc, Endpoint]' --output text 2>/dev/null | tr '\t' '\n' | grep -v None | head -n1 || true)"
[[ -n "$EP" ]] || EP="${OPENSEARCH_ENDPOINT:-}"
[[ -n "$EP" ]] || die "no endpoint for $OPENSEARCH_DOMAIN (no es:DescribeDomain? set OPENSEARCH_ENDPOINT=vpc-....es.amazonaws.com)"
EP="${EP#https://}"; EP="${EP%/}"

# Credentials go into a private curl config file, removed on any exit.
CFG="$(private_tmp)"
if [[ "$OS_AUTH" == basic ]]; then
  if [[ -n "${OS_ADMIN_PASSWORD_CMD:-}" ]]; then OSPW="$(eval "$OS_ADMIN_PASSWORD_CMD")"
  else read -rs -p "    OpenSearch password for ${OS_ADMIN_USER:-admin} (hidden): " OSPW; echo; fi
  [[ -n "$OSPW" ]] || die "empty OpenSearch password"
  printf 'user = "%s:%s"\n' "${OS_ADMIN_USER:-admin}" "$OSPW" > "$CFG"; unset OSPW
else
  # Signing keys go straight from the AWS CLI into the private curl config: never
  # exported, so later kubectl calls (aws eks get-token) keep the operator's own
  # credential chain untouched.
  aws configure export-credentials --format process 2>/dev/null \
    | jq -er '"user = \"\(.AccessKeyId):\(.SecretAccessKey)\"", (if .SessionToken then "header = \"x-amz-security-token: \(.SessionToken)\"" else empty end)' \
    > "$CFG" || die "no AWS credentials to sign with"
fi

log "OpenSearch $EP via an in-cluster relay ($OS_AUTH)"
RELAY_IMAGE="${RELAY_IMAGE:-alpine/socat:1.8.0.3}"
POD="os-relay-$RANDOM"; PORT="${OS_RELAY_PORT:-19443}"
on_exit "kubectl --context '$KUBE_CONTEXT' -n '$NAMESPACE' delete pod '$POD' --ignore-not-found --wait=false"
k run "$POD" --image="$RELAY_IMAGE" --restart=Never -- TCP-LISTEN:9443,fork,reuseaddr "TCP:$EP:443" >/dev/null
k wait --for=condition=Ready "pod/$POD" --timeout=3m >/dev/null || die "relay pod didn't start (image pull? k describe pod $POD)"
k port-forward "pod/$POD" "$PORT:9443" >/dev/null 2>&1 & track_pid $!
for _ in $(seq 20); do curl -sk -o /dev/null --max-time 2 "https://127.0.0.1:$PORT/" && break; sleep 1; done

# os METHOD PATH [JSON]: prints the body; returns nonzero on any non-2xx.
OSOUT="$(private_tmp)"   # created here: temp files made inside $(...) would escape the cleanup
os() {
  local auth=() out="$OSOUT" code
  [[ "$OS_AUTH" == sigv4 ]] && auth=(--aws-sigv4 "aws:amz:$AWS_REGION:es")
  : > "$out"
  code="$(curl -sS -o "$out" -w '%{http_code}' ${auth[@]+"${auth[@]}"} -K "$CFG" \
    --connect-to "$EP:443:127.0.0.1:$PORT" -H 'Content-Type: application/json' \
    -X "$1" "https://$EP$2" ${3:+--data-binary "$3"} 2>/dev/null)" || code="ERR"
  [[ "$code" =~ ^[0-9]{3}$ ]] || code="ERR"
  printf '%s' "$code" > "$OSOUT.code"   # status for callers running os inside $(...)
  cat "$out"
  [[ "$code" =~ ^2 ]] || { echo "HTTP $code" >&2; return 1; }
}
# The ARN as given and, for roles with a path, the path-less form STS reports.
arns() { local a="$1" b; b="$(sed -E 's#:role/.*/([^/]+)$#:role/\1#' <<<"$a")"; jq -cn --arg a "$a" --arg b "$b" '[$a,$b]|unique'; }

who="$(os GET /_plugins/_security/authinfo 2>/dev/null || true)"
[[ -n "$who" ]] || die "OpenSearch refused this login (not an FGAC admin, or the domain policy denies it)"
info "signed in as $(jq -r '.user_name' <<<"$who" 2>/dev/null) (backend roles: $(jq -c '.backend_roles' <<<"$who" 2>/dev/null))"

IDX_ROLE='{"cluster_permissions":["cluster_monitor","indices:data/write/bulk","indices:data/read/mget","indices:data/read/scroll*"],"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["write","create_index","indices:data/write/bulk*","indices:monitor/settings/get","indices:admin/mapping/put","indices:data/read/search*","indices:data/read/scroll*","indices:data/read/mget*","indices:data/write/delete/byquery","indices:admin/refresh*","indices:admin/get","indices:admin/analyze"]}]}'
RD_ROLE='{"cluster_permissions":["cluster_composite_ops_ro"],"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["read"]}]}'
# Keep in step with 08-session-erase.sh ERASER_FGAC_ROLE (tests compare them).
ER_ROLE='{"cluster_permissions":["indices:data/write/bulk","indices:data/read/scroll*"],"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["indices:data/write/delete/byquery","indices:data/write/bulk*","indices:data/write/delete","indices:data/read/search*","indices:data/read/scroll*","indices:admin/refresh*"]}]}'
ERASER_ROLE_ARN="${ERASER_ROLE_ARN:-}"
# --no-eraser: after env.sh is loaded (lib.sh), so a saved ARN there can't bring the eraser back.
(( NO_ERASER == 0 )) || ERASER_ROLE_ARN=""
[[ -z "$ERASER_ROLE_ARN" || "$ERASER_ROLE_ARN" =~ ^arn:(aws|aws-us-gov|aws-cn):iam::[0-9]{12}:role/([!-~]+/)?[A-Za-z0-9_+=,.@-]{1,64}$ ]] \
  || die "ERASER_ROLE_ARN must be an IAM role ARN"
# One role identity: account and role name (an IAM role's path does not name another role).
role_key() { printf '%s:%s' "$(cut -d: -f5 <<<"$1")" "${1##*/}"; }
[[ -z "$ERASER_ROLE_ARN" ]] || for a in "$INDEXER_ROLE_ARN" "$READER_ROLE_ARN"; do
  [[ "$(role_key "$a")" != "$(role_key "$ERASER_ROLE_ARN")" ]] || die "ERASER_ROLE_ARN must be its own role, not the indexer or reader role"
done
# This target's earlier record is dropped before anything is read or written: only the
# readback below (both checks passing) records it again.
if [[ -n "$ERASER_ROLE_ARN" && "$(cat "$STATE_DIR/opensearch-eraser-mapping" 2>/dev/null)" == "$OPENSEARCH_DOMAIN $ERASER_ROLE_ARN" ]]; then
  rm -f "$STATE_DIR/opensearch-eraser-mapping"
fi

# Only the Security API's own 404 ({"status":"NOT_FOUND"}) means "none yet": a proxy or
# wrong-route 404 is a failed read, never a reason to write over existing grants.
not_found() { # code body
  [[ "$1" == 404 ]] && jq -e '.status == "NOT_FOUND"' <<<"$2" >/dev/null 2>&1
}
# What a role or mapping read as, kept (a file: the readers run in $(...)) so each write
# can first check nothing changed since: an admin's concurrent edit is never overwritten.
remember() { # kind name code body
  if not_found "$3" "$4"; then echo NOT_FOUND; else jq -cS --arg n "$2" '.[$n]' <<<"$4"; fi > "$OSOUT.read-$1-$2"
}
unchanged() { # kind(roles|rolesmapping) name -> dies when the object changed since it was read
  local cur code now
  cur="$(os GET "/_plugins/_security/api/$1/$2" 2>/dev/null)" || true
  code="$(cat "$OSOUT.code" 2>/dev/null || echo ERR)"
  if not_found "$code" "$cur"; then now=NOT_FOUND
  elif [[ "$code" == 200 ]]; then now="$(jq -cS --arg n "$2" '.[$n]' <<<"$cur" 2>/dev/null)"
  else die "re-reading $1/$2 before writing it failed (HTTP $code); stopped, earlier writes above stay"; fi
  [[ "$now" == "$(cat "$OSOUT.read-$1-$2" 2>/dev/null)" ]] \
    || die "$1/$2 changed while 02 ran (someone else edited it): stopped without writing it; rerun 02"
}

# jq: true when role $r has an index entry with a document or field filter.
# shellcheck disable=SC2016  # a jq program: $r is jq's variable
FILTERED='any((.[$r].index_permissions // [])[]; ((.dls // "") != "") or ((.fls // []) != []) or ((.masked_fields // []) != []))'

# Merge the wanted backend roles into an existing mapping (keeps everything else).
# Only a real 404 means "no mapping yet"; any other failed or malformed read
# aborts, so a transient error can never wipe existing grants.
merged_mapping() { # role arnsJSON -> prints the merged mapping, or returns 1
  local cur code
  cur="$(os GET "/_plugins/_security/api/rolesmapping/$1" 2>/dev/null)" || true
  code="$(cat "$OSOUT.code" 2>/dev/null || echo ERR)"
  remember rolesmapping "$1" "$code" "$cur"
  if not_found "$code" "$cur"; then cur='{}'
  elif [[ "$code" == 200 ]] && jq -e --arg r "$1" '.[$r] | type == "object"' <<<"$cur" >/dev/null 2>&1; then :
  else echo "reading mapping $1 failed (HTTP $code); not replacing it" >&2; return 1; fi
  if jq -e --arg r "$1" '(.[$r] // {}) | (.reserved == true) or (.static == true) or (.hidden == true)' <<<"$cur" >/dev/null 2>&1; then
    echo "mapping $1 is reserved/static/hidden: the OpenSearch admin maps the role" >&2; return 1; fi
  # Every field the mappings API takes is kept; only backend_roles gains.
  jq -c --arg r "$1" --argjson want "$2" '(.[$r] // {}) as $m
    | {backend_roles: (($m.backend_roles // []) + ($want - ($m.backend_roles // []))),
       users: ($m.users // []), hosts: ($m.hosts // [])}
      + (if ($m.and_backend_roles // []) != [] then {and_backend_roles: $m.and_backend_roles} else {} end)
      + (if ($m.description // "") != "" then {description: $m.description} else {} end)' <<<"$cur"
}

# The role to write: the release's role when none exists (a real 404), else the
# existing role with the release's permissions ADDED (other grants, tenant
# permissions and description kept). Refuses (returns 1) a role it can't widen
# safely: reserved/static/hidden, or ANY entry with a document or field filter
# (patterns can overlap in ways a string compare can't rule out, and an
# unfiltered grant next to a filtered one would lift the filter).
merged_role() { # role wantJSON -> prints the role, or returns 1
  local cur code
  cur="$(os GET "/_plugins/_security/api/roles/$1" 2>/dev/null)" || true
  code="$(cat "$OSOUT.code" 2>/dev/null || echo ERR)"
  remember roles "$1" "$code" "$cur"
  if not_found "$code" "$cur"; then jq -c . <<<"$2"; return 0
  elif [[ "$code" == 200 ]] && jq -e --arg r "$1" '.[$r] | type == "object"' <<<"$cur" >/dev/null 2>&1; then :
  else echo "reading role $1 failed (HTTP $code); not replacing it" >&2; return 1; fi
  if jq -e --arg r "$1" '.[$r] | (.reserved == true) or (.static == true) or (.hidden == true)' <<<"$cur" >/dev/null 2>&1; then
    echo "role $1 is reserved/static/hidden: the OpenSearch admin updates it" >&2; return 1; fi
  if jq -e --arg r "$1" "$FILTERED" <<<"$cur" >/dev/null 2>&1; then
    echo "role $1 has a document or field filter (dls/fls/masked_fields): 02 does not widen a filtered role; the OpenSearch admin adds the missing permissions (02 --check lists them)" >&2
    return 1
  fi
  jq -c --arg r "$1" --argjson w "$2" '
    def plus($a; $b): $a + ($b - $a);
    .[$r] as $h
    | (reduce $w.index_permissions[] as $wp (($h.index_permissions // []);
        (map(.index_patterns == $wp.index_patterns) | index(true)) as $i
        | if $i == null then . + [$wp]
          else .[$i].allowed_actions = plus(.[$i].allowed_actions // []; $wp.allowed_actions) end)) as $ip
    | {cluster_permissions: plus($h.cluster_permissions // []; $w.cluster_permissions),
       index_permissions: $ip, tenant_permissions: ($h.tenant_permissions // [])}
      + (if ($h.description // "") != "" then {description: $h.description} else {} end)' <<<"$cur"
}

# The eraser mapping: exactly the eraser role. Refuses (returns 1) when the mapping
# names any other principal, so a new delete grant is never handed to one.
eraser_mapping() { # arnsJSON -> prints the mapping, or returns 1
  local cur code
  cur="$(os GET "/_plugins/_security/api/rolesmapping/relayhistory_eraser" 2>/dev/null)" || true
  code="$(cat "$OSOUT.code" 2>/dev/null || echo ERR)"
  remember rolesmapping relayhistory_eraser "$code" "$cur"
  if not_found "$code" "$cur"; then cur='{}'
  elif [[ "$code" == 200 ]] && jq -e '.relayhistory_eraser | type == "object"' <<<"$cur" >/dev/null 2>&1; then :
  else echo "reading mapping relayhistory_eraser failed (HTTP $code); not replacing it" >&2; return 1; fi
  if ! jq -e --argjson want "$1" '(.relayhistory_eraser // {}) as $m
      | ((($m.backend_roles // []) - $want) | length) == 0 and (($m.users // []) | length) == 0
        and (($m.hosts // []) | length) == 0 and (($m.and_backend_roles // []) | length) == 0' <<<"$cur" >/dev/null 2>&1; then
    echo "mapping relayhistory_eraser already names other principals ($(jq -c '.relayhistory_eraser | {backend_roles, users, hosts}' <<<"$cur" 2>/dev/null)): remove them first (only the eraser role may hold it)" >&2
    return 1
  fi
  jq -cn --argjson want "$1" '{backend_roles: $want, users: [], hosts: []}'
}

if (( CHECK == 0 )); then
  log "Writing roles and mappings"
  # Read both existing roles and mappings first: any unsafe read stops before ANY write.
  RI="$(merged_role relayhistory_indexer "$IDX_ROLE")" || die "role relayhistory_indexer is not safe to update; nothing written"
  RR="$(merged_role relayhistory_reader "$RD_ROLE")" || die "role relayhistory_reader is not safe to update; nothing written"
  MI="$(merged_mapping relayhistory_indexer "$(arns "$INDEXER_ROLE_ARN")")" || die "could not read mapping relayhistory_indexer safely; nothing written"
  MR="$(merged_mapping relayhistory_reader "$(arns "$READER_ROLE_ARN")")" || die "could not read mapping relayhistory_reader safely; nothing written"
  ME=""
  [[ -z "$ERASER_ROLE_ARN" ]] || ME="$(eraser_mapping "$(arns "$ERASER_ROLE_ARN")")" || die "mapping relayhistory_eraser is not safe to write; nothing written"
  unchanged roles relayhistory_indexer
  os PUT /_plugins/_security/api/roles/relayhistory_indexer "$RI" >/dev/null || die "PUT role relayhistory_indexer failed"
  ok "role relayhistory_indexer"
  unchanged roles relayhistory_reader
  os PUT /_plugins/_security/api/roles/relayhistory_reader "$RR" >/dev/null || die "PUT role relayhistory_reader failed"
  ok "role relayhistory_reader"
  unchanged rolesmapping relayhistory_indexer
  os PUT /_plugins/_security/api/rolesmapping/relayhistory_indexer "$MI" >/dev/null \
    || die "PUT mapping relayhistory_indexer failed"
  ok "mapping relayhistory_indexer"
  unchanged rolesmapping relayhistory_reader
  os PUT /_plugins/_security/api/rolesmapping/relayhistory_reader "$MR" >/dev/null \
    || die "PUT mapping relayhistory_reader failed"
  ok "mapping relayhistory_reader"
  if [[ -n "$ERASER_ROLE_ARN" ]]; then
    os PUT /_plugins/_security/api/roles/relayhistory_eraser "$ER_ROLE" >/dev/null || die "PUT role relayhistory_eraser failed"
    ok "role relayhistory_eraser"
    unchanged rolesmapping relayhistory_eraser
    os PUT /_plugins/_security/api/rolesmapping/relayhistory_eraser "$ME" >/dev/null || die "PUT mapping relayhistory_eraser failed"
    ok "mapping relayhistory_eraser"
  fi
fi

log "Reading back"
# A role or mapping that could not be read says UNREADABLE, not drift (09 repairs drift only).
# read_ok kind name body: after an os GET in $(...), 0 when it read the named object (200);
# else reports why. Only the Security API's own NOT_FOUND is "missing" (drift 09 may repair);
# a proxy 404 or a malformed 200 is UNREADABLE (09 stops before its questions).
read_ok() {
  local code; code="$(cat "$OSOUT.code" 2>/dev/null || echo ERR)"
  if [[ "$code" == 200 ]] && jq -e --arg n "$2" '.[$n] | type == "object"' <<<"$3" >/dev/null 2>&1; then return 0; fi
  if not_found "$code" "$3"; then bad "$1 $2 missing"
  elif [[ "$code" == 200 || "$code" == 404 ]]; then bad "$1 $2 UNREADABLE (HTTP $code, not a Security API answer)"
  else bad "$1 $2 UNREADABLE (HTTP $code)"; fi
  return 1
}
check_role() { # role wantJSON
  local r; r="$(os GET "/_plugins/_security/api/roles/$1" 2>/dev/null)" || true
  read_ok role "$1" "$r" || return 0
  if jq -e --arg r "$1" '.[$r] | (.reserved == true) or (.static == true) or (.hidden == true)' <<<"$r" >/dev/null 2>&1 \
     || jq -e --arg r "$1" "$FILTERED" <<<"$r" >/dev/null 2>&1; then
    info "NOREPAIR role $1 is reserved or has a document/field filter: 02 does not update it (the OpenSearch admin does)"
  fi
  if jq -e --arg n "$1" --argjson w "$2" '
      .[$n] as $h
      | (($w.cluster_permissions - ($h.cluster_permissions // [])) | length == 0)
        and ([$w.index_permissions[] as $wp
              | [($h.index_permissions // [])[] | select(.index_patterns == $wp.index_patterns
                    and ((.dls // "") == "") and ((.fls // []) == []) and ((.masked_fields // []) == []))
                 | (.allowed_actions // [])[]] as $have
              | ($wp.allowed_actions - $have) | length == 0] | all)' <<<"$r" >/dev/null 2>&1
  then ok "role $1 has every required permission"
  else bad "role $1 lacks required permissions: $(jq -c --arg n "$1" '.[$n] | {cluster_permissions, index_permissions}' <<<"$r" 2>/dev/null)"; fi
}
check_map() { # role arn
  local m want; m="$(os GET "/_plugins/_security/api/rolesmapping/$1" 2>/dev/null)" || true
  read_ok mapping "$1" "$m" || return 0
  jq -e --arg n "$1" '.[$n] | (.reserved == true) or (.static == true) or (.hidden == true)' <<<"$m" >/dev/null 2>&1 \
    && info "NOREPAIR mapping $1 is reserved/static/hidden: 02 does not update it (the OpenSearch admin does)"
  want="$(arns "$2")"
  if jq -e --arg n "$1" --argjson w "$want" '(.[$n].backend_roles // []) as $b | any($w[]; . as $x | $b | index($x))' <<<"$m" >/dev/null 2>&1
  then ok "mapping $1 includes $2"
  else bad "mapping $1 does not include $2 (has $(jq -c --arg n "$1" '.[$n].backend_roles' <<<"$m" 2>/dev/null))"; fi
}
# The eraser's role must be exactly ER_ROLE: an extra permission would let the eraser write,
# and a document filter (dls) would hide documents from its delete-by-query search.
check_role_exact() { # role wantJSON
  local r; r="$(os GET "/_plugins/_security/api/roles/$1" 2>/dev/null || true)"
  [[ -n "$r" ]] || { bad "role $1 missing or unreadable"; return; }
  if jq -e --arg n "$1" --argjson w "$2" '
      .[$n] as $h
      | (($h.cluster_permissions // []) | sort) == ($w.cluster_permissions | sort)
        and (($h.index_permissions // []) | length) == 1
        and ($h.index_permissions[0].index_patterns == $w.index_permissions[0].index_patterns)
        and (($h.index_permissions[0].allowed_actions // []) | sort) == ($w.index_permissions[0].allowed_actions | sort)
        and ((($h.index_permissions[0].fls // []) + ($h.index_permissions[0].masked_fields // [])) | length) == 0
        and (($h.index_permissions[0].dls // "") == "")
        and (($h.tenant_permissions // []) | length) == 0' <<<"$r" >/dev/null 2>&1
  then ok "role $1 is exactly the delete-only eraser role"
  else bad "role $1 differs from the delete-only eraser role: $(jq -c --arg n "$1" '.[$n] | {cluster_permissions, index_permissions}' <<<"$r" 2>/dev/null)"; fi
}
# The eraser mapping names the eraser role and nothing else.
check_map_only() { # role arn
  local m want; m="$(os GET "/_plugins/_security/api/rolesmapping/$1" 2>/dev/null || true)"
  want="$(arns "$2")"
  [[ -n "$m" ]] || { bad "mapping $1 missing or unreadable"; return; }
  if jq -e --arg n "$1" --argjson w "$want" '.[$n] as $m | ($m.backend_roles // []) as $b
      | any($w[]; . as $x | $b | index($x)) and (($b - $w) | length) == 0
        and (($m.users // []) | length) == 0 and (($m.hosts // []) | length) == 0
        and (($m.and_backend_roles // []) | length) == 0' <<<"$m" >/dev/null 2>&1
  then ok "mapping $1 is exactly $2"
  else bad "mapping $1 is not exactly $2 (has $(jq -c --arg n "$1" '.[$n] | {backend_roles, users, hosts}' <<<"$m" 2>/dev/null))"; fi
}
check_role relayhistory_indexer "$IDX_ROLE"
check_role relayhistory_reader "$RD_ROLE"
check_map relayhistory_indexer "$INDEXER_ROLE_ARN"
check_map relayhistory_reader "$READER_ROLE_ARN"
if [[ -n "$ERASER_ROLE_ARN" ]]; then
  F0=$FAILS
  check_role_exact relayhistory_eraser "$ER_ROLE"
  check_map_only relayhistory_eraser "$ERASER_ROLE_ARN"
  if (( FAILS == F0 )); then
    mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR" \
      && printf '%s %s\n' "$OPENSEARCH_DOMAIN" "$ERASER_ROLE_ARN" > "$STATE_DIR/opensearch-eraser-mapping" \
      && ok "recorded the eraser mapping for 08-session-erase.sh ($STATE_DIR/opensearch-eraser-mapping)" \
      || warn "could not record the eraser mapping in $STATE_DIR (08 then asks for ERASE_OPENSEARCH_ROLE_MAPPED=yes)"
  fi
fi
(( FAILS == 0 )) && info "Next: bash 03-install.sh (or, if 03 already ran: kubectl rollout restart the search indexer)"
finish
