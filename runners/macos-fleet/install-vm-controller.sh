#!/bin/bash
# Install only on the trusted operator Mac. One LaunchAgent per host.
set -euo pipefail
cd "$(dirname "$0")"
host=${1:?supply sf-mini or dogpatch-mini}
case "$host" in sf-mini|dogpatch-mini) ;; *) exit 64 ;; esac
label="com.agentworkforce.vm-runner.$host"
dir="$HOME/.local/share/relay-ci"
plist="$HOME/Library/LaunchAgents/$label.plist"
domain=gui/$(id -u)
case ${2:-} in
  --stop)
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist"
    exit 0 ;;
  --install|--check) ;;
  *) exit 64 ;;
esac
umask 077
mkdir -p "$dir" "$HOME/Library/LaunchAgents"
config=$(mktemp)
trap 'rm -f "$config"' EXIT
python3 - "$config" "$label" "$dir" "$host" <<'PY'
import plistlib, sys
path, label, root, host = sys.argv[1:]
with open(path,"wb") as out:
    plistlib.dump(dict(Label=label, ProgramArguments=[sys.executable, root+"/vm-controller.py",host],
        WorkingDirectory=root, RunAtLoad=True, KeepAlive=True, ThrottleInterval=90,
        StandardOutPath="/dev/null", StandardErrorPath="/dev/null"),out)
PY
plutil -lint "$config"
[ "$2" = --install ] || exit 0
[ -s "$dir/$host.auth" ]
if launchctl print "$domain/$label" >/dev/null 2>&1; then echo 'Already loaded'; exit 1; fi
install -m 700 vm-controller.py "$dir/vm-controller.py"
install -m 600 "$config" "$plist"
launchctl bootstrap "$domain" "$plist"
