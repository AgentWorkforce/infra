#!/usr/bin/env bash
# Only the API may receive the signing key. Compare the complete Job, including its identity.
set -euo pipefail
cd "$(dirname "$0")/../.."
render() {
  helm template ci charts/relay-control -n ci -f charts/relay-control/ci/default-values.yaml "$@"
}
key=secretKeys.delegationSigningKey=delegation-signing-key
off=$(render)
# --reuse-values can supply the old chart defaults without the new field.
# Model that offline by removing it from the defaults of a temporary chart.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R charts/relay-control "$work/"
yq -i 'del(.secretKeys.delegationSigningKey)' "$work/relay-control/values.yaml"
upgrade=$(helm template ci "$work/relay-control" -n ci --is-upgrade -f charts/relay-control/ci/default-values.yaml)
[[ "$upgrade" == "$off" ]]
unset_key=$(render --is-upgrade --set secretKeys.delegationSigningKey=null)
[[ "$unset_key" == "$off" ]]
for invalid in false 0; do
  if out=$(render --set "secretKeys.delegationSigningKey=$invalid" 2>&1); then exit 1; fi
  grep -q 'delegationSigningKey must be a Secret data key string' <<<"$out"
done
on=$(render --set "$key")
! grep -q SELFHOST_DELEGATION_SIGNING_KEY <<<"$off" || exit 1
[[ $(grep -c SELFHOST_DELEGATION_SIGNING_KEY <<<"$on") == 1 ]]
ref=$(yq -N 'select(.kind == "Deployment") | .spec.template.spec.containers[] |
  select(.name == "api") | .env[] | select(.name == "SELFHOST_DELEGATION_SIGNING_KEY") |
  .valueFrom.secretKeyRef | .name + "/" + .key' <<<"$on")
[[ "$ref" == relay-cloud-api/delegation-signing-key ]]
jobs=$(yq 'select(.kind == "Job")' <<<"$off")
[[ -n "$jobs" && "$jobs" == "$(yq 'select(.kind == "Job")' <<<"$on")" ]]
for name in SELFHOST_DELEGATION_SIGNING_KEY SELFHOST_DELEGATION_SIGNING_KEY_FILE; do
  if out=$(render --set "extraEnv[0].name=$name,extraEnv[0].valueFrom.secretKeyRef.name=other,extraEnv[0].valueFrom.secretKeyRef.key=other" 2>&1); then exit 1; fi
  grep -q "$name is managed" <<<"$out"
done
if out=$(render --set "$key" --set 'extraEnv[0].name=ALIAS,extraEnv[0].valueFrom.secretKeyRef.name=relay-cloud-api,extraEnv[0].valueFrom.secretKeyRef.key=delegation-signing-key' 2>&1); then exit 1; fi
grep -q 'must not reference the API-only' <<<"$out"
