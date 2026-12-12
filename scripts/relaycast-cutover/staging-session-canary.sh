#!/usr/bin/env bash
# Staging-only Relaycast canary. Run inside a real coding-agent session on the
# chosen EC2 host or verified Linux desktop, as its OS user. A bare SSH/SSM
# shell alone is not a Relay session.
# Never points at, calls, or changes the production socket or hook files.
set -euo pipefail

if (( $# < 5 || $# > 6 )); then
  echo 'usage: staging-session-canary.sh EXPECTED_HOST CANARY_NAME PEER_NAME PEER_ADDRESS CHANNEL [linux-desktop]' >&2
  exit 64
fi
expected_host=$1
canary_name=$2
peer_name=$3
peer_address=$4
channel=$5
layout=${6:-ec2}

if [[ "$layout" == linux-desktop ]]; then
  expected_user=khaliqgant
  [[ "$expected_host" == linuyc ]] || { echo 'Linux desktop canary target must be linuyc' >&2; exit 65; }
  probe="$HOME/.local/lib/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
elif [[ "$layout" == ec2 ]]; then
  expected_user=agent
  probe="$HOME/.local/opt/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
else
  echo 'unknown canary layout' >&2
  exit 64
fi

if [[ $(hostname -s) != "$expected_host" || $(id -un) != "$expected_user" ]]; then
  echo 'wrong host or OS user; refusing staging registration' >&2
  exit 65
fi
if [[ ! "$canary_name" =~ ^staging-canary-[a-z0-9-]+$ ||
      ! "$peer_name" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ||
      ! "$peer_address" =~ ^[A-Za-z0-9][A-Za-z0-9-]*@[A-Za-z0-9][A-Za-z0-9-]*$ ||
      "$peer_address" != "$peer_name"@* ||
      ! "$channel" =~ ^staging-canary-[a-z0-9-]+$ ]]; then
  echo 'caller/channel must be staging-canary-*; peer name and address must match' >&2
  exit 65
fi

socket="/run/user/$(id -u)/agent-relay-alpha/relay.sock"
if [[ ! -x "$probe" || ! -S "$socket" ]]; then
  echo 'Alpha helper or session socket missing' >&2
  exit 69
fi

# Check the local Alpha node and Cloud claim without printing their tokens.
# This check is intentionally before staging registration or any send.
python3 - "$HOME/.local/share/com.agentrelay.desktop.alpha" <<'PY'
import hashlib, json, pathlib, sys
state = pathlib.Path(sys.argv[1])
node = json.loads((state / "spawn-node.json").read_text())
claim = json.loads((state / "spawn-node-claim.json").read_text())
store = json.loads((state / "injectable-agents.json").read_text())
cloud = store.get("cloud") if isinstance(store, dict) and isinstance(store.get("cloud"), dict) else {}
key = cloud.get("key")
fingerprint = hashlib.sha256(key.encode()).digest()[:8].hex() if isinstance(key, str) and key else None
if (not fingerprint or node.get("workspace") != fingerprint or
        node.get("baseURL") != "https://cast.public-staging.agentrelay.com" or
        claim.get("workspaceID") != "c6f63f49-89fa-4364-8345-5abb6811f006" or
        claim.get("siteURL") != "https://app.public-staging.agentrelay.com" or
        not node.get("nodeID") or node.get("nodeID") != claim.get("nodeID")):
    raise SystemExit("Alpha node and Cloud claim do not map to the target staging workspace")
print("alpha_relaycast_binding=verified")
PY

# Node claims and Cloud workspace IDs do not prove which Relaycast workspace
# the session's credential reaches. Resolve the actual workspace with the
# staging engine before registration. After registration, look the canary up
# by name in that same verified workspace: the core does not always write a
# socket registration into injectable-agents.json, and kit-renamed rows keep
# their name under alias.name, so the local store is only a cross-check.
check_credential_workspace() {
  python3 - "$HOME/.local/share/com.agentrelay.desktop.alpha/injectable-agents.json" "$1" "${2:-}" <<'PY'
import json, pathlib, sys, urllib.error, urllib.parse, urllib.request
store = json.loads(pathlib.Path(sys.argv[1]).read_text())
name = sys.argv[2]
expected_address = sys.argv[3]
cloud = store.get("cloud") or {}
base = "https://cast.public-staging.agentrelay.com"
target = "250889182081146880"
if cloud.get("baseURL") != base:
    raise SystemExit("Alpha Relaycast base is not staging")
key = cloud.get("key")
if not isinstance(key, str) or not key:
    raise SystemExit("Alpha workspace key is unavailable")
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, new_url):
        return None
def get(path):
    request = urllib.request.Request(base + path, headers={
        "Authorization": "Bearer " + key, "Accept": "application/json",
        "User-Agent": "AgentRelay/2026.12.1"})
    try:
        with urllib.request.build_opener(NoRedirect()).open(request, timeout=12) as response:
            return json.load(response).get("data") or {}
    except urllib.error.HTTPError as error:
        raise SystemExit(f"staging Relaycast GET {path.split('/')[2]} returned HTTP {error.code}")
if get("/v1/workspace").get("id") != target:
    raise SystemExit("Alpha credential reaches the wrong Relaycast workspace")
if name == "cloud":
    print("alpha_credential_workspace=verified")
    raise SystemExit(0)
agent = get("/v1/agents/" + urllib.parse.quote(name, safe=""))
agent_id = agent.get("id")
if agent.get("name") != name or agent.get("workspace_id") != target or not agent_id:
    raise SystemExit("Canary registration is not in the target staging Relaycast workspace")
# A same-named record left by an earlier run or another host must not pass:
# the staging record has to be the one this session's socket reports.
if not expected_address or agent.get("address") != expected_address:
    raise SystemExit("Staging Relaycast record is not this session's registration")
def local_name(r):
    alias = r.get("alias") if isinstance(r.get("alias"), dict) else {}
    return r.get("name") if r.get("name") == name else alias.get("name")
def local_id(r):
    alias = r.get("alias") if isinstance(r.get("alias"), dict) else {}
    return r.get("agentID") if r.get("name") == name else alias.get("agentID")
local = [r for r in store.get("registrations", []) if local_name(r) == name]
if len(local) > 1:
    raise SystemExit("Canary registration is ambiguous in the local Alpha store")
if local and (local[0].get("baseURL") != base or local_id(local[0]) != agent_id):
    raise SystemExit("Local Alpha registration disagrees with staging Relaycast")
print("alpha_credential_workspace=verified")
print("canary_agent_id=" + str(agent_id))
print("canary_local_store=" + ("matched" if local else "absent"))
PY
}
check_credential_workspace cloud || exit 77

status=$("$probe" socket-request --socket "$socket" --method GET --path /setup/status --json) || {
  echo 'Alpha setup status unavailable; run inside the coding-agent session, not a bare SSM shell' >&2
  exit 77
}
printf '%s' "$status" | python3 -c '
import json,sys
d=json.load(sys.stdin)
data=d.get("data") or {}
if (not d.get("ok") or data.get("sign_in")!="signed_in" or
        data.get("workspace",{}).get("id")!="c6f63f49-89fa-4364-8345-5abb6811f006" or
        data.get("relaycast")!="verified"):
    raise SystemExit("Alpha setup status does not match staging")
print("alpha_site=staging")
print("alpha_cloud_workspace=verified")
' || { echo 'Alpha is not bound to the approved staging Cloud workspace' >&2; exit 77; }

# Register only this isolated session in staging. A name conflict or an
# unrecognized SSH/SSM shell stops here; neither case changes production.
if ! "$probe" register --socket "$socket" --name "$canary_name" --mcp none --json >/dev/null; then
  echo 'staging registration refused; use a real coding-agent session' >&2
  exit 77
fi
who=$("$probe" whoami --socket "$socket" --json)
who_address=$(printf '%s' "$who" | python3 -c '
import json,sys
d=json.load(sys.stdin)
print((d.get("data") or {}).get("address") or "")
')
check_credential_workspace "$canary_name" "$who_address" || exit 77
printf '%s' "$who" | python3 -c '
import json,sys
d=json.load(sys.stdin)
if not d.get("ok") or (d.get("data") or {}).get("name")!=sys.argv[1]:
    raise SystemExit("Alpha whoami does not match canary identity")
print("staging_whoami=verified")
' "$canary_name"

roster=$("$probe" agents --socket "$socket" --json)
printf '%s' "$roster" | python3 -c '
import json,sys
d=json.load(sys.stdin)
agents=(d.get("data") or {}).get("agents") or []
if not d.get("ok"):
    raise SystemExit("Alpha roster request failed")
if not any(a.get("name")==sys.argv[1] and a.get("address")==sys.argv[2] for a in agents):
    raise SystemExit("Approved peer name and address are absent from Alpha roster")
print("staging_peer_address=verified")
print("peer_agent_id=requires_workspace_inventory")
' "$peer_name" "$peer_address"

# The channel is disposable and namespaced to this staging canary. A peer must
# join and reply separately to complete the receipt/ack gate.
"$probe" subscribe-channel --socket "$socket" --create "$channel" --json >/dev/null || {
  echo 'staging canary channel creation/join failed' >&2; exit 1;
}

marker="staging-canary-$(date -u +%Y%m%dT%H%M%SZ)-$RANDOM"
echo "canary_marker=$marker"
dm=$("$probe" send --socket "$socket" --address "$peer_address" --body "$marker dm" --json)
printf '%s' "$dm" | python3 -c '
import json,sys
d=json.load(sys.stdin)
if not d.get("ok") or not (d.get("data") or {}).get("message_id"):
    raise SystemExit("DM send was not accepted")
print("dm_message_id="+str(d["data"]["message_id"]))
print("dm_accepted=yes")
'
post=$("$probe" send --socket "$socket" --channel "$channel" --body "$marker channel" --json)
printf '%s' "$post" | python3 -c '
import json,sys
d=json.load(sys.stdin)
if not d.get("ok") or not (d.get("data") or {}).get("message_id"):
    raise SystemExit("Channel send was not accepted")
print("channel_message_id="+str(d["data"]["message_id"]))
print("channel_accepted=yes")
'
echo 'peer_reply_ack=pending_external_peer_check'
