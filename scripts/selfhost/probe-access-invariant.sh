#!/usr/bin/env bash
# Probe the Cloudflare Access invariant of a GCP edge (docs/gcp-install/CLOUDFLARE-ACCESS.md).
#
# Cloud Armor admits any request carrying cf-access-jwt-assertion (presence
# only). That is safe only while Cloudflare Access enforces first on every path
# the header opens, and any Access Bypass is limited to vendor source ranges.
# Run this from a machine that is NOT in a vendor range and NOT enrolled in
# WARP, after every edge or Access change. Every line must say "ok".
#
#   probe-access-invariant.sh --app-host H --api-host H --cast-host H --history-host H [--native] \
#       [--lb-ip IP --secret-cmd 'gcloud secrets versions access latest --secret S --project P' \
#        --origin-ca cloudflare-origin-ca-root.pem [--secret-header x-origin-auth]] [--vendor-ip 160.79.104.10]
#
# 1. staff and staff-only routes, forged header: stopped by Access (302 to
#    https://<team>.cloudflareaccess.com/, or Access's own 403 block page),
#    never reaching the origin.
# 2. vendor routes (self-hosted/edge-routes.json), each at its own path and a
#    child path, forged header, non-vendor source: stopped by Access too. A
#    pass-through means the Bypass is path-wide, so the header is forgeable.
# 3. with --lb-ip: direct to the load balancer on every host, spoofing a vendor
#    CF-Connecting-IP plus a forged header: 403 without the origin secret, and
#    403 with it (not from Cloudflare's network). The secret is read from
#    --secret-cmd, never printed or put on a command line, and sent only to a
#    certificate that verifies against --origin-ca (Cloudflare's Origin CA root).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
usage() {
  echo "usage: $0 --app-host H --api-host H --cast-host H --history-host H [--native]" >&2
  echo "          [--lb-ip IP --secret-cmd CMD --origin-ca PEM [--secret-header NAME]] [--vendor-ip IP]" >&2
  exit 2
}
app="" api="" cast="" history="" lb="" secret_cmd="" origin_ca="" secret_header="x-origin-auth"
vendor_ip="160.79.104.10" native=()
while [ $# -gt 0 ]; do
  case "$1" in
    --native) native=(--native); shift; continue;;
    --app-host|--api-host|--cast-host|--history-host|--lb-ip|--secret-cmd|--origin-ca|--secret-header|--vendor-ip)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "$1 needs a value" >&2; usage; };;
    *) echo "unknown argument: $1" >&2; usage;;
  esac
  case "$1" in
    --app-host) app="$2";; --api-host) api="$2";; --cast-host) cast="$2";; --history-host) history="$2";;
    --lb-ip) lb="$2";; --secret-cmd) secret_cmd="$2";; --origin-ca) origin_ca="$2";;
    --secret-header) secret_header="$2";; --vendor-ip) vendor_ip="$2";;
  esac
  shift 2
done
if [ -z "$app" ] || [ -z "$api" ] || [ -z "$cast" ] || [ -z "$history" ]; then usage; fi
if [ -n "$lb" ] && { [ -z "$secret_cmd" ] || [ ! -r "$origin_ca" ]; }; then
  echo "--lb-ip needs --secret-cmd and a readable --origin-ca: a direct check without the secret proves only half" >&2
  exit 2
fi
# ${native[@]+...}: an empty array under set -u aborts bash before 4.4 (macOS bash 3.2).
paths() { python3 "$here/edge-routes.py" probe-paths --kind "$1" --api-host "$api" --history-host "$history" ${native[@]+"${native[@]}"}; }
fail=0
staff=(
  "$app/" "$app/login" "$app/cloud/api/v1/me" "$app/mcp"
  "$api/" "$api/api/v1/auth/password/login" "$api/readyz"
  "$cast/" "$cast/v1/agents"
)
vendor=()
staff_out="$(paths staff)" || { echo "FAIL  edge-routes.py could not render the staff routes"; exit 1; }
vendor_out="$(paths vendor)" || { echo "FAIL  edge-routes.py could not render the vendor routes"; exit 1; }
[ -n "$staff_out" ] && [ -n "$vendor_out" ] || { echo "FAIL  no routes rendered from the registry"; exit 1; }
while IFS= read -r u; do staff+=("$u"); done <<<"$staff_out"
while IFS= read -r u; do vendor+=("$u"); done <<<"$vendor_out"

access_re='^302 https://[a-z0-9-]+\.cloudflareaccess\.com/'
access_stops() {
  local r
  r="$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 15 -H 'cf-access-jwt-assertion: forged' "https://$1")"
  [[ "$r" =~ $access_re ]] && return 0
  # An Access app whose only policy is a Bypass for other sources (the vendor
  # apps) refuses everyone else with its own 403 block page instead of a login
  # redirect. That is still Access stopping the request, not the origin.
  if [ "${r%% *}" = 403 ]; then
    local resp
    resp="$(curl -s -D - --max-time 15 -H 'cf-access-jwt-assertion: forged' "https://$1" | tr -d '\r')"
    if grep -qi '^server: cloudflare$' <<<"$resp" && grep -q '<title>[^<]*Cloudflare Access</title>' <<<"$resp"; then
      return 0
    fi
  fi
  echo "${r%% *}"; return 1
}
for u in "${staff[@]}"; do
  if c="$(access_stops "$u")"; then echo "ok    staff  $u  (Access)"; else echo "FAIL  staff  $u  -> $c (forged header not stopped by Access)"; fail=1; fi
done
for u in "${vendor[@]}"; do
  if c="$(access_stops "$u")"; then echo "ok    vendor $u  (Access, for non-vendor sources)"; else echo "FAIL  vendor $u  -> $c (Access bypassed for a non-vendor source: header forgeable)"; fail=1; fi
done

if [ -n "$lb" ]; then
  upload="$history/v1/ingest"; [ -n "${native[*]+x}" ] && [ "${#native[@]}" -gt 0 ] && upload="$history/v1/turns/batches"
  for h in "$app/" "$api/mcp" "$cast/" "$history/v1/sessions" "$upload"; do
    host="${h%%/*}"
    # Without the secret the certificate is irrelevant; -k only reaches the LB.
    c="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$host:443:$lb" -H "CF-Connecting-IP: $vendor_ip" -H 'cf-access-jwt-assertion: forged' "https://$h")"
    if [ "$c" = 403 ]; then echo "ok    direct $h  no secret -> 403"; else echo "FAIL  direct $h  no secret -> $c"; fail=1; fi
    sec="$(bash -c "$secret_cmd" 2>/dev/null)"
    if [ -z "$sec" ]; then echo "FAIL  direct $h  --secret-cmd printed nothing"; fail=1; continue; fi
    # The secret goes to curl on stdin (-K -), not argv, and only to a verified origin certificate.
    c="$(printf 'header = "%s: %s"\n' "$secret_header" "$sec" | curl -s -K - --cacert "$origin_ca" -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$host:443:$lb" -H "CF-Connecting-IP: $vendor_ip" -H 'cf-access-jwt-assertion: forged' "https://$h")"
    unset sec
    if [ "$c" = 403 ]; then echo "ok    direct $h  with secret -> 403 (not from Cloudflare's network)"; else echo "FAIL  direct $h  with secret -> $c"; fail=1; fi
  done
fi
exit $fail
