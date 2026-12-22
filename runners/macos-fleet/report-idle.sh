#!/bin/bash
# Run every minute from the trusted operator machine, never inside CI.
# Default is read-only. No GitHub credentials are copied to the runners.
set -euo pipefail
case ${1:-} in ''|--publish) ;; *) exit 64 ;; esac
failed=0
for repo in AgentWorkforce/relay-app AgentWorkforce/cloud; do
  # Cloud queries the broker directly. Never write Cloud variables here.
  if [[ ${1:-} == --publish && $repo == AgentWorkforce/cloud ]]; then continue; fi
  observed=$(date +%s)
  if [[ $repo == AgentWorkforce/relay-app ]]; then
    if ! n=$(gh api "repos/$repo/actions/runners?per_page=100" --paginate --slurp |
        python3 "$(dirname "$0")/sf-ready.py"); then
      echo "$repo readiness unavailable, withholding capacity" >&2
      n=0
    fi
  elif ! n=$(gh api "repos/$repo/actions/runners?per_page=100" --paginate --jq \
      '[.runners[] | select(.status == "online" and .busy == false and any(.labels[]; .name == "dogpatch-mini-cloud"))] | length' | awk '{n += $1} END {print n+0}'); then
    echo "$repo unavailable, letting last observation expire" >&2
    continue
  fi
  echo "$repo idle=$n"
  if [ "${1:-}" = --publish ]; then
    if [ "$n" -gt 0 ]; then
      if ! gh variable set CI_MINI_IDLE_AT --repo "$repo" --body "$observed"; then
        echo "$repo idle publication failed" >&2
        failed=1
      fi
    elif gh variable list --repo "$repo" --json name --jq '.[].name' | grep -qx CI_MINI_IDLE_AT; then
      if ! gh variable delete CI_MINI_IDLE_AT --repo "$repo"; then
        echo "$repo idle removal failed" >&2
        failed=1
      fi
    fi
  fi
done
# Run after both observations so an API error cannot suppress capacity.
if [ "${1:-}" = --publish ] && [ "${2:-}" = --prune ]; then
  "$(dirname "$0")/clean-offline.py" --apply
fi
exit "$failed"
