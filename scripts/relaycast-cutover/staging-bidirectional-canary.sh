#!/usr/bin/env bash
# Staging-only two-peer receipt check. Run this script concurrently inside
# real coding-agent sessions on two EC2 hosts, as user agent. No prod calls.
# Optional manual-consume uses each canary agent's own staging credential to
# read/ack only the peer's unique test messages. It proves transport, not
# native hook injection, while the host-wide Alpha hooks remain off.
set -euo pipefail
python3 - "$@" <<'PY'
import hashlib
import http.client
import datetime
import json
import os
import pathlib
import pwd
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

if len(sys.argv) not in (5, 6):
    raise SystemExit("usage: staging-bidirectional-canary.sh EXPECTED_HOST OWN_NAME PEER_NAME CHANNEL [manual-consume]")
expected_host, own_name, peer_name, channel = sys.argv[1:5]
manual_consume = len(sys.argv) == 6 and sys.argv[5] == "manual-consume"
if len(sys.argv) == 6 and not manual_consume:
    raise SystemExit("unsupported canary mode")
if socket.gethostname().split(".")[0] != expected_host or pwd.getpwuid(os.getuid()).pw_name != "agent":
    raise SystemExit("wrong host or OS user; refusing staging registration")
if (not all(re.fullmatch(r"staging-canary-[a-z0-9-]+", value) for value in (own_name, peer_name, channel))
        or own_name == peer_name):
    raise SystemExit("both caller names and channel must be distinct staging-canary-* values")

home = pathlib.Path.home()
run_start = datetime.datetime.now(datetime.timezone.utc)
state = home / ".local/share/com.agentrelay.desktop.alpha"
probe = home / ".local/opt/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
relay_socket = pathlib.Path(f"/run/user/{os.getuid()}/agent-relay-alpha/relay.sock")
if not os.access(probe, os.X_OK) or not relay_socket.is_socket():
    raise SystemExit("Alpha probe or session socket missing")

node = json.loads((state / "spawn-node.json").read_text())
claim = json.loads((state / "spawn-node-claim.json").read_text())
store = json.loads((state / "injectable-agents.json").read_text())
cloud = store.get("cloud") if isinstance(store, dict) and isinstance(store.get("cloud"), dict) else {}
key = cloud.get("key")
base = "https://cast.public-staging.agentrelay.com"
if (not isinstance(key, str) or not key or cloud.get("baseURL") != base or
        node.get("workspace") != hashlib.sha256(key.encode()).digest()[:8].hex() or
        node.get("baseURL") != base or not node.get("nodeID") or
        node.get("nodeID") != claim.get("nodeID") or
        claim.get("workspaceID") != "c6f63f49-89fa-4364-8345-5abb6811f006" or
        claim.get("siteURL") != "https://app.public-staging.agentrelay.com"):
    raise SystemExit("Alpha node, credential and Cloud claim do not match staging")

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, message, headers, new_url):
        return None

opener = urllib.request.build_opener(NoRedirect())
def get(path, credential=key):
    request = urllib.request.Request(base + path, headers={
        "Authorization": "Bearer " + credential, "Accept": "application/json",
        "User-Agent": "AgentRelay/2026.12.1"})
    with opener.open(request, timeout=12) as response:
        payload = json.load(response)
    if not payload.get("ok"):
        raise ValueError("staging Relaycast read failed")
    return payload.get("data")

if str(get("/v1/workspace").get("id")) != "250889182081146880":
    raise SystemExit("Alpha credential reaches an unexpected Relaycast workspace")
print("staging_binding=verified", flush=True)

def probe_call(*args):
    result = subprocess.run([str(probe), args[0], "--socket", str(relay_socket), *args[1:], "--json"],
                            text=True, capture_output=True, timeout=30)
    if result.returncode:
        raise ValueError("Alpha probe " + args[0] + " failed")
    payload = json.loads(result.stdout)
    if not payload.get("ok"):
        raise ValueError("Alpha probe " + args[0] + " was refused")
    return payload.get("data") or {}

probe_call("register", "--name", own_name, "--mcp", "none")
who = probe_call("whoami")
if who.get("name") != own_name or not who.get("address"):
    raise SystemExit("Alpha whoami does not match the canary")
fresh_store = json.loads((state / "injectable-agents.json").read_text())
registrations = [r for r in fresh_store.get("registrations", []) if r.get("name") == own_name]
if len(registrations) != 1 or registrations[0].get("baseURL") != base or not registrations[0].get("workspaceKey"):
    raise SystemExit("new canary registration key is absent or ambiguous")
if str(get("/v1/workspace", registrations[0]["workspaceKey"]).get("id")) != "250889182081146880":
    raise SystemExit("new canary registration key reaches an unexpected workspace")
agent_token = fresh_store.get("tokens", {}).get(own_name)
if not isinstance(agent_token, str) or not agent_token:
    raise SystemExit("new canary agent token is absent")
if str(get("/v1/workspace", agent_token).get("id")) != "250889182081146880":
    raise SystemExit("new canary agent token reaches an unexpected workspace")
if not isinstance(get("/v1/deliveries?limit=1", agent_token), list):
    raise SystemExit("new canary agent token cannot read its delivery queue")
print("registration_binding=verified", flush=True)
print("own_name=" + own_name, flush=True)
print("own_address=" + who["address"], flush=True)
probe_call("subscribe-channel", "--create", channel)

deadline = time.monotonic() + 150
peer_address = None
while time.monotonic() < deadline:
    roster = probe_call("agents").get("agents") or []
    matches = [agent for agent in roster if agent.get("name") == peer_name and agent.get("address")]
    if len(matches) == 1:
        peer_address = matches[0]["address"]
        try:
            members = get("/v1/channels/" + urllib.parse.quote(channel, safe="") + "/members")
            # The live staging endpoint returns membership rows with agent_name.
            names = {member.get("agent_name") or member.get("name") for member in members}
            if own_name in names and peer_name in names:
                break
        except urllib.error.HTTPError as exc:
            if exc.code not in (404, 408, 425, 429) and exc.code < 500:
                raise  # Authentication and permission errors are not readiness delays.
        except (urllib.error.URLError, OSError, http.client.HTTPException):
            pass  # Retry transport and incomplete-response errors until the deadline.
    time.sleep(2)
else:
    raise SystemExit("peer registration and channel membership did not become ready")
print("peer_ready=verified", flush=True)

marker = own_name + "-" + str(int(time.time()))
dm = probe_call("send", "--address", peer_address, "--body", marker + " dm")
post = probe_call("send", "--channel", channel, "--body", marker + " channel")
dm_id, channel_id = str(dm.get("message_id", "")), str(post.get("message_id", ""))
if not dm_id.isdigit() or not channel_id.isdigit():
    raise SystemExit("staging send lacked a message ID")
print("dm_message_id=" + dm_id, flush=True)
print("channel_message_id=" + channel_id, flush=True)

def consume_peer_canaries():
    """Read only the unique staging peer's two marker messages as this agent."""
    rows = get("/v1/deliveries?limit=200", agent_token)
    if not isinstance(rows, list):
        raise ValueError("staging agent delivery queue has an unexpected shape")
    for row in rows:
        message = row.get("message") if isinstance(row, dict) else None
        if not isinstance(message, dict) or message.get("agent_name") != peer_name:
            continue
        body = message.get("text")
        if not isinstance(body, str):
            continue
        created_at = message.get("created_at")
        if not isinstance(created_at, str):
            continue
        try:
            created = datetime.datetime.fromisoformat(created_at.replace("Z", "+00:00"))
        except ValueError:
            continue
        if created.tzinfo is None or created < run_start:
            continue
        matched = re.fullmatch(re.escape(peer_name) + r"-\d+ (dm|channel)", body)
        if not matched:
            continue
        kind = matched.group(1)
        message_id = str(message.get("id", ""))
        if not message_id.isdigit() or kind in consumed:
            continue
        request = urllib.request.Request(base + "/v1/messages/" + message_id + "/read", data=b"",
                                         headers={"Authorization": "Bearer " + agent_token,
                                                  "Accept": "application/json"}, method="POST")
        with opener.open(request, timeout=12) as response:
            receipt = json.load(response)
        if not receipt.get("ok"):
            raise ValueError("staging peer marker read was refused")
        consumed[kind] = message_id
        print("manual_peer_" + kind + "_read_message_id=" + message_id, flush=True)

def peer_delivery(message_id):
    rows = get("/v1/messages/" + message_id + "/deliveries")
    if isinstance(rows, dict):
        rows = rows.get("deliveries") or []
    matches = [row for row in rows if row.get("agent_name") == peer_name]
    if len(matches) != 1:
        return "pending"
    return str(matches[0].get("status"))

deadline = time.monotonic() + 120
consumed = {}
while time.monotonic() < deadline:
    if manual_consume and len(consumed) < 2:
        consume_peer_canaries()
    dm_status = peer_delivery(dm_id)
    channel_status = peer_delivery(channel_id)
    if dm_status == channel_status == "acked":
        if manual_consume and len(consumed) != 2:
            time.sleep(2)
            continue
        print("peer_dm_delivery=acked", flush=True)
        print("peer_channel_delivery=acked", flush=True)
        print("bidirectional_local_half=" + ("transport_passed_native_unverified" if manual_consume else "passed"), flush=True)
        # Let the other live session finish its reciprocal send and read.
        time.sleep(10)
        break
    if "dead_lettered" in (dm_status, channel_status) or "failed" in (dm_status, channel_status):
        raise SystemExit("a staging delivery failed before peer acknowledgement")
    time.sleep(2)
else:
    raise SystemExit("peer did not acknowledge both staging deliveries in time")
PY
