#!/bin/bash
# Preserve the old service files and credential for rollback. No volume deletion.
set -euo pipefail
case "$(scutil --get LocalHostName)" in
  SF-Mac-Mini) slot=a ;;
  dogpatch-mini) slot=cloud ;;
  *) exit 64 ;;
esac
service="system/com.agentworkforce.fleet-runner.$slot"
if pgrep -u "ghrunner-$slot" >/dev/null; then echo 'Runner busy. Drain it first.'; exit 1; fi
sudo launchctl disable "$service"
if launchctl print "$service" >/dev/null 2>&1; then sudo launchctl bootout "$service"; fi
for ((i=0; i<60; i++)); do
  if ! launchctl print "$service" >/dev/null 2>&1; then echo "Retired $service"; exit 0; fi
  sleep 1
done
echo 'Timed out waiting for old service' >&2
exit 1
