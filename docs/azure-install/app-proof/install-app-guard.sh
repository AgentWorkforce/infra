#!/usr/bin/env bash
# Run only after Root review, from a protected checkout of the reviewed SHA.
set -euo pipefail
[[ $EUID == 0 && $# == 2 && $1 =~ ^araz[0-9]{10}[a-f0-9]{4}$ && $2 =~ ^[0-9a-f]{40}$ ]]
run=$1
sha=$2
src=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$src" rev-parse --show-toplevel)
rel=$(realpath --relative-to="$repo" "$src")
dest="/usr/local/libexec/azure-app-proof/$run"
unit="azure-app-proof-$run"
[[ ! -e $dest && ! -e /etc/systemd/system/$unit.service && ! -e /etc/systemd/system/$unit.timer ]]
umask 077
install -d -m 0700 /usr/local/libexec/azure-app-proof
mkdir -m 0700 "$dest"
for file in app_cleanup.py guard.py create_app.py bind_template.py cluster.json static_storage.py static_site.py; do
  git -C "$repo" show "$sha:$rel/$file" > "$dest/$file"
done
/usr/bin/python3 -I -B "$dest/app_cleanup.py" intent "$run"
start=$(jq -er '.started | numbers' "/var/lib/azure-app-proof/$run/create-intent")
# Separate calendar events retry even when a required unit failed before ExecStart.
# Persistent timers coalesce missed events into an immediate activation on boot.

cat > "/etc/systemd/system/$unit.service" <<EOF
[Unit]
ConditionPathExists=!/var/lib/azure-app-proof/$run/complete
Requires=azure-broker-hydrate.service
Wants=network-online.target
After=network-online.target azure-broker-hydrate.service

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I -B $dest/app_cleanup.py apply $run
TimeoutStartSec=2h
UMask=0077
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/azure-app-proof/$run
PrivateTmp=yes
EOF
cat > "/etc/systemd/system/$unit.timer" <<EOF
[Timer]
$(for offset in {0..12}; do date -u -d "@$((start+21600+600*offset))" '+OnCalendar=%Y-%m-%d %H:%M:%S UTC'; done)
Unit=$unit.service
Persistent=true
AccuracySec=1s
[Install]
WantedBy=timers.target
EOF
systemd-analyze verify "/etc/systemd/system/$unit.service" "/etc/systemd/system/$unit.timer"
systemctl daemon-reload
systemctl enable --now "$unit.timer"
systemctl is-active --quiet "$unit.timer"
systemctl is-enabled --quiet "$unit.timer"
[[ $(systemctl show "$unit.timer" -p Unit --value) == "$unit.service" ]]
[[ $(systemctl show "$unit.timer" -p Persistent --value) == yes ]]
next=$(systemctl show "$unit.timer" -p NextElapseUSecRealtime --value)
[[ -n $next && $(date -d "$next" +%s) == "$((start+21600))" ]]
