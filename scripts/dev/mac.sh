#!/bin/bash
# Apple Silicon builds for the two non-production sites in docs/how-to-develop.md.
set -euo pipefail
cd "$(dirname "$0")/../../../relay-app" || { echo 'Clone relay-app beside infra first.' >&2; exit 1; }
[[ "$(uname -sm)" == "Darwin arm64" ]] || { echo 'Requires an Apple Silicon Mac.' >&2; exit 1; }
export PATH="/opt/homebrew/opt/rustup/bin:$PATH"
unset CARGO_BUILD_TARGET AGENT_RELAY_POSTHOG_API_KEY AGENT_RELAY_POSTHOG_HOST
source scripts/site-origin.sh
usage() { echo "Usage: ./scripts/dev/mac.sh staging|local [open|ui|full|build|check|swift-build]" >&2; exit 2; }
[[ $# -le 2 ]] || usage
case "${1:-}" in
  staging)
    site=https://app.public-staging.agentrelay.com
    scheme=agentrelay-stage-dev
    name='Agent Relay Stage Dev'
    identifier=com.agentrelay.desktop.stagedev
    profile=(--site-url "$site" --releases-repository AgentWorkforce/relay-app --asset-prefix Desktop-stagedev)
    ;;
  local)
    site=http://localhost:3100
    scheme=agentrelay-lab
    name='Agent Relay Lab'
    identifier=com.agentrelay.desktop.lab
    profile=(--dev-site-url "$site")
    ;;
  *) usage ;;
esac
action=${2:-open}
case "$action" in open|ui|full|build|check|swift-build) ;; *) usage ;; esac
app="$HOME/Applications/$name.app"
fail() { echo "$*" >&2; exit 1; }
verify_identity() {
  local bundle="$1" info="$1/Contents/Info.plist" agent="$1/Contents/Library/LaunchAgents/$identifier.core.plist"
  [[ ! -L "$bundle" && -f "$info" && -f "$agent" ]] || fail "Missing or unexpected app at $bundle"
  [[ "$(plutil -extract CFBundleIdentifier raw "$info")" == "$identifier" ]] || fail 'Unexpected bundle ID'
  [[ "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$info")" == "$scheme" ]] || fail 'Unexpected link scheme'
  [[ "$(cat "$bundle/Contents/Resources/site-url.txt")" == "$site" ]] || fail 'Unexpected app site'
  [[ "$(plutil -extract Label raw "$agent")" == "$identifier.core" ]] || fail 'Unexpected service label'
  [[ "$(plutil -extract ProgramArguments.3 raw "$agent")" == "core.$identifier.sock" ]] || fail 'Unexpected socket'
  [[ "$(plutil -extract ProgramArguments.5 raw "$agent")" == "$identifier" ]] || fail 'Unexpected data directory'
  for plist in "$info" "$agent"; do
    if plutil -extract AgentRelayProduct raw "$plist" >/dev/null 2>&1; then fail 'Refusing a takeover build'; fi
  done
}
verify_build() {
  verify_identity "$1"
  codesign --verify --deep --strict "$1"
  [[ "$(probe_help_site "$1/Contents/Helpers/$name Helper")" == "$site" ]] || fail 'Unexpected helper site'
  echo "Verified $name ($identifier) → $site"
}
if [[ "$action" == check ]]; then verify_build "$app"; exit 0; fi
if [[ ! -e "$app" && ! -L "$app" ]]; then
  # Mirror the native debug helper build in dev-reload.sh and record its
  # actual site, scheme and version for build-app.sh's packaging checks.
  built_in_from "$site" "$scheme"
  cargo build --locked --manifest-path desktop-core/Cargo.toml --target-dir target --bin agent-relay-desktop-probe
  work="$(mktemp -d "${TMPDIR:-/tmp}/relay-mac.XXXXXXXX")"
  trap 'rm -rf "$work"' EXIT
  probe="$work/probe"
  mkdir -p "$probe" "$HOME/Applications"
  install -m 755 target/debug/agent-relay-desktop-probe "$probe/agent-relay-probe"
  [[ "$(probe_help_site "$probe/agent-relay-probe")" == "$site" ]] || fail 'Helper site mismatch'
  record_built_in "$probe" probe
  (cd "$probe" && shasum -a 256 agent-relay-probe > agent-relay-probe.sha256)
  "$probe/agent-relay-probe" --version | sed 's/^agent-relay-probe //' > "$probe/probe-version.txt"
  bash scripts/build-app.sh --debug --coexist --arch arm64 --version 0.0.0 --out "$work" --probe "$probe" \
    --product-name "$name" --bundle-id "$identifier" --url-scheme "$scheme" "${profile[@]}"
  verify_build "$work/$name.app"
  [[ ! -e "$app" && ! -L "$app" ]] || fail 'Destination now exists'
  mv -n "$work/$name.app" "$app"
  echo "Installed $app"
elif [[ "$action" != open ]]; then
  verify_build "$app"
  if ps -axo comm= | grep -Fx "$app/Contents/MacOS/RelayDesktop" >/dev/null; then
    fail "Quit only $name with Command-Q first. Its core can stay running."
  fi
  flags=(--arch arm64 --app "$app")
  case "$action" in ui|swift-build) flags+=(--swift-only) ;; esac
  bash scripts/dev-reload.sh "${flags[@]}"
fi
verify_build "$app"
case "$action" in
  build|swift-build) exit 0 ;;
  *) open "$app" --args -automaticallyChecksForAppUpdates NO ;;
esac
