#!/usr/bin/env bash
# Local proof of charts/sessions-pipeline/files/search-preflight.mjs against a real
# OpenSearch with the security plugin (fine-grained access control):
#
#   ci/sessions-pipeline-search-preflight/opensearch-proof/run.sh
#
# Needs Docker, openssl, curl and python3; about 1.5 GB of images. Nothing
# touches AWS. Every name is run-scoped (spf-<pid>-*) and the OpenSearch port is
# picked by Docker, so concurrent runs and unrelated containers are left alone.
# proxy.py stands in for the AWS side: the Pod Identity agent, STS and the
# OpenSearch Service front end, which checks every SigV4 signature with botocore
# (independent of the probe's signer) and forwards to OpenSearch as the internal
# user whose backend role is the IAM role ARN, the way FGAC maps an IAM role.
# The role and mapping bodies are the documented ones
# (terraform/modules/aws/search/README.md).
#
# Each scenario runs the probe as it runs in the hook (Bun, the same env) and
# asserts its PASS/FAIL lines. The last step proves the probes changed nothing:
# same indices, same document count, no preflight document.
set -euo pipefail
cd "$(dirname "$0")"
HERE=$(pwd)
ROOT=$(cd ../../.. && pwd)
P=spf-$$
OS_IMAGE=${OS_IMAGE:-opensearchproject/opensearch:2.19.1}
PY_IMAGE=${PY_IMAGE:-python:3.12.8-slim}
BUN_IMAGE=${BUN_IMAGE:-oven/bun:1.2.19}
NODE_IMAGE=${NODE_IMAGE:-node:22.12.0-alpine}
ADMIN_PW='Preflight-Proof-9x!'
USER_PW='Preflight-User-7y!'
WORK=""
pass=0; fail=0
cleanup() { docker rm -f $P-os $P-proxy $P-drop >/dev/null 2>&1 || true; docker network rm $P-net >/dev/null 2>&1 || true; [ -z "$WORK" ] || rm -rf "$WORK"; }
trap cleanup EXIT
cleanup; WORK=$(mktemp -d)

# --- certificates: one CA; the proxy's certificate names the three AWS stand-ins.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=preflight-proof-ca -keyout "$WORK/ca.key" -out "$WORK/ca.crt" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=search.preflight.test -keyout "$WORK/server.key" -out "$WORK/server.csr" 2>/dev/null
printf 'subjectAltName=DNS:search.preflight.test,DNS:sts.preflight.test,DNS:creds.preflight.test\n' >"$WORK/san.ext"
openssl x509 -req -in "$WORK/server.csr" -CA "$WORK/ca.crt" -CAkey "$WORK/ca.key" -CAcreateserial -days 2 -extfile "$WORK/san.ext" -out "$WORK/server.crt" 2>/dev/null
echo "pod-identity-token-$(openssl rand -hex 8)" >"$WORK/token"
echo wrong-token >"$WORK/wrong-token"
chmod 755 "$WORK"; chmod 644 "$WORK"/*  # the probe runs as uid 1000, whatever the host uid

docker network create $P-net >/dev/null
docker run -d --name $P-os --network $P-net --network-alias opensearch -p 127.0.0.1::9200 \
  -e discovery.type=single-node -e OPENSEARCH_INITIAL_ADMIN_PASSWORD="$ADMIN_PW" \
  -e OPENSEARCH_JAVA_OPTS='-Xms512m -Xmx512m' -e DISABLE_INSTALL_DEMO_CONFIG=false "$OS_IMAGE" >/dev/null
docker run -d --name $P-proxy --network $P-net \
  --network-alias search.preflight.test --network-alias sts.preflight.test --network-alias creds.preflight.test \
  --network-alias bad-cert.preflight.test --network-alias proxy \
  -e USER_PASSWORD="$USER_PW" -v "$WORK:/certs:ro" -v "$HERE/proxy.py:/proxy.py:ro" "$PY_IMAGE" \
  sh -c 'pip install -q --root-user-action=ignore botocore==1.35.99 && exec python3 -u /proxy.py' >/dev/null

OS_PORT=$(docker port $P-os 9200/tcp | head -1 | sed 's/.*://')
os() { curl -sk -u "admin:$ADMIN_PW" -H 'Content-Type: application/json' -X "$1" "https://127.0.0.1:$OS_PORT$2" ${3:+-d "$3"}; }
# Setup writes must succeed: a failed role or mapping change would test the previous one.
osw() {
  local code
  code=$(curl -sk -o /dev/null -w '%{http_code}' -u "admin:$ADMIN_PW" -H 'Content-Type: application/json' -X "$1" "https://127.0.0.1:$OS_PORT$2" ${3:+-d "$3"})
  [[ "$code" == 2* ]] || { echo "setup failed: $1 $2 (HTTP $code)" >&2; exit 1; }
}
# The indexer's own _mget, as OpenSearch answers it for the internal user the proxy maps the
# indexer role to: the preflight must agree with it (OS_IMAGE picks the OpenSearch version).
indexer_mget_status() { curl -sk -o /dev/null -w '%{http_code}' -u "indexer-user:$USER_PW" -H 'Content-Type: application/json' \
  -X POST "https://127.0.0.1:$OS_PORT/relayhistory-transcript-events/_mget?realtime=true&_source=false" -d '{"ids":["agent-relay-proof"]}'; }
# OpenSearch before 2.12 ignores OPENSEARCH_INITIAL_ADMIN_PASSWORD and keeps admin:admin.
for _ in $(seq 1 90); do
  os GET /_cluster/health 2>/dev/null | grep -q '"status"' && break
  [ "$ADMIN_PW" != admin ] && { ADMIN_PW=admin; os GET /_cluster/health 2>/dev/null | grep -q '"status"' && break; ADMIN_PW='Preflight-Proof-9x!'; }
  sleep 2
done
os GET /_cluster/health | grep -q '"status"' || { echo "OpenSearch did not start"; docker logs $P-os | tail -20; exit 1; }
for _ in $(seq 1 60); do docker logs $P-proxy 2>&1 | grep -q 'proxy ready' && break; sleep 2; done
echo "OpenSearch $(os GET / | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"]["number"])') with the security plugin is up"

INDEXER_ARN=arn:aws:iam::111122223333:role/relay-indexer
READER_ARN=arn:aws:iam::111122223333:role/relay-reader
osw PUT /_plugins/_security/api/internalusers/indexer-user "{\"password\":\"$USER_PW\",\"backend_roles\":[\"$INDEXER_ARN\"]}" >/dev/null
osw PUT /_plugins/_security/api/internalusers/reader-user "{\"password\":\"$USER_PW\",\"backend_roles\":[\"$READER_ARN\"]}" >/dev/null
# The documented bodies (terraform/modules/aws/search/README.md), from the probe module itself.
roles=$(docker run --rm -v "$ROOT/charts/sessions-pipeline/files:/f:ro" "$NODE_IMAGE" node --input-type=module -e \
  'import * as p from "/f/search-preflight.mjs"; console.log(JSON.stringify(p.indexerRoleBody("relayhistory"))); console.log(JSON.stringify(p.readerRoleBody("relayhistory")))')
INDEXER_ROLE=$(sed -n 1p <<<"$roles"); READER_ROLE=$(sed -n 2p <<<"$roles")
NO_MGET_ROLE=$(python3 -c 'import json,sys; r=json.loads(sys.argv[1]); r["cluster_permissions"].remove("indices:data/read/mget"); r["index_permissions"][0]["allowed_actions"].remove("indices:data/read/mget*"); print(json.dumps(r))' "$INDEXER_ROLE")
# The #572 regression exactly: the index-level mget* stays, only the cluster permission is missing.
NO_CLUSTER_MGET_ROLE=$(python3 -c 'import json,sys; r=json.loads(sys.argv[1]); r["cluster_permissions"].remove("indices:data/read/mget"); print(json.dumps(r))' "$INDEXER_ROLE")
map() { osw PUT "/_plugins/_security/api/rolesmapping/$1" "{\"backend_roles\":[\"$2\"]}"; }
unmap() { os DELETE "/_plugins/_security/api/rolesmapping/$1" >/dev/null || true; }

probe() { # image role [env...]: the hook's command and env, with the proof's stand-ins
  local image=$1 role=$2; shift 2
  local sa=agent-relay-search-indexer; [ "$role" = reader ] && sa=agent-relay-session-read
  docker run --rm --network $P-net --user 1000:1000 --read-only --tmpfs /tmp \
    -v "$ROOT/charts/sessions-pipeline/files/search-preflight.mjs:/preflight/search-preflight.mjs:ro" -v "$WORK:/certs:ro" \
    -e NODE_EXTRA_CA_CERTS=/certs/ca.crt -e HOME=/tmp -e AWS_ENDPOINT_URL_STS=https://sts.preflight.test \
    -e PREFLIGHT_ROLE="$role" -e PREFLIGHT_OPENSEARCH_URL=search.preflight.test -e PREFLIGHT_OPENSEARCH_REGION=us-west-2 \
    -e PREFLIGHT_INDEX_PREFIX=relayhistory -e PREFLIGHT_NAMESPACE=agent-relay -e PREFLIGHT_SERVICE_ACCOUNT=$sa \
    -e PREFLIGHT_EKS_CLUSTER=proof-eks -e AWS_CONTAINER_CREDENTIALS_FULL_URI=https://creds.preflight.test/$role \
    -e AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE=/certs/token "$@" \
    "$image" "$([ "$image" = "$NODE_IMAGE" ] && echo node || echo bun)" /preflight/search-preflight.mjs
}

scenario() { # name image role expected-exit "env..." pattern...
  local name=$1 image=$2 role=$3 want=$4 envs=$5; shift 5
  local out rc=0
  # shellcheck disable=SC2086
  out=$(probe "$image" "$role" $envs 2>&1) || rc=$?
  local ok=1
  [ "$rc" = "$want" ] || ok=0
  for pat in "$@"; do grep -Eq -- "$pat" <<<"$out" || { ok=0; echo "  missing: $pat"; }; done
  echo "=== $name (exit $rc) $([ $ok = 1 ] && echo OK || echo FAILED)"
  sed 's/^/    /' <<<"$out"
  if [ $ok = 1 ]; then pass=$((pass+1)); else fail=$((fail+1)); fi
}
BUN=$BUN_IMAGE

unmap relayhistory_indexer; unmap relayhistory_reader
scenario "a. no Pod Identity association" $BUN indexer 1 "-e AWS_CONTAINER_CREDENTIALS_FULL_URI=" \
  '^FAIL indexer credentials: No EKS Pod Identity association for ServiceAccount agent-relay-search-indexer in agent-relay' \
  'fix: aws eks create-pod-identity-association --cluster-name proof-eks --region us-west-2 --namespace agent-relay --service-account agent-relay-search-indexer --role-arn' \
  '^PASS indexer network' '^PASS indexer tls' '^SKIP indexer opensearch'
scenario "a. agent refuses the token" $BUN indexer 1 "-e AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE=/certs/wrong-token" \
  '^FAIL indexer credentials: The EKS Pod Identity agent refused credentials \(http 400'
# Fresh install: the bootstrap has not created the index yet.
osw PUT /_plugins/_security/api/roles/relayhistory_indexer "$INDEXER_ROLE"; map relayhistory_indexer $INDEXER_ARN
scenario "d. documented role, index not created yet (fresh install)" $BUN indexer 0 "" \
  '^PASS indexer health' '^WARN indexer index: relayhistory-transcript-events does not exist yet' 'fix: After the install, run: helm test' '^RESULT indexer: PASS'
if os GET '/_cat/indices/relayhistory*,*preflight*?h=index' | grep -q .; then echo "FAILED: the probe created an index"; fail=$((fail+1)); fi

# The bootstrap has created the index (helm test after install, or an upgrade).
osw PUT /relayhistory-transcript-events '{"settings":{"number_of_replicas":0}}'
osw PUT '/relayhistory-transcript-events/_doc/real-doc?refresh=true' '{"text":"kept"}'
snapshot() { os GET '/_cat/indices/relayhistory*,*preflight*?h=index,docs.count,docs.deleted&s=index'; os GET '/relayhistory-transcript-events/_count'; }
before=$(snapshot)

unmap relayhistory_indexer
scenario "b+d. role not mapped (FGAC 403)" $BUN indexer 1 "" \
  '^PASS indexer credentials' "^PASS indexer identity: Signed in as arn:aws:sts::111122223333:assumed-role/relay-indexer/" \
  '^FAIL indexer health: .*403 from fine-grained access control\): its role is not mapped' \
  'PUT _plugins/_security/api/rolesmapping/relayhistory_indexer \{"backend_roles":\["arn:aws:iam::111122223333:role/relay-indexer"\]\}' \
  '^FAIL indexer mget' '^SKIP indexer bulk: Bulk write probe not sent'

osw PUT /_plugins/_security/api/roles/relayhistory_indexer "$NO_MGET_ROLE"; map relayhistory_indexer $INDEXER_ARN
scenario "d. mapped role without indices:data/read/mget (#572)" $BUN indexer 1 "" \
  '^PASS indexer health' '^FAIL indexer mget: .*lacks indices:data/read/mget.*#572' \
  'PUT _plugins/_security/api/roles/relayhistory_indexer \{"cluster_permissions":\["cluster_monitor","indices:data/write/bulk","indices:data/read/mget","indices:data/read/scroll\*"\]' \
  '^SKIP indexer bulk: Bulk write probe not sent' '^RESULT indexer: FAIL \(mget\)'

osw PUT /_plugins/_security/api/roles/relayhistory_indexer "$NO_CLUSTER_MGET_ROLE"
# Whether OpenSearch needs the cluster permission for <index>/_mget depends on its version
# (the customer's domain did, #572); 2.19 does not. Whatever this version does, the
# preflight's verdict must equal the indexer's own request.
real=$(indexer_mget_status)
echo "    the indexer's own _mget with only the index-level mget*: HTTP $real ($OS_IMAGE)"
if [ "$real" = 403 ]; then
  scenario "d. #572 exactly: cluster indices:data/read/mget missing (this version refuses it)" $BUN indexer 1 "" \
    '^PASS indexer health' '^FAIL indexer mget: .*403 from fine-grained access control.*#572' \
    'PUT _plugins/_security/api/roles/relayhistory_indexer \{"cluster_permissions":\["cluster_monitor","indices:data/write/bulk","indices:data/read/mget","indices:data/read/scroll\*"\]' \
    '^RESULT indexer: FAIL \(mget'
else
  scenario "d. #572 exactly: cluster indices:data/read/mget missing (this version allows it, so must the preflight)" $BUN indexer 0 "" \
    '^PASS indexer mget' '^RESULT indexer: PASS'
fi

osw PUT /_plugins/_security/api/roles/relayhistory_indexer "$INDEXER_ROLE"
scenario "d. after the documented mapping (Bun)" $BUN indexer 0 "" \
  '^PASS indexer mget: _mget on relayhistory-transcript-events allowed' '^PASS indexer bulk: _bulk write on relayhistory-transcript-events allowed' '^RESULT indexer: PASS'
scenario "d. after the documented mapping (Node)" "$NODE_IMAGE" indexer 0 "" '^PASS indexer identity' '^RESULT indexer: PASS'

osw PUT /_plugins/_security/api/roles/relayhistory_indexer '{"cluster_permissions":["cluster_monitor","indices:data/write/bulk","indices:data/read/mget"],"index_permissions":[{"index_patterns":["relayhistory-*"],"allowed_actions":["indices:data/read/mget*"]}]}'
scenario "d. cluster bulk but no index write" $BUN indexer 1 "" '^FAIL indexer bulk: .*fine-grained access control'
osw PUT /_plugins/_security/api/roles/relayhistory_indexer "$INDEXER_ROLE"
os POST /relayhistory-transcript-events/_refresh >/dev/null
after=$(snapshot)
if [ "$before" = "$after" ] && ! os GET '/relayhistory-transcript-events/_search?q=_id:agent-relay-preflight*' | grep -q agent-relay-preflight; then
  echo "=== nothing created: indices and document counts unchanged by the probes OK"; pass=$((pass+1))
else
  echo "=== nothing created FAILED"; echo "before: $before"; echo "after: $after"; fail=$((fail+1))
fi

scenario "e. reader not mapped" $BUN reader 1 "" '^FAIL reader search: .*fine-grained access control' \
  'PUT _plugins/_security/api/roles/relayhistory_reader \{"index_permissions":\[\{"index_patterns":\["relayhistory-\*"\],"allowed_actions":\["read"\]\}\]\}'
osw PUT /_plugins/_security/api/roles/relayhistory_reader "$READER_ROLE"; map relayhistory_reader $READER_ARN
scenario "e. reader mapped" $BUN reader 0 "" '^PASS reader identity: Signed in as arn:aws:sts::111122223333:assumed-role/relay-reader/' '^PASS reader search' '^RESULT reader: PASS'

scenario "d. wrong region (SigV4 scope)" $BUN indexer 1 "-e PREFLIGHT_OPENSEARCH_REGION=eu-west-1" '^FAIL indexer health: .*rejected the SigV4 signature' 'fix: Set the OpenSearch region'
scenario "c. certificate does not name the host" $BUN indexer 1 "-e PREFLIGHT_OPENSEARCH_URL=bad-cert.preflight.test" '^FAIL indexer tls: The certificate of bad-cert.preflight.test does not name that host'
scenario "c. DNS" $BUN indexer 1 "-e PREFLIGHT_OPENSEARCH_URL=missing.preflight.test" '^FAIL indexer network: OpenSearch missing.preflight.test does not resolve'
scenario "c. connection refused" $BUN indexer 1 "-e PREFLIGHT_OPENSEARCH_URL=proxy:9" '^FAIL indexer network: .*refused the connection'
# A security group drops packets: a TCP-dropping firewall rule in the probe's own network namespace.
docker run -d --name $P-drop --network $P-net --network-alias dropped.preflight.test --cap-add NET_ADMIN alpine:3.20 \
  sh -c 'apk add -q iptables >/dev/null 2>&1 && iptables -A INPUT -p tcp --dport 443 -j DROP && echo drop-ready && sleep 600' >/dev/null
for _ in $(seq 1 60); do docker logs $P-drop 2>&1 | grep -q drop-ready && break; sleep 1; done
docker logs $P-drop 2>&1 | grep -q drop-ready || { echo "FAILED: the DROP rule never became ready"; fail=$((fail+1)); }
scenario "c. security group drops 443 (timeout)" $BUN indexer 1 "-e PREFLIGHT_OPENSEARCH_URL=dropped.preflight.test" \
  '^FAIL indexer network: TCP to OpenSearch dropped.preflight.test:443 timed out: a security group' 'Allow inbound TCP 443 on the OpenSearch domain'
docker rm -f $P-drop >/dev/null

stats=$(docker run --rm --network $P-net "$NODE_IMAGE" wget -qO- http://proxy:8080/__stats)
echo "botocore signature checks: $stats"
grep -q '"bad": 0' <<<"$stats" && grep -Eq '"ok": [1-9]' <<<"$stats" || { echo "FAILED: a signature did not verify"; fail=$((fail+1)); }
echo "RESULT: $pass passed, $fail failed"
[ "$fail" = 0 ]
