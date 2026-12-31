#!/bin/bash
# Run as the CI operator. Install only the pinned, root-owned helper.
set -euo pipefail
cd "$(dirname "$0")"
case "$(scutil --get LocalHostName)" in SF-Mac-Mini|dogpatch-mini) ;; *) exit 64 ;; esac
[[ "$(id -u)" != 0 && "$(uname -m)" == arm64 ]]
expected=2ea5572268f814317bc3944d1352032f1f4dafe00bfe453eefc64e9dc32627a3
group=relayci_net
base=/Library/PrivilegedHelperTools/com.agentworkforce.relayci
helper="$base/softnet"
[[ ! -L "$base" && ! -L "$helper" ]]
echo "$expected  isolation/softnet" | shasum -a 256 -c -
codesign --verify --arch arm64 isolation/softnet
sudo -v
if ! dscl . -read "/Groups/$group" >/dev/null 2>&1; then
  sudo dseditgroup -o create "$group"
fi
sudo dseditgroup -o edit -a "$(id -un)" -t user "$group"
sudo install -d -o root -g wheel -m 755 "$base"
tmp=$(sudo mktemp "$base/stage.XXXXXXXX")
trap 'sudo rm -f "$tmp"' EXIT
sudo install -o root -g "$group" -m 0400 isolation/softnet "$tmp"
echo "$expected  $tmp" | sudo shasum -a 256 -c -
sudo chmod 4750 "$tmp"
sudo mv -f "$tmp" "$helper"
trap - EXIT
echo "Pinned Softnet installed. Reconnect before testing."
