#!/bin/bash
# CLI only. This never signs in, reads credentials or creates a Neon API key.
set -euo pipefail
NEONCTL_VERSION=9.10.0
case "${1:-plan}" in
  plan)
    printf '%s\n' "Install neonctl@$NEONCTL_VERSION (neon and neonctl commands); leave authentication unconfigured."
    ;;
  install)
    installed=$(npm ls --global --depth=0 --json neonctl 2>/dev/null | jq -r '.dependencies.neonctl.version // empty' || true)
    if [ "$installed" != "$NEONCTL_VERSION" ]; then
      npm install --global --ignore-scripts --no-audit --no-fund "neonctl@$NEONCTL_VERSION"
    fi
    neonctl --version
    neon --version
    ;;
  *) echo 'usage: install-neon-cli.sh plan|install' >&2; exit 2 ;;
esac
