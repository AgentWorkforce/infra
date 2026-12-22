#!/bin/bash
# Run as the trusted GitHub operator on macOS, outside the runner accounts.
set -euo pipefail
cd "$(dirname "$0")"
label=com.agentworkforce.mini-idle
domain=gui/$(id -u)
plist=$HOME/Library/LaunchAgents/$label.plist
dir=$HOME/.local/share/relay-ci
case ${1:-} in
  --stop)
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist"
    exit ;;
  --install) ;;
  *) echo "usage: $0 --install | --stop" >&2; exit 64 ;;
esac
[ "$(id -u)" != 0 ]
gh auth status --hostname github.com >/dev/null
mkdir -p "$dir" "$HOME/Library/LaunchAgents"
install -m 700 report-idle.sh sf-ready.py clean-offline.py "$dir/"
python3 - "$label" "$dir" "$(dirname "$(command -v gh)")" "$plist" <<'PY'
import plistlib,sys
label,d,bin_dir,plist=sys.argv[1:]
with open(plist,"wb") as f:
    plistlib.dump(dict(Label=label, ProgramArguments=[d+"/report-idle.sh","--publish","--prune"],
        WorkingDirectory=d, StartInterval=60, RunAtLoad=True,
        EnvironmentVariables=dict(PATH=bin_dir+":/usr/bin:/bin:/usr/sbin:/sbin",
                                  GH_PROMPT_DISABLED="1")),f)
PY
plutil -lint "$plist"
launchctl bootout "$domain/$label" 2>/dev/null || true
launchctl bootstrap "$domain" "$plist"
