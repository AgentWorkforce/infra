#!/usr/bin/env bash
# Read-only host inventory for the coordinated Relaycast migration.
# Output contains no bearer material, hook command text or message content.
set -euo pipefail

if (( $# < 2 || $# > 3 )); then
  echo 'usage: host-inventory.sh mac|linux|linux-desktop EXPECTED_HOST [BACKUP_DIR]' >&2
  exit 64
fi
platform=$1
expected_host=$2
backup_dir=${3:-}
actual_host=$(hostname -s)
if [[ "$actual_host" != "$expected_host" ]]; then
  echo "host_mismatch expected=$expected_host actual=$actual_host" >&2
  exit 65
fi

if [[ "$platform" == mac ]]; then
  prod_probe="$HOME/.agentworkforce/desktop/bin/agent-relay-probe"
  alpha_probe="$HOME/.agentworkforce/desktop/bin/agent-relay-probe-alpha"
  prod_socket="$HOME/Library/Application Support/com.agentrelay.desktop/run/relay.sock"
  alpha_socket="$HOME/Library/Application Support/com.agentrelay.desktop.alpha/run/relay.sock"
  alpha_state="$HOME/Library/Application Support/com.agentrelay.desktop.alpha"
elif [[ "$platform" == linux ]]; then
  prod_probe=/usr/lib/agent-relay/agent-relay-probe
  alpha_probe="$HOME/.local/opt/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
  prod_socket="/run/user/$(id -u)/agent-relay/relay.sock"
  alpha_socket="/run/user/$(id -u)/agent-relay-alpha/relay.sock"
  alpha_state="$HOME/.local/share/com.agentrelay.desktop.alpha"
elif [[ "$platform" == linux-desktop ]]; then
  prod_probe="$HOME/.local/lib/agent-relay/dev-unified-chat/agent-relay-probe"
  alpha_probe="$HOME/.local/lib/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
  prod_socket="/run/user/$(id -u)/agent-relay/relay.sock"
  alpha_socket="/run/user/$(id -u)/agent-relay-alpha/relay.sock"
  alpha_state="$HOME/.local/share/com.agentrelay.desktop.alpha"
else
  echo "unknown platform: $platform" >&2
  exit 64
fi

if [[ -z "$backup_dir" ]]; then
  backup_dir=$(find "$HOME/.agentworkforce/backup" -maxdepth 1 -type d -name 'stgmove-hooks-*' -print 2>/dev/null | sort | tail -1) || backup_dir=
fi

echo "host=$actual_host"
echo "platform=$platform"
echo "user=$(id -un)"
for name in prod_probe alpha_probe prod_socket alpha_socket; do
  value=${!name}
  if [[ "$name" == *_probe ]]; then
    [[ -x "$value" ]] && state=present || state=missing
  else
    [[ -S "$value" ]] && state=present || state=missing
  fi
  echo "$name=$state"
done
[[ -n "$backup_dir" && -d "$backup_dir" ]] && echo backup=present || echo backup=missing

python3 - "$platform" "$alpha_state" "$HOME" <<'PY'
import collections, hashlib, json, pathlib, sys, urllib.request
platform, state_dir, home = sys.argv[1:]
home = pathlib.Path(home)
state_dir = pathlib.Path(state_dir)
for label, path in (("claude", home / ".claude/settings.json"),
                    ("codex", home / ".codex/hooks.json")):
    try:
        data = json.loads(path.read_text())
        if not isinstance(data, dict) or not isinstance(data.get("hooks", {}), dict):
            raise ValueError("invalid hook configuration")
        commands = [hook.get("command", "") for groups in data.get("hooks", {}).values()
                    for group in groups for hook in group.get("hooks", [])]
        def classify(command):
            if not isinstance(command, str) or not command:
                return None
            if command[0] in ("'", '"'):
                closing = command.find(command[0], 1)
                if closing < 0:
                    return None
                executable = command[1:closing]
                args = command[closing + 1:].strip().split()
            else:
                words = command.split()
                if not words:
                    return None
                executable, args = words[0], words[1:]
            if not args or args[0] not in ("claude-question-hook", "claude-session-hook",
                                           "claude-stop-hook", "codex-stop-hook"):
                return None
            if platform == "mac":
                alpha_app = "Agent Relay Alpha.app/Contents/Helpers/Agent Relay Alpha Helper"
                prod_app = "Agent Relay.app/Contents/Helpers/Agent Relay Helper"
                if executable in ("/Applications/" + alpha_app, str(home / "Applications" / alpha_app)):
                    return "alpha"
                if executable in ("/Applications/" + prod_app, str(home / "Applications" / prod_app)):
                    return "prod"
            else:
                alpha_executable = str(home / (".local/lib/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"
                                              if platform == "linux-desktop" else
                                              ".local/opt/agent-relay-alpha/2026.12.1/usr/lib/agent-relay/agent-relay-probe"))
                prod_executable = (str(home / ".local/lib/agent-relay/dev-unified-chat/agent-relay-probe")
                                   if platform == "linux-desktop" else "/usr/lib/agent-relay/agent-relay-probe")
                if executable == alpha_executable:
                    return "alpha"
                alpha_profile = ("--profile=alpha" in args or
                                 any(args[index:index + 2] == ["--profile", "alpha"] for index in range(len(args) - 1)))
                alpha_socket = any("/agent-relay-alpha/relay.sock" in word for word in args)
                if executable == prod_executable and (alpha_profile or alpha_socket):
                    return "alpha"
                if executable == prod_executable:
                    return "prod"
            return None
        prod = sum(classify(command) == "prod" for command in commands)
        alpha = sum(classify(command) == "alpha" for command in commands)
        print(f"{label}_prod_hooks={prod}")
        print(f"{label}_alpha_hooks={alpha}")
    except (OSError, ValueError, TypeError, AttributeError):
        print(f"{label}_hooks=unavailable")
for name in ("claude_session_hook.alpha.desired", "codex_stop_hook.alpha.desired"):
    path = state_dir / name
    try:
        value = path.read_text().strip()
    except OSError:
        value = "unavailable"
    if value not in ("on", "off"):
        value = "unavailable"
    print(f"{name}={value}")
bindings = {}
for name in ("spawn-node.json", "spawn-node-claim.json"):
    path = state_dir / name
    try:
        data = json.loads(path.read_text())
        if not isinstance(data, dict):
            raise ValueError("invalid Alpha node binding")
        bindings[name] = data
        if name == "spawn-node.json":
            print("alpha_node_key_fingerprint=" + ("present" if data.get("workspace") else "unavailable"))
        else:
            print("alpha_cloud_workspace=" + str(data.get("workspaceID", "unavailable")))
    except (OSError, ValueError, TypeError, AttributeError):
        print(f"{name}=unavailable")
node = bindings.get("spawn-node.json") or {}
claim = bindings.get("spawn-node-claim.json") or {}
try:
    store = json.loads((state_dir / "injectable-agents.json").read_text())
except (OSError, ValueError, TypeError, AttributeError):
    store = {}
cloud = store.get("cloud") if isinstance(store, dict) and isinstance(store.get("cloud"), dict) else {}
key = cloud.get("key")
key_fingerprint = hashlib.sha256(key.encode()).digest()[:8].hex() if isinstance(key, str) and key else None
mapped = (bool(key_fingerprint) and bool(node) and bool(claim) and bool(node.get("nodeID")) and
          node.get("nodeID") == claim.get("nodeID") and
          node.get("workspace") == key_fingerprint and
          node.get("baseURL") == "https://cast.public-staging.agentrelay.com" and
          claim.get("workspaceID") == "c6f63f49-89fa-4364-8345-5abb6811f006" and
          claim.get("siteURL") == "https://app.public-staging.agentrelay.com")
print("alpha_node_claim_mapping=" + ("verified" if mapped else "mismatch_or_unavailable"))

# Resolve the *credential* binding as well as the node claim. These can differ.
# Never print a key, response body, or registration metadata.
try:
    if not isinstance(store, dict) or not store:
        raise ValueError("Alpha store unavailable")
    base = "https://cast.public-staging.agentrelay.com"
    if cloud.get("baseURL") != base:
        raise ValueError("not the staging Relaycast base")
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, request, fp, code, message, headers, new_url):
            return None
    opener = urllib.request.build_opener(NoRedirect())
    def workspace_for(key):
        if not isinstance(key, str) or not key:
            return "unavailable"
        request = urllib.request.Request(base + "/v1/workspace", headers={
            "Authorization": "Bearer " + key, "Accept": "application/json",
            "User-Agent": "AgentRelay/2026.12.1"})
        try:
            with opener.open(request, timeout=12) as response:
                return str(json.load(response).get("data", {}).get("id", "unavailable"))
        except Exception:
            return "unavailable"
    credential_workspace = workspace_for(cloud.get("key"))
    counts = collections.Counter()
    for registration in store.get("registrations", []):
        if registration.get("baseURL") != base:
            counts["non_staging_base"] += 1
        else:
            counts[workspace_for(registration.get("workspaceKey"))] += 1
    registration_counts = ",".join(f"{workspace}:{count}" for workspace, count in sorted(counts.items())) or "none"
    print("alpha_credential_workspace=" + credential_workspace)
    print("alpha_registration_workspace_counts=" +
          registration_counts)
except (OSError, ValueError, TypeError, AttributeError):
    print("alpha_credential_workspace=unavailable")
    print("alpha_registration_workspace_counts=unavailable")
PY

# Session sockets may refuse a non-agent SSM/SSH shell. Report that gate without
# printing the socket's error payload or any account details.
for profile in prod alpha; do
  probe_var="${profile}_probe"
  socket_var="${profile}_socket"
  probe=${!probe_var}
  socket=${!socket_var}
  if [[ -x "$probe" && -S "$socket" ]] &&
     "$probe" socket-request --socket "$socket" --method GET --path /setup/status --json 2>/dev/null |
       python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("ok"); p=sys.argv[1]; print(p+"_cloud_workspace="+str(d["data"].get("workspace",{}).get("id","unavailable"))); print(p+"_relaycast_status="+str(d["data"].get("relaycast","unavailable")))' "$profile" 2>/dev/null; then
    :
  else
    echo "${profile}_session_status=unavailable_from_shell"
  fi
done
