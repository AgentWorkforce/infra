#!/usr/bin/env bash
# Build the Windows allowlist for IT: SHA-256 of each Setup.exe and of every
# .exe and .dll the installer puts on disk.
#
#   bash windows-allowlist.sh <build dir> > windows-allowlist.csv
#
# <build dir> holds windows-x64/ and/or windows-arm64/, each with the
# *-Setup.exe and the *-Windows-<arch>.zip from the same release run. The
# installer (relay-app windows/installer/AgentRelay.iss) packs the
# AgentRelay-Windows-<arch> tree that the zip holds, into
# %LOCALAPPDATA%\Programs\AgentRelay\<version>\AgentRelay-Windows-<arch>\.
set -euo pipefail
DIR="${1:?usage: bash windows-allowlist.sh <build dir>}"
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
echo "arch,kind,file,sha256"
found=0
for arch in x64 arm64; do
  d="$DIR/windows-$arch"; [[ -d "$d" ]] || continue
  setup="$(ls "$d"/*-Windows-"$arch"-Setup.exe 2>/dev/null | head -n1 || true)"
  zip="$(ls "$d"/*-Windows-"$arch".zip 2>/dev/null | head -n1 || true)"
  [[ -n "$setup" && -n "$zip" ]] || { echo "windows-$arch: need both the Setup.exe and the .zip" >&2; exit 1; }
  found=1
  echo "$arch,installer,$(basename "$setup"),$(sha "$setup")"
  mkdir -p "$T/$arch"; unzip -q "$zip" -d "$T/$arch"
  ( cd "$T/$arch" && find . -type f \( -iname '*.exe' -o -iname '*.dll' \) | LC_ALL=C sort ) |
  while read -r f; do
    rel="${f#./}"; printf '%s,installed,%s,%s\n' "$arch" "${rel//\//\\}" "$(sha "$T/$arch/$f")"
  done
done
(( found )) || { echo "no windows-x64/ or windows-arm64/ under $DIR" >&2; exit 1; }
