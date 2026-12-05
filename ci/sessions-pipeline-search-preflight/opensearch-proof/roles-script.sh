#!/usr/bin/env bash
# Proof of scripts/selfhost/opensearch-roles.sh against a real OpenSearch with
# the security plugin (fine-grained access control), basic auth, --direct:
#
#   ci/sessions-pipeline-search-preflight/opensearch-proof/roles-script.sh
#
# Needs Docker, curl, jq, openssl and python3 (about 1 GB of images); nothing touches AWS.
# SigV4 cannot be proven here (OpenSearch itself does not verify SigV4; run.sh's
# proxy does that for the preflight). Every name is run-scoped (osr-<pid>-*) and
# ports are picked by Docker/the OS. Scenarios:
#   c1  a mapped role without indices:data/read/mget or indices:admin/analyze:
#       the indexer's _mget and _analyze are denied; --check writes nothing
#   a   an existing mapping with other backend roles, users and hosts: apply
#       keeps them all and adds both ARN forms; the role keeps its other grants
#   c2  after apply, the same _mget and _analyze as the same user are 200; --check passes
#   b1  a real 403 on the mapping read (a non-admin login): exit 1, no write
#   b2  a 500 on the mapping read (a fault proxy in front): exit 1, no write
#   b3  wrong admin password (401): exit 1, no write
#   d   an absent reader role and mapping (the security API's 404 NOT_FOUND;
#       the indexer objects exist): both created with PUT
#   e   a DLS-restricted reader entry: refused before any write; --check fails
#   e2  a DLS entry on relay*-private (overlapping, neither glob matching the
#       other): refused before any write; one on audit-* (provably disjoint): applied
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(cd ../../.. && pwd)
SCRIPT="$ROOT/scripts/selfhost/opensearch-roles.sh"
P=osr-$$
OS_IMAGE=${OS_IMAGE:-opensearchproject/opensearch:2.19.1}
ADMIN_PW='Roles-Proof-9x!'
USER_PW='Roles-User-7y!'
WORK=$(mktemp -d)
PROXY_PID=""
pass=0; fail=0
cleanup() {
  docker rm -f $P-os >/dev/null 2>&1 || true
  [ -z "$PROXY_PID" ] || kill "$PROXY_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

docker run -d --name $P-os -p 127.0.0.1::9200 \
  -e discovery.type=single-node -e OPENSEARCH_INITIAL_ADMIN_PASSWORD="$ADMIN_PW" \
  -e OPENSEARCH_JAVA_OPTS='-Xms512m -Xmx512m' -e DISABLE_INSTALL_DEMO_CONFIG=false "$OS_IMAGE" >/dev/null
OS_PORT=$(docker port $P-os 9200/tcp | head -1 | sed 's/.*://')
os() { curl -sk -u "admin:$ADMIN_PW" -H 'Content-Type: application/json' -X "$1" "https://127.0.0.1:$OS_PORT$2" ${3:+-d "$3"}; }
osw() {
  local code
  code=$(curl -sk -o /dev/null -w '%{http_code}' -u "admin:$ADMIN_PW" -H 'Content-Type: application/json' -X "$1" "https://127.0.0.1:$OS_PORT$2" ${3:+-d "$3"})
  [[ "$code" == 2* ]] || { echo "setup failed: $1 $2 (HTTP $code)" >&2; exit 1; }
}
for _ in $(seq 1 90); do os GET /_cluster/health 2>/dev/null | grep -q '"status"' && break; sleep 2; done
os GET /_cluster/health | grep -q '"status"' || { echo "OpenSearch did not start"; docker logs $P-os | tail -20; exit 1; }
echo "OpenSearch $(os GET / | jq -r .version.number) with the security plugin is up"

IDX=arn:aws:iam::111122223333:role/workloads/relay-indexer
IDX_SHORT=arn:aws:iam::111122223333:role/relay-indexer
RD=arn:aws:iam::111122223333:role/relay-reader
OTHER=arn:aws:iam::111122223333:role/other-team
printf '%s' "$ADMIN_PW" >"$WORK/admin-pw"
roles() { # [env...] -- args: the script against this OpenSearch, basic auth, --direct
  local envs=(); while [ "$1" != -- ]; do envs+=("$1"); shift; done; shift
  set +e
  env OPENSEARCH_URL="https://127.0.0.1:$OS_PORT" OPENSEARCH_INSECURE=true OS_AUTH=basic \
    OS_ADMIN_PASSWORD_FILE="$WORK/admin-pw" INDEXER_ROLE_ARN="$IDX" READER_ROLE_ARN="$RD" \
    ${envs[@]+"${envs[@]}"} bash "$SCRIPT" --direct "$@" >"$WORK/out" 2>&1
  rc=$?
  set -e
  sed 's/^/    | /' "$WORK/out"
}
check() { # name condition...
  local name=$1; shift
  if "$@"; then echo "=== $name OK"; pass=$((pass+1)); else echo "=== $name FAILED"; fail=$((fail+1)); fi
}
snapshot() { for k in roles/relayhistory_indexer roles/relayhistory_reader rolesmapping/relayhistory_indexer rolesmapping/relayhistory_reader; do os GET "/_plugins/_security/api/$k"; echo; done; }
mget_as_indexer() { curl -sk -o "$WORK/mget" -w '%{http_code}' -u "indexer-user:$USER_PW" -H 'Content-Type: application/json' \
  -X POST "https://127.0.0.1:$OS_PORT/relayhistory-transcript-events/_mget?realtime=true&_source=false" -d '{"ids":["real-doc"]}'; }
analyze_as_indexer() { curl -sk -o "$WORK/analyze" -w '%{http_code}' -u "indexer-user:$USER_PW" -H 'Content-Type: application/json' \
  -X POST "https://127.0.0.1:$OS_PORT/relayhistory-transcript-events-v2/_analyze" -d '{"analyzer":"standard","text":"transcript search"}'; }

# The indexer signs in as an internal user whose backend role is its IAM role ARN
# (the short form, as STS reports it), the way FGAC maps an IAM role.
osw PUT /_plugins/_security/api/internalusers/indexer-user "{\"password\":\"$USER_PW\",\"backend_roles\":[\"$IDX_SHORT\"]}"
osw PUT /_plugins/_security/api/internalusers/limited-user "{\"password\":\"$USER_PW\",\"backend_roles\":[]}"
osw PUT /relayhistory-transcript-events '{"settings":{"number_of_replicas":0}}'
osw PUT '/relayhistory-transcript-events/_doc/real-doc?refresh=true' '{"text":"kept"}'
osw PUT /relayhistory-transcript-events-v2 '{"settings":{"number_of_replicas":0}}'

# c1: the previous role: no indices:data/read/mget or indices:admin/analyze; an
# operator mapping that already has another team's role, a user and a host.
osw PUT /_plugins/_security/api/roles/relayhistory_indexer '{"description":"customer-managed","cluster_permissions":["cluster_monitor","indices:data/write/bulk"],"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["write","create_index","indices:data/write/bulk*","indices:monitor/settings/get","indices:admin/mapping/put","indices:data/read/search*","indices:data/read/scroll*","indices:data/write/delete/byquery","indices:admin/refresh*","indices:admin/get"]},{"index_patterns":["audit-*"],"allowed_actions":["read"]}]}'
osw PUT /_plugins/_security/api/rolesmapping/relayhistory_indexer "{\"backend_roles\":[\"$OTHER\",\"$IDX_SHORT\"],\"users\":[\"ops-user\"],\"hosts\":[\"10.0.0.0/8\"]}"
code=$(mget_as_indexer)
echo "    the indexer's _mget before the script: HTTP $code $(head -c 160 "$WORK/mget")"
# OpenSearch answers _mget 200 with a per-document 403 security_exception (2.19),
# or a request-level 403 (versions/domains that check it at cluster level, #572).
check "c1. _mget without indices:data/read/mget is refused (403 security_exception)" \
  bash -c '{ [ "$1" = 403 ] && grep -q security_exception "$2"; } || { [ "$1" = 200 ] && jq -e ".docs[0].error.type == \"security_exception\"" "$2" >/dev/null; }' _ "$code" "$WORK/mget"
code=$(analyze_as_indexer)
echo "    the indexer's _analyze before the script: HTTP $code $(head -c 160 "$WORK/analyze")"
check "c1. _analyze without indices:admin/analyze is refused" \
  bash -c '[ "$1" = 403 ] && jq -e ".error.type == \"security_exception\"" "$2" >/dev/null' _ "$code" "$WORK/analyze"
before=$(snapshot)
roles -- --check
check "c1. --check fails on the missing _mget and the missing path form, writes nothing" \
  bash -c '[ "$1" = 1 ] && grep -q "FAIL  role relayhistory_indexer lacks required permissions" "$2" && grep -q "FAIL  mapping relayhistory_indexer lacks '"$IDX"'" "$2" && [ "$3" = "$4" ]' _ "$rc" "$WORK/out" "$before" "$(snapshot)"

# b1: a real 403 on the security API (a login that is not the FGAC admin).
printf '%s' "$USER_PW" >"$WORK/limited-pw"
roles OS_ADMIN_USER=limited-user OS_ADMIN_PASSWORD_FILE="$WORK/limited-pw" --
check "b1. a 403 read (non-admin) exits 1 and writes nothing" \
  bash -c '[ "$1" = 1 ] && grep -q "HTTP 403" "$2" && grep -q "nothing written" "$2" && [ "$3" = "$4" ]' _ "$rc" "$WORK/out" "$before" "$(snapshot)"

# b3: wrong admin password.
printf 'wrong' >"$WORK/wrong-pw"
roles OS_ADMIN_PASSWORD_FILE="$WORK/wrong-pw" --
check "b3. a refused login (401) exits 1 and writes nothing" \
  bash -c '[ "$1" = 1 ] && grep -q "refused this login" "$2" && [ "$3" = "$4" ]' _ "$rc" "$WORK/out" "$before" "$(snapshot)"

# b2: a 500 on one mapping read, from a fault proxy in front of OpenSearch.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=127.0.0.1 -keyout "$WORK/p.key" -out "$WORK/p.crt" 2>/dev/null
cat >"$WORK/fault.py" <<'PY'
import http.server, ssl, sys, urllib.request
up, fault = sys.argv[1], sys.argv[2]
ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
class H(http.server.BaseHTTPRequestHandler):
    def go(self):
        n = int(self.headers.get('Content-Length') or 0); body = self.rfile.read(n) if n else None
        if self.command == 'GET' and self.path == fault:
            data = b'{"error":"injected"}'
            self.send_response(500); self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data); return
        req = urllib.request.Request(up + self.path, data=body, method=self.command,
              headers={k: v for k, v in self.headers.items() if k.lower() in ('authorization', 'content-type')})
        try: r = urllib.request.urlopen(req, context=ctx); code, data = r.status, r.read()
        except urllib.error.HTTPError as e: code, data = e.code, e.read()
        self.send_response(code); self.send_header('Content-Length', str(len(data))); self.end_headers(); self.wfile.write(data)
    do_GET = do_PUT = do_POST = do_DELETE = go
    def log_message(self, *a): pass
s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain(sys.argv[3], sys.argv[4])
s.socket = c.wrap_socket(s.socket, server_side=True)
print(s.server_address[1], flush=True); s.serve_forever()
PY
python3 "$WORK/fault.py" "https://127.0.0.1:$OS_PORT" /_plugins/_security/api/rolesmapping/relayhistory_reader "$WORK/p.crt" "$WORK/p.key" >"$WORK/proxy-port" &
PROXY_PID=$!
for _ in $(seq 1 50); do [ -s "$WORK/proxy-port" ] && break; sleep 0.1; done
# A hand-made reader role with the drifted pattern relayhistory* (a mapping needs its role).
osw PUT /_plugins/_security/api/roles/relayhistory_reader '{"index_permissions":[{"index_patterns":["relayhistory*"],"allowed_actions":["read"]}]}'
osw PUT /_plugins/_security/api/rolesmapping/relayhistory_reader '{"backend_roles":[],"users":["dashboards-reader"]}'
before=$(snapshot)
roles OPENSEARCH_URL="https://127.0.0.1:$(cat "$WORK/proxy-port")" --
check "b2. a 500 on the reader mapping read exits 1 and writes nothing (indexer untouched too)" \
  bash -c '[ "$1" = 1 ] && grep -q "reading rolesmapping relayhistory_reader failed (HTTP 500" "$2" && [ "$3" = "$4" ]' _ "$rc" "$WORK/out" "$before" "$(snapshot)"
kill "$PROXY_PID"; PROXY_PID=""

# a + c2: apply.
roles --
after=$(os GET /_plugins/_security/api/rolesmapping/relayhistory_indexer)
check "a. apply exits 0 with RESULT: PASS" bash -c '[ "$1" = 0 ] && grep -q "RESULT: PASS" "$2"' _ "$rc" "$WORK/out"
check "a. indexer mapping keeps the other team's role, the user and the host, and has both ARN forms" \
  jq -e --arg o "$OTHER" --arg i "$IDX" --arg s "$IDX_SHORT" '.relayhistory_indexer
    | (.backend_roles | index($o) and index($i) and index($s)) and .users == ["ops-user"] and .hosts == ["10.0.0.0/8"]' <<<"$after"
check "a. reader mapping keeps its user and gains the reader ARN" \
  jq -e --arg r "$RD" '.relayhistory_reader | .users == ["dashboards-reader"] and .backend_roles == [$r]' <<<"$(os GET /_plugins/_security/api/rolesmapping/relayhistory_reader)"
check "a. indexer role keeps its description and audit-* grant, gains mget and analyze" \
  jq -e '.relayhistory_indexer | .description == "customer-managed"
    and (.cluster_permissions | index("indices:data/read/mget"))
    and any(.index_permissions[]; .index_patterns == ["audit-*"])
    and any(.index_permissions[]; .index_patterns == ["relayhistory-*"] and (.allowed_actions | index("indices:data/read/mget*")))
    and any(.index_permissions[]; .index_patterns == ["relayhistory-*"] and (.allowed_actions | index("indices:admin/analyze")))' \
  <<<"$(os GET /_plugins/_security/api/roles/relayhistory_indexer)"
code=$(mget_as_indexer)
echo "    the indexer's _mget after the script: HTTP $code $(head -c 160 "$WORK/mget")"
check "c2. the same _mget as the same user now passes (200, docs[0].found, no error)" \
  bash -c '[ "$1" = 200 ] && jq -e ".docs[0].found == true and (.docs[0] | has(\"error\") | not)" "$2" >/dev/null' _ "$code" "$WORK/mget"
code=$(analyze_as_indexer)
echo "    the indexer's _analyze after the script: HTTP $code $(head -c 160 "$WORK/analyze")"
check "c2. the same _analyze as the same user now passes (200, tokens returned)" \
  bash -c '[ "$1" = 200 ] && jq -e ".tokens | length > 0" "$2" >/dev/null' _ "$code" "$WORK/analyze"
check "a. reader role keeps its drifted relayhistory* entry and gains relayhistory-*" \
  jq -e '.relayhistory_reader.index_permissions | any(.index_patterns == ["relayhistory*"]) and any(.index_patterns == ["relayhistory-*"])' \
  <<<"$(os GET /_plugins/_security/api/roles/relayhistory_reader)"
roles -- --check
check "c2. --check passes after apply" bash -c '[ "$1" = 0 ]' _ "$rc"
before=$(snapshot); roles --
check "a. a second apply is a no-op" bash -c '[ "$1" = 0 ] && [ "$2" = "$3" ] && ! grep -q "updated\|created" "$4"' _ "$rc" "$before" "$(snapshot)" "$WORK/out"

# d: an absent reader role and mapping (the security API's own 404 NOT_FOUND) are created.
os DELETE /_plugins/_security/api/rolesmapping/relayhistory_reader >/dev/null
os DELETE /_plugins/_security/api/roles/relayhistory_reader >/dev/null
roles -- --reader-only
check "d. absent reader role and mapping are created (404 NOT_FOUND read as absent)" \
  bash -c '[ "$1" = 0 ] && grep -q "role relayhistory_reader created" "$2" && grep -q "mapping relayhistory_reader created" "$2"' _ "$rc" "$WORK/out"
check "d. created mapping holds the reader ARN" \
  jq -e --arg r "$RD" '.relayhistory_reader.backend_roles == [$r]' <<<"$(os GET /_plugins/_security/api/rolesmapping/relayhistory_reader)"

# e: a document-level restricted entry for the pattern is refused before any write.
osw PUT /_plugins/_security/api/roles/relayhistory_reader '{"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["read"],"dls":"{\"term\":{\"project\":\"demo\"}}"}]}'
before=$(snapshot)
roles -- --reader-only
check "e. a DLS-restricted reader entry is refused, nothing written" \
  bash -c '[ "$1" = 1 ] && grep -q "document- or field-level restricted" "$2" && [ "$3" = "$4" ]' _ "$rc" "$WORK/out" "$before" "$(snapshot)"
roles -- --reader-only --check
check "e. --check does not credit the restricted entry" bash -c '[ "$1" = 1 ]' _ "$rc"

# e2: a restricted entry is refused unless its patterns are proven disjoint from relayhistory-*.
osw PUT /_plugins/_security/api/roles/relayhistory_reader '{"index_permissions":[{"index_patterns":["relay*-private"],"allowed_actions":["read"],"dls":"{\"term\":{\"project\":\"demo\"}}"}]}'
before=$(snapshot)
roles -- --reader-only
check "e2. a DLS entry on relay*-private is refused (named), nothing written" \
  bash -c '[ "$1" = 1 ] && grep -qF "\"index_patterns\":[\"relay*-private\"]" "$2" && [ "$3" = "$4" ]' _ "$rc" "$WORK/out" "$before" "$(snapshot)"
osw PUT /_plugins/_security/api/roles/relayhistory_reader '{"index_permissions":[{"index_patterns":["audit-*"],"allowed_actions":["read"],"dls":"{\"term\":{\"project\":\"demo\"}}"}]}'
roles -- --reader-only
check "e2. a DLS entry on audit-* does not block; the role keeps it and gains relayhistory-*" \
  jq -e --arg rc "$rc" '$rc == "0" and (.relayhistory_reader.index_permissions | any(.index_patterns == ["audit-*"] and .dls != "") and any(.index_patterns == ["relayhistory-*"]))' \
  <<<"$(os GET /_plugins/_security/api/roles/relayhistory_reader)"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" = 0 ]
