#!/usr/bin/env bash
# Probe the Cloudflare Access invariant of a GCP edge (docs/gcp-install/CLOUDFLARE-ACCESS.md).
#
# Cloud Armor admits any request carrying cf-access-jwt-assertion (presence
# only). That is safe only while Cloudflare Access enforces first on every path
# the header opens, and any Access Bypass is limited to vendor source ranges.
# Run this from a machine that is NOT in a vendor range and NOT enrolled in
# WARP, after every edge or Access change. Every line must say "ok".
#
#   probe-access-invariant.sh --app-host H --api-host H --cast-host H --history-host H \
#       [--lb-ip IP] [--secret-cmd 'gcloud secrets versions access latest --secret S --project P'] \
#       [--vendor-ip 160.79.104.10]
#
# 1. staff and staff-only routes, forged header: stopped by Access (302 to
#    *.cloudflareaccess.com), never reaching the origin.
# 2. vendor routes (self-hosted/edge-routes.json), forged header, non-vendor
#    source: stopped by Access too. A pass-through means the Bypass is
#    path-wide, so the header is forgeable there.
# 3. with --lb-ip: direct to the load balancer, spoofing a vendor
#    CF-Connecting-IP plus a forged header: 403 without the origin secret and,
#    with --secret-cmd (the value is never printed), 403 with it, because the
#    connection is not from Cloudflare's network.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
app="" api="" cast="" history="" lb="" secret_cmd="" vendor_ip="160.79.104.10"
while [ $# -gt 0 ]; do
  case "$1" in
    --app-host) app="$2"; shift 2;;
    --api-host) api="$2"; shift 2;;
    --cast-host) cast="$2"; shift 2;;
    --history-host) history="$2"; shift 2;;
    --lb-ip) lb="$2"; shift 2;;
    --secret-cmd) secret_cmd="$2"; shift 2;;
    --vendor-ip) vendor_ip="$2"; shift 2;;
    *) echo "unknown argument: $1" >&2; exit 2;;
  esac
done
if [ -z "$app" ] || [ -z "$api" ] || [ -z "$cast" ] || [ -z "$history" ]; then
  echo "usage: $0 --app-host H --api-host H --cast-host H --history-host H [--lb-ip IP] [--secret-cmd CMD] [--vendor-ip IP]" >&2
  exit 2
fi
routes() { python3 "$here/edge-routes.py" probe-paths --kind "$1" --api-host "$api" --history-host "$history"; }
fail=0
staff=(
  "$app/" "$app/login" "$app/cloud/api/v1/me" "$app/mcp"
  "$api/" "$api/api/v1/auth/password/login" "$api/readyz"
  "$cast/" "$cast/v1/agents"
)
while IFS= read -r u; do staff+=("$u"); done < <(routes staff)
vendor=()
while IFS= read -r u; do vendor+=("$u"); done < <(routes vendor)
[ "${#vendor[@]}" -gt 0 ] || { echo "FAIL  no vendor routes rendered from the registry"; exit 1; }

access_stops() {
  local r
  r="$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 -H 'cf-access-jwt-assertion: forged' "https://$1")"
  case "$r" in 302\ https://*.cloudflareaccess.com/*) return 0;; *) echo "${r%% *}"; return 1;; esac
}
for u in "${staff[@]}"; do
  if c="$(access_stops "$u")"; then echo "ok    staff  $u  (Access)"; else echo "FAIL  staff  $u  -> $c (forged header not stopped by Access)"; fail=1; fi
done
for u in "${vendor[@]}"; do
  if c="$(access_stops "$u")"; then echo "ok    vendor $u  (Access, for non-vendor sources)"; else echo "FAIL  vendor $u  -> $c (Access bypassed for a non-vendor source: header forgeable)"; fail=1; fi
done

if [ -n "$lb" ]; then
  for h in "${vendor[0]}" "${vendor[${#vendor[@]}-1]}" "$app/"; do
    host="${h%%/*}"
    c="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$host:443:$lb" -H "CF-Connecting-IP: $vendor_ip" -H 'cf-access-jwt-assertion: forged' "https://$h")"
    if [ "$c" = 403 ]; then echo "ok    direct $h  no secret -> 403"; else echo "FAIL  direct $h  no secret -> $c"; fail=1; fi
    if [ -n "$secret_cmd" ]; then
      sec="$(bash -c "$secret_cmd" 2>/dev/null)"
      if [ -z "$sec" ]; then echo "FAIL  direct $h  --secret-cmd printed nothing"; fail=1; continue; fi
      c="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$host:443:$lb" -H "x-origin-auth: $sec" -H "CF-Connecting-IP: $vendor_ip" -H 'cf-access-jwt-assertion: forged' "https://$h")"
      unset sec
      if [ "$c" = 403 ]; then echo "ok    direct $h  with secret -> 403 (not from Cloudflare's network)"; else echo "FAIL  direct $h  with secret -> $c"; fail=1; fi
    fi
  done
fi
exit $fail
