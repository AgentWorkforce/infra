#!/usr/bin/env bash
# Only the API may receive the chat provider key. Compare the complete Job, including its identity.
set -euo pipefail
cd "$(dirname "$0")/../.."
render() {
  helm template ci charts/relay-control -n ci -f charts/relay-control/ci/default-values.yaml "$@"
}
key=secretKeys.skipChatKey=skip-chat-key
off=$(render)
# --reuse-values can supply the old chart defaults without the new field.
# Model that offline by removing it from the defaults of a temporary chart.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R charts/relay-control "$work/"
yq -i 'del(.secretKeys.skipChatKey)' "$work/relay-control/values.yaml"
upgrade=$(helm template ci "$work/relay-control" -n ci --is-upgrade -f charts/relay-control/ci/default-values.yaml)
[[ "$upgrade" == "$off" ]]
unset_key=$(render --is-upgrade --set secretKeys.skipChatKey=null)
[[ "$unset_key" == "$off" ]]
for invalid in false 0; do
  if out=$(render --set "secretKeys.skipChatKey=$invalid" 2>&1); then exit 1; fi
  grep -q 'skipChatKey must be a Secret data key string' <<<"$out"
done
on=$(render --set "$key")
! grep -q SELFHOST_SKIP_CHAT_KEY <<<"$off" || exit 1
[[ $(grep -c SELFHOST_SKIP_CHAT_KEY <<<"$on") == 1 ]]
ref=$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[] |
  select(.name == "api") | .env[] | select(.name == "SELFHOST_SKIP_CHAT_KEY") |
  .valueFrom.secretKeyRef | .name + "/" + .key' <<<"$on")
[[ "$ref" == relay-cloud-api/skip-chat-key ]]
jobs=$(yq 'select(.kind == "Job")' <<<"$off")
[[ -n "$jobs" && "$jobs" == "$(yq 'select(.kind == "Job")' <<<"$on")" ]]
for name in SELFHOST_SKIP_CHAT_KEY SELFHOST_SKIP_CHAT_KEY_FILE; do
  if out=$(render --set "extraEnv[0].name=$name,extraEnv[0].valueFrom.secretKeyRef.name=other,extraEnv[0].valueFrom.secretKeyRef.key=other" 2>&1); then exit 1; fi
  grep -q "$name is managed" <<<"$out"
done
if out=$(render --set "$key" --set 'extraEnv[0].name=ALIAS,extraEnv[0].valueFrom.secretKeyRef.name=relay-cloud-api,extraEnv[0].valueFrom.secretKeyRef.key=skip-chat-key' 2>&1); then exit 1; fi
grep -q 'must not reference the API-only' <<<"$out"

# The shared database rule stays intact. Only the API gets provider HTTPS.
restricted=(--set networkPolicy.allowAllEgress=false --set 'networkPolicy.additionalEgress[0].to[0].ipBlock.cidr=192.0.2.8/32')
before=$(render "${restricted[@]}")
if out=$(render "${restricted[@]}" --set "$key" 2>&1); then exit 1; fi
grep -q networkPolicy.skipChatCidrs <<<"$out"
for invalid in '["2001:db8::/129"]' '["999.999.999.999/32"]' '["1.2.3/24"]' '["12345::/32"]' '["1::2::3/64"]' '["1:2:3/64"]' '["1:2:3:4:5:6:7:8::/64"]' '[]' '["0.0.0.0/0"]' '["::/0"]' '[""]' '["api.anthropic.com"]' '[{}]' '"bad"'; do
  if out=$(render "${restricted[@]}" --set "$key" --set-json "networkPolicy.skipChatCidrs=$invalid" 2>&1); then exit 1; fi
  grep -q 'networkPolicy.skipChatCidrs' <<<"$out"
done
provider=(--set-json 'networkPolicy.skipChatCidrs=["198.51.100.10/32","2001:db8::/112"]')
[[ $(render "${restricted[@]}" "${provider[@]}") == "$before" ]]
[[ $(render --set "$key" "${provider[@]}") == "$on" ]]
after=$(render "${restricted[@]}" --set "$key" "${provider[@]}")
migration() { yq 'select(.kind == "Job" or (.kind == "NetworkPolicy" and .spec.podSelector.matchLabels."app.kubernetes.io/component" == "migration"))' ; }
[[ $(migration <<<"$before") == "$(migration <<<"$after")" ]]
[[ $(migration <<<"$after" | grep -c '^kind:') == 2 ]]
api_rules() { yq -o=json -I=0 'select(.kind == "NetworkPolicy" and .spec.podSelector.matchLabels."app.kubernetes.io/component" == "api") | .spec.egress'; }
jq -e --argjson before "$(api_rules <<<"$before")" '
  . == ($before + [{"to":[{"ipBlock":{"cidr":"198.51.100.10/32"}},{"ipBlock":{"cidr":"2001:db8::/112"}}],
                     "ports":[{"protocol":"TCP","port":443}]}])' <<<"$(api_rules <<<"$after")" >/dev/null
