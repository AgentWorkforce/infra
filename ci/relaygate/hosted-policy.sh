#!/usr/bin/env bash
# Gate-only examples admit hosted MCP participants (relay-control 0.5.36 and
# later enrol ChatGPT, Grok Bot, Muse, Cursor cloud and other MCP clients at
# relaygate as relay_hosted; relaygate fails closed without a rule whose kinds
# lists "hosted"). For each gate-only profile this renders the relaygate policy
# ConfigMap the chart would ship and checks:
#   - a controlPrincipals rule with kinds [hosted] and a clients list exists,
#     its gid is a declared group, and a ceiling keeps that group out of gid 22;
#   - the relaygate image that profile deploys (its relaygate.image.digest, else
#     the chart default) accepts the rendered policy with its own parsePolicy;
#   - the chart default image refuses two broken controls (clients without
#     hosted, an unknown client), so the check is not vacuous.
# The image check needs docker; without it (RELAYGATE_POLICY_IMAGE_CHECK=0) only
# the render checks run.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail=0
digests=()
err() { echo "hosted-policy: $*" >&2; fail=1; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
default_digest=$(yq '.image.digest' charts/relaygate/values.yaml)
image_check=${RELAYGATE_POLICY_IMAGE_CHECK:-1}

parse() { # digest policy.json -> 0 accepted, 1 refused (message on stdout)
  docker run --rm -i --network none --entrypoint node "ghcr.io/agentworkforce/relaygate@$1" --input-type=module -e '
    import { parsePolicy } from "/app/dist/policy.js";
    let s = ""; for await (const c of process.stdin) s += c;
    try { parsePolicy(JSON.parse(s)); console.log("accepted"); }
    catch (e) { console.log(String(e.message).split("\n")[0]); process.exit(1); }' < "$2"
}

for f in charts/agent-relay/ci/gate-only-values.yaml \
         charts/agent-relay/values-eks-relaygate.yaml \
         charts/agent-relay/values-gcp-relaygate.yaml; do
  name=$(basename "$f" .yaml)
  # The image this profile deploys: its relaygate.image.digest, else the chart default.
  digest=$(yq ".relaygate.image.digest // \"$default_digest\"" "$f")
  digests+=("$digest")
  yq '.relaygate' "$f" > "$tmp/$name.values.yaml"
  if ! helm template ci charts/relaygate -f "$tmp/$name.values.yaml" > "$tmp/$name.out" 2> "$tmp/$name.err"; then
    err "$f: relaygate chart did not render: $(head -3 "$tmp/$name.err")"; continue
  fi
  yq 'select(.kind == "ConfigMap") | select(.data | has("policy.json")) | .data["policy.json"]' "$tmp/$name.out" > "$tmp/$name.json"
  jq -e . "$tmp/$name.json" >/dev/null || { err "$f: no policy.json rendered"; continue; }
  jq -e '
    [.groups[].gid] as $gids | (.ceilings // []) as $ceilings
    | [.controlPrincipals[] | select((.match.kinds // []) | index("hosted")) | select((.match.clients // []) | length > 0)] as $hosted
    | ($hosted | length) > 0
      and all($hosted[]; .gid as $g | ($gids | index($g)) != null
        and any($ceilings[]; .gid == $g and (.never | index(22)) != null))' "$tmp/$name.json" >/dev/null \
    || err "$f: needs a controlPrincipals rule with kinds [hosted] and clients, in a declared group with a ceiling against gid 22"
  if [ "$image_check" = 1 ]; then
    out=$(parse "$digest" "$tmp/$name.json") || err "$f: relaygate $digest refused the policy: $out"
  fi
done

if [ "$image_check" = 1 ]; then
  src="$tmp/gate-only-values.json"
  jq '(.controlPrincipals[] | select(.match.kinds // [] | index("hosted")) | .match.kinds) = ["device"]' "$src" > "$tmp/no-hosted.json"
  # A negative control must be a real refusal (exit 1); a docker or pull error is not.
  refused() { # label policy.json
    local rc=0; parse "$default_digest" "$2" >/dev/null || rc=$?
    case $rc in
      1) ;;
      0) err "control: $1 was accepted" ;;
      *) err "control: $1: relaygate parse did not run (exit $rc)" ;;
    esac
  }
  refused "clients without kinds hosted" "$tmp/no-hosted.json"
  jq '(.controlPrincipals[] | select(.match.kinds // [] | index("hosted")) | .match.clients) = ["bogus"]' "$src" > "$tmp/bad-client.json"
  refused "an unknown client" "$tmp/bad-client.json"
fi

note=""; [ "$image_check" = 1 ] && note=", parsed by relaygate $(printf '%s\n' "${digests[@]}" | sort -u | cut -c8-19 | paste -sd, -)"
[ "$fail" = 0 ] && echo "relaygate hosted-participant policy: OK (3 gate-only profiles$note)"
exit "$fail"
