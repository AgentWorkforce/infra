#!/bin/bash
# Pinned official standalone CLI. Does not log in or install credentials.
set -euo pipefail
version=3.4.0
destination=${SUPABASE_INSTALL_DIR:-/usr/local/bin}
if [ "$("$destination/supabase" --version 2>/dev/null || true)" = "$version" ]; then
  exit 0
fi
[ "$(uname -s)" = Linux ] || { echo 'supabase-install: this installer requires Linux' >&2; exit 2; }
case "$(uname -m)" in
  x86_64) arch=amd64; sha=d82f8fc8a1611c45b9422b10378f61df614325f7e25624acda3704544513d6ac ;;
  aarch64|arm64) arch=arm64; sha=35f211ede3b4b6ae479cb6aaf6f323dbf56f7268dab503cf4f549b2973580402 ;;
  *) echo 'supabase-install: unsupported architecture' >&2; exit 2 ;;
esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
archive="supabase_${version}_linux_${arch}.tar.gz"
curl -fsSL --proto '=https' --tlsv1.2 "https://github.com/supabase/cli/releases/download/v$version/$archive" -o "$tmp/$archive"
printf '%s  %s\n' "$sha" "$tmp/$archive" | sha256sum -c - >/dev/null
tar -xzf "$tmp/$archive" -C "$tmp" supabase
install -d -m 0755 "$destination"
install -m 0755 "$tmp/supabase" "$destination/supabase"
[ "$("$destination/supabase" --version)" = "$version" ]
