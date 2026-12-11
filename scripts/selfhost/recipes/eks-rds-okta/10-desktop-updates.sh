#!/usr/bin/env bash
# Provision and operate this deployment's private Desktop update feed.
#
# Customer-run commands (stock macOS bash 3.2 is supported):
#   bash 10-desktop-updates.sh setup
#   bash 10-desktop-updates.sh verify
#   bash 10-desktop-updates.sh print-key
#   bash 10-desktop-updates.sh publish 2026.12.1
#
# setup creates or verifies the KMS signing key and private S3 bucket, grants
# relay-control's EKS Pod Identity role access, configures relay-control,
# registers and binds the feed profile, and mints a publisher token only when
# this kit does not already hold one. The token is written mode 0600 under
# STATE_DIR and is never printed. publish verifies the GitHub attestation and
# checksums before it runs the attested operator and then verifies the feed's
# version listing.
usage() {
  cat <<'EOF'
usage:
  bash 10-desktop-updates.sh setup
  bash 10-desktop-updates.sh verify
  bash 10-desktop-updates.sh print-key
  bash 10-desktop-updates.sh publish <YYYY.M.N[-beta.N]>

setup finds the organization and workspace IDs itself and saves them to env.sh
(or set DESKTOP_FEED_ORG_ID and DESKTOP_FEED_WORKSPACE_ID there first).
Required in env.sh:
  DESKTOP_FEED_PROFILE=<feed profile id>   (lowercase letters and digits, from Agent Relay)
  DESKTOP_FEED_AWS_ACCOUNT_ID=<12 digits>  (the account that holds the key and bucket)
Required for publish:
  DESKTOP_FEED_PULL_REPOSITORY=owner/name
Optional: DESKTOP_FEED_KMS_KEY_ALIAS (default alias/agent-relay-desktop-feed-<profile>),
  DESKTOP_FEED_S3_BUCKET (default agent-relay-<account>-<region>-desktop-feed),
  DESKTOP_FEED_S3_PREFIX (default desktop-feed), DESKTOP_FEED_CONTROL_DEPLOYMENT
  (default relay-control), DESKTOP_FEED_CHART (default the public OCI chart).
EOF
  exit 1
}

[[ "${1:-}" != -h && "${1:-}" != --help ]] || usage
# shellcheck source=lib.sh
source "$(dirname "$0")/lib.sh"

PROFILE="${DESKTOP_FEED_PROFILE:-}"
[[ "$PROFILE" =~ ^[a-z0-9]{3,32}$ ]] || die "set DESKTOP_FEED_PROFILE in env.sh to this deployment's Desktop feed profile id (lowercase letters and digits; Agent Relay gives it to you)"
ASSET_PREFIX="Desktop-$PROFILE"
EXPECTED_ACCOUNT="${DESKTOP_FEED_AWS_ACCOUNT_ID:-}"
[[ "$EXPECTED_ACCOUNT" =~ ^[0-9]{12}$ ]] || die "set DESKTOP_FEED_AWS_ACCOUNT_ID in env.sh to the 12-digit AWS account that holds the feed key and bucket"
FEED_PREFIX="${DESKTOP_FEED_S3_PREFIX:-desktop-feed}"
KEY_ALIAS="${DESKTOP_FEED_KMS_KEY_ALIAS:-alias/agent-relay-desktop-feed-$PROFILE}"
[[ "$KEY_ALIAS" =~ ^alias/[A-Za-z0-9/_-]{1,250}$ ]] || die "DESKTOP_FEED_KMS_KEY_ALIAS must be a KMS alias name (alias/...)"
BUCKET="${DESKTOP_FEED_S3_BUCKET:-agent-relay-$EXPECTED_ACCOUNT-$AWS_REGION-desktop-feed}"
CONTROL_DEPLOYMENT="${DESKTOP_FEED_CONTROL_DEPLOYMENT:-relay-control}"
FEED_STATE="$STATE_DIR/desktop-feed"
TOKEN_FILE="$FEED_STATE/publisher-token"
VALUES_FILE="$FEED_STATE/values.json"
SITE="https://${DOMAIN}"
# Admin routes live on the API host: the dashboard host only forwards /cloud/api.
API_SITE="https://api.${DOMAIN}"
admin_base() { printf '%s/api/v1/organizations/%s/desktop-feed/profiles' "$API_SITE" "${DESKTOP_FEED_ORG_ID:-}"; }
FEED_BASE="$SITE/cloud/api/v1/desktop/feed"

command_name="${1:-verify}"

require_common() {
  need aws kubectl helm jq curl openssl
  placeholder "${KUBE_CONTEXT:-}" && die "set KUBE_CONTEXT in env.sh"
  placeholder "${EKS_CLUSTER:-}" && die "set EKS_CLUSTER in env.sh"
  placeholder "${DOMAIN:-}" && die "set DOMAIN in env.sh"
  [[ "${AWS_REGION:-}" =~ ^[a-z]{2}(-gov)?-[a-z]+-[0-9]$ ]] || die "set AWS_REGION in env.sh"
}

check_account() {
  local actual
  actual="$(aws sts get-caller-identity --query Account --output text)" \
    || die "AWS identity check failed"
  [[ "$actual" == "$EXPECTED_ACCOUNT" ]] \
    || die "AWS account is $actual; expected $EXPECTED_ACCOUNT. No feed change was made by this check."
  ok "AWS account and region"
}

key_metadata() {
  aws kms describe-key --region "$AWS_REGION" --key-id "$KEY_ALIAS" --output json
}

ensure_key() {
  local key_id metadata
  if metadata="$(key_metadata 2>/dev/null)"; then
    info "KMS alias already exists: $KEY_ALIAS"
  else
    key_id="$(aws kms create-key --region "$AWS_REGION" \
      --key-usage SIGN_VERIFY --customer-master-key-spec ECC_NIST_EDWARDS25519 \
      --description "Agent Relay Desktop feed signing key" \
      --query KeyMetadata.KeyId --output text)" || die "creating the KMS signing key failed"
    aws kms create-alias --region "$AWS_REGION" --alias-name "$KEY_ALIAS" --target-key-id "$key_id" \
      || die "creating $KEY_ALIAS failed"
    metadata="$(key_metadata)" || die "the new KMS key cannot be described"
    info "created KMS signing key and alias $KEY_ALIAS"
  fi
  jq -e '.KeyMetadata.KeyUsage == "SIGN_VERIFY" and
    .KeyMetadata.CustomerMasterKeySpec == "ECC_NIST_EDWARDS25519" and
    .KeyMetadata.KeyState == "Enabled"' <<<"$metadata" >/dev/null \
    || die "$KEY_ALIAS is not an enabled Ed25519 SIGN_VERIFY key"
  ok "KMS signing key"
}

public_key() {
  local encoded der normal bytes
  encoded="$(private_tmp)"; der="$(private_tmp)"; normal="$(private_tmp)"
  aws kms get-public-key --region "$AWS_REGION" --key-id "$KEY_ALIAS" \
    --query PublicKey --output text > "$encoded" || die "reading the KMS public key failed"
  if ! openssl base64 -d -A -in "$encoded" -out "$der" 2>/dev/null; then
    die "KMS returned a public key that is not base64 DER"
  fi
  # No `openssl pkey`: stock macOS LibreSSL cannot parse Ed25519 DER. The
  # SubjectPublicKeyInfo is a fixed 12-byte Ed25519 header + the 32-byte key.
  cp "$der" "$normal"
  [[ "$(head -c 12 "$normal" | od -An -tx1 | tr -d ' \n')" == 302a300506032b6570032100 ]] \
    || die "KMS returned a public key that is not Ed25519"
  bytes="$(wc -c < "$normal" | tr -d '[:space:]')"
  [[ "$bytes" == 44 ]] || die "the Ed25519 SubjectPublicKeyInfo was $bytes bytes, expected 44"
  tail -c 32 "$normal" | openssl base64 -A
}

ensure_bucket() {
  local policy bucket_region
  if aws s3api head-bucket --bucket "$BUCKET" 2>/dev/null; then
    info "S3 bucket already exists: $BUCKET"
  else
    aws s3api create-bucket --region "$AWS_REGION" --bucket "$BUCKET" \
      --create-bucket-configuration "LocationConstraint=$AWS_REGION" >/dev/null \
      || die "creating S3 bucket $BUCKET failed (it may exist in another account)"
    info "created S3 bucket $BUCKET"
  fi
  bucket_region="$(aws s3api get-bucket-location --bucket "$BUCKET" \
    --query 'LocationConstraint' --output text)" || die "reading the region of $BUCKET failed"
  [[ "$bucket_region" == "$AWS_REGION" ]] \
    || die "S3 bucket $BUCKET is in ${bucket_region:-us-east-1}, expected $AWS_REGION"
  aws s3api put-public-access-block --region "$AWS_REGION" --bucket "$BUCKET" \
    --public-access-block-configuration \
      'BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true'
  aws s3api put-bucket-ownership-controls --region "$AWS_REGION" --bucket "$BUCKET" \
    --ownership-controls 'Rules=[{ObjectOwnership=BucketOwnerEnforced}]'
  aws s3api put-bucket-versioning --region "$AWS_REGION" --bucket "$BUCKET" \
    --versioning-configuration Status=Enabled
  aws s3api put-bucket-encryption --region "$AWS_REGION" --bucket "$BUCKET" \
    --server-side-encryption-configuration \
      '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":false}]}'
  policy="$(private_tmp)"
  jq -n --arg bucket "$BUCKET" '{Version:"2012-10-17",Statement:[{
    Sid:"DenyInsecureTransport",Effect:"Deny",Principal:"*",Action:"s3:*",
    Resource:[("arn:aws:s3:::"+$bucket),("arn:aws:s3:::"+$bucket+"/*")],
    Condition:{Bool:{"aws:SecureTransport":"false"}}
  }]}' > "$policy"
  aws s3api put-bucket-policy --region "$AWS_REGION" --bucket "$BUCKET" \
    --policy "file://$policy"
  ok "private, encrypted, versioned S3 bucket"
}

control_service_account() {
  local sa
  sa="$(k get deployment "$CONTROL_DEPLOYMENT" \
    -o jsonpath='{.spec.template.spec.serviceAccountName}')" \
    || die "cannot read deployment/$CONTROL_DEPLOYMENT"
  [[ -n "$sa" ]] || sa=default
  printf '%s' "$sa"
}

ensure_control_role() {
  local sa association role_arn role_name trust policy key_arn
  sa="$(control_service_account)"
  association="$(aws eks list-pod-identity-associations --region "$AWS_REGION" \
    --cluster-name "$EKS_CLUSTER" --namespace "$NAMESPACE" --service-account "$sa" \
    --query 'associations[0].associationId' --output text)" \
    || die "listing the relay-control Pod Identity association failed"
  if [[ -z "$association" || "$association" == None ]]; then
    role_name="agent-relay-desktop-feed-control"
    if ! aws iam get-role --role-name "$role_name" >/dev/null 2>&1; then
      trust="$(private_tmp)"
      jq -n '{Version:"2012-10-17",Statement:[{Effect:"Allow",
        Principal:{Service:"pods.eks.amazonaws.com"},Action:["sts:AssumeRole","sts:TagSession"]}]}' > "$trust"
      aws iam create-role --role-name "$role_name" \
        --assume-role-policy-document "file://$trust" >/dev/null \
        || die "creating the relay-control Pod Identity role failed; an AWS admin may need a permissions boundary"
    fi
    role_arn="$(aws iam get-role --role-name "$role_name" --query Role.Arn --output text)"
    association="$(aws eks create-pod-identity-association --region "$AWS_REGION" \
      --cluster-name "$EKS_CLUSTER" --namespace "$NAMESPACE" --service-account "$sa" \
      --role-arn "$role_arn" --query association.associationId --output text)" \
      || die "creating the relay-control Pod Identity association failed"
    info "created Pod Identity association $association for $sa"
  else
    role_arn="$(aws eks describe-pod-identity-association --region "$AWS_REGION" \
      --cluster-name "$EKS_CLUSTER" --association-id "$association" \
      --query association.roleArn --output text)" \
      || die "reading Pod Identity association $association failed"
    role_name="${role_arn##*/}"
    info "using relay-control's existing Pod Identity role $role_arn"
  fi
  key_arn="$(key_metadata | jq -er '.KeyMetadata.Arn')"
  policy="$(private_tmp)"
  jq -n --arg key "$key_arn" --arg bucket "$BUCKET" --arg prefix "$FEED_PREFIX" \
    '{Version:"2012-10-17",Statement:[
      {Sid:"SignFeedManifests",Effect:"Allow",Action:["kms:Sign","kms:GetPublicKey","kms:DescribeKey"],Resource:$key},
      {Sid:"ListFeedBucket",Effect:"Allow",Action:["s3:ListBucket","s3:GetBucketLocation"],Resource:("arn:aws:s3:::"+$bucket)},
      {Sid:"ReadWriteFeedObjects",Effect:"Allow",Action:["s3:GetObject","s3:PutObject","s3:DeleteObject","s3:AbortMultipartUpload","s3:ListMultipartUploadParts"],Resource:("arn:aws:s3:::"+$bucket+"/"+$prefix+"/*")}
    ]}' > "$policy"
  aws iam put-role-policy --role-name "$role_name" --policy-name AgentRelayDesktopFeed \
    --policy-document "file://$policy" \
    || die "attaching the Desktop feed policy to $role_name failed"
  ok "relay-control Pod Identity and least-privilege feed policy"
}

write_feed_values() {
  local current alias_json
  mkdir -p "$FEED_STATE"; chmod 700 "$FEED_STATE"
  current="$(private_tmp)"
  helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" get values "$RELEASE" -o json > "$current" \
    || die "reading Helm values for $RELEASE failed"
  alias_json="$(jq -cn --arg p "$PROFILE" --arg a "$KEY_ALIAS" '{($p):$a}')"
  jq --arg signer awskms --arg storage s3 --arg region "$AWS_REGION" \
    --arg aliases "$alias_json" --arg bucket "$BUCKET" --arg prefix "$FEED_PREFIX" '
      ((.["relay-control"].extraEnv // []) |
        map(select((.name // "") | startswith("SELFHOST_DESKTOP_FEED_") | not))) as $kept |
      {"relay-control": {extraEnv: ($kept + [
        {name:"SELFHOST_DESKTOP_FEED_SIGNER",value:$signer},
        {name:"SELFHOST_DESKTOP_FEED_STORAGE",value:$storage},
        {name:"SELFHOST_DESKTOP_FEED_KMS_REGION",value:$region},
        {name:"SELFHOST_DESKTOP_FEED_KMS_KEY_ALIASES",value:$aliases},
        {name:"SELFHOST_DESKTOP_FEED_S3_BUCKET",value:$bucket},
        {name:"SELFHOST_DESKTOP_FEED_S3_REGION",value:$region},
        {name:"SELFHOST_DESKTOP_FEED_S3_PREFIX",value:$prefix}
      ])}}' "$current" > "$VALUES_FILE" || die "building the Desktop feed values overlay failed"
  chmod 600 "$VALUES_FILE"
  jq -e '.["relay-control"].extraEnv | length >= 7' "$VALUES_FILE" >/dev/null \
    || die "the Desktop feed values overlay is incomplete"
  ok "persistent Helm overlay $VALUES_FILE"
}

apply_feed_values() {
  # Upgrade the RUNNING release with --reuse-values plus the feed overlay only,
  # on the chart version already deployed, so the relay-control image pin and
  # every other value stay as they are. Later 03/09/update.sh upgrades keep the
  # overlay: lib.sh helm_args adds $VALUES_FILE after the HoopDb layout overlay.
  local chart ver before after
  chart="$(helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" list -f "^${RELEASE}\$" -o json | jq -r '.[0].chart // empty')"
  [[ "$chart" == agent-relay-* ]] || die "could not read the deployed chart version of $RELEASE"
  ver="${chart#agent-relay-}"
  before="$(k get "deployment/$CONTROL_DEPLOYMENT" -o jsonpath='{.spec.template.spec.containers[*].image}')"
  helm --kube-context "$KUBE_CONTEXT" -n "$NAMESPACE" upgrade "$RELEASE" "${DESKTOP_FEED_CHART:-oci://ghcr.io/agentworkforce/charts/agent-relay}" \
    --version "$ver" --reuse-values -f "$VALUES_FILE" --wait --timeout 15m \
    || die "the Desktop feed Helm upgrade failed (undo: helm -n $NAMESPACE rollback $RELEASE)"
  k rollout status "deployment/$CONTROL_DEPLOYMENT" --timeout=10m \
    || die "relay-control did not become ready after the Desktop feed upgrade"
  after="$(k get "deployment/$CONTROL_DEPLOYMENT" -o jsonpath='{.spec.template.spec.containers[*].image}')"
  [[ "$after" == "$before" ]] || die "relay-control image changed ($before -> $after); run: helm -n $NAMESPACE rollback $RELEASE"
  ok "relay-control configured for KMS and S3 (chart $ver, image unchanged)"
}

prompt_admin_token() {
  [[ -n "${admin_token:-}" ]] && return 0
  if [[ -n "${RELAY_ADMIN_TOKEN:-}" ]]; then
    admin_token="$RELAY_ADMIN_TOKEN"
    unset RELAY_ADMIN_TOKEN
  elif admin_token="$(k get secret agent-relay-secrets -o jsonpath='{.data.selfhost-bootstrap-token}' 2>/dev/null | base64 -d 2>/dev/null)" \
       && (( ${#admin_token} >= 32 )); then
    info "using the bootstrap token from Secret agent-relay-secrets (not printed)"
  else
    admin_token=""
    read -r -s -p "    Relay organization-admin or bootstrap bearer (hidden): " admin_token
    printf '\n'
  fi
  [[ -n "$admin_token" ]] || die "no Relay admin bearer was provided"
  [[ "$admin_token" != *[[:space:]]* ]] || die "the Relay admin bearer contains whitespace"
}

admin_call() { # method url output-file [body-file]
  local method="$1" url="$2" out="$3" body="${4:-}" status
  local args=(-sS --proto '=https' --connect-timeout 30 --max-time 120
    -X "$method" -H 'Accept: application/json' -o "$out" -w '%{http_code}')
  [[ -z "$body" ]] || args+=(-H 'Content-Type: application/json' --data-binary "@$body")
  status="$(printf 'header = "Authorization: Bearer %s"\n' "$admin_token" |
    curl --config - "${args[@]}" "$url")" || die "$method $url failed"
  printf '%s' "$status"
}

publisher_listing() { # output-file
  local out="$1" headers status
  [[ -s "$TOKEN_FILE" ]] || die "publisher token file is missing: run setup"
  headers="$(private_tmp)"
  printf 'Authorization: Bearer %s\nX-Agent-Relay-Profile: %s\n' "$(<"$TOKEN_FILE")" "$PROFILE" > "$headers"
  status="$(curl -sS --proto '=https' --connect-timeout 30 --max-time 120 \
    -H @"$headers" -H 'Accept: application/json' -o "$out" -w '%{http_code}' \
    "$FEED_BASE/releases?include_drafts=true")" || die "listing the Desktop feed failed"
  [[ "$status" == 200 ]] || die "Desktop feed listing returned HTTP $status ($(jq -r '.error // "unknown"' "$out" 2>/dev/null || true))"
}

# Fill DESKTOP_FEED_ORG_ID / DESKTOP_FEED_WORKSPACE_ID from the server when
# env.sh doesn't set them, and save them to env.sh (backup kept).
discover_ids() {
  [[ -n "${DESKTOP_FEED_ORG_ID:-}" && -n "${DESKTOP_FEED_WORKSPACE_ID:-}" ]] && return 0
  prompt_admin_token
  local out status org ws n env_file="$KIT/env.sh"
  out="$(private_tmp)"
  if [[ -z "${DESKTOP_FEED_ORG_ID:-}" ]]; then
    status="$(admin_call GET "$API_SITE/api/v1/organizations" "$out")"
    [[ "$status" == 200 ]] || die "listing organizations returned HTTP $status: set DESKTOP_FEED_ORG_ID in env.sh"
    n="$(jq '.organizations | length' "$out")"
    [[ "$n" == 1 ]] || die "found $n organizations: set DESKTOP_FEED_ORG_ID in env.sh"
    org="$(jq -r '.organizations[0] | .id // .organizationId // empty' "$out")"
    DESKTOP_FEED_ORG_ID="$org"
  fi
  if [[ -z "${DESKTOP_FEED_WORKSPACE_ID:-}" ]]; then
    status="$(admin_call GET "$API_SITE/api/v1/organizations/$DESKTOP_FEED_ORG_ID/workspaces" "$out")"
    [[ "$status" == 200 ]] || die "listing workspaces returned HTTP $status: set DESKTOP_FEED_WORKSPACE_ID in env.sh"
    n="$(jq '.workspaces | length' "$out")"
    [[ "$n" == 1 ]] || die "found $n workspaces ($(jq -r '[.workspaces[].name] | join(", ")' "$out")): set DESKTOP_FEED_WORKSPACE_ID in env.sh"
    ws="$(jq -r '.workspaces[0] | .id // .workspaceId // empty' "$out")"
    DESKTOP_FEED_WORKSPACE_ID="$ws"
  fi
  [[ "$DESKTOP_FEED_ORG_ID" =~ ^[A-Za-z0-9_-]+$ && "$DESKTOP_FEED_WORKSPACE_ID" =~ ^[A-Za-z0-9_-]+$ ]] \
    || die "the server returned unexpected IDs: set DESKTOP_FEED_ORG_ID and DESKTOP_FEED_WORKSPACE_ID in env.sh"
  export DESKTOP_FEED_ORG_ID DESKTOP_FEED_WORKSPACE_ID
  cp "$env_file" "$env_file.bak.feed.$(date +%s)"
  sed -i.tmp -E '/^export DESKTOP_FEED_(ORG|WORKSPACE)_ID=/d' "$env_file" && rm -f "$env_file.tmp"
  printf "export DESKTOP_FEED_ORG_ID='%s'\nexport DESKTOP_FEED_WORKSPACE_ID='%s'\n" \
    "$DESKTOP_FEED_ORG_ID" "$DESKTOP_FEED_WORKSPACE_ID" >> "$env_file"
  ok "organization $DESKTOP_FEED_ORG_ID, workspace $DESKTOP_FEED_WORKSPACE_ID (saved to env.sh)"
}

provision_profile() {
  discover_ids
  local org="${DESKTOP_FEED_ORG_ID:-}" workspace="${DESKTOP_FEED_WORKSPACE_ID:-}"
  local response body status site_key kms_key token_response listing
  [[ "$org" =~ ^[A-Za-z0-9_-]+$ ]] || die "set DESKTOP_FEED_ORG_ID in env.sh"
  [[ "$workspace" =~ ^[A-Za-z0-9_-]+$ ]] || die "set DESKTOP_FEED_WORKSPACE_ID in env.sh"
  prompt_admin_token
  response="$(private_tmp)"
  status="$(admin_call GET "$(admin_base)/$PROFILE" "$response")"
  case "$status" in
    200) info "Desktop feed profile already registered" ;;
    404)
      body="$(private_tmp)"
      jq -n --arg id "$PROFILE" --arg prefix "$ASSET_PREFIX" \
        '{id:$id,asset_prefix:$prefix}' > "$body"
      status="$(admin_call POST "$(admin_base)" "$response" "$body")"
      [[ "$status" == 201 ]] || die "registering the Desktop feed profile returned HTTP $status"
      info "registered Desktop feed profile"
      ;;
    *) die "reading the Desktop feed profile returned HTTP $status" ;;
  esac
  site_key="$(jq -er '.signing_key.public_key // .signing_keys[0].public_key' "$response")" \
    || die "the profile response has no signing public key"
  kms_key="$(public_key)"
  [[ "$site_key" == "$kms_key" ]] || die "the site profile public key does not match $KEY_ALIAS"
  : > "$response"
  body="$(private_tmp)"; printf '{}' > "$body"
  status="$(admin_call PUT "$(admin_base)/$PROFILE/workspaces/$workspace" "$response" "$body")"
  [[ "$status" == 200 || "$status" == 201 || "$status" == 204 ]] \
    || die "binding the workspace returned HTTP $status"
  info "workspace binding is present"
  mkdir -p "$FEED_STATE"; chmod 700 "$FEED_STATE"
  if [[ -s "$TOKEN_FILE" ]]; then
    listing="$(private_tmp)"
    publisher_listing "$listing"
    info "kept the existing publisher token (feed listing accepted it)"
  else
    token_response="$(private_tmp)"
    body="$(private_tmp)"; printf '{"label":"desktop-pull-operator"}' > "$body"
    status="$(admin_call POST "$(admin_base)/$PROFILE/publisher-tokens" "$token_response" "$body")"
    [[ "$status" == 201 ]] || die "minting the publisher token returned HTTP $status"
    ( umask 077; jq -jer '.token // .publisher_token // .value' "$token_response" > "$TOKEN_FILE" ) \
      || die "the publisher-token response held no token"
    chmod 600 "$TOKEN_FILE"; : > "$token_response"
    info "minted publisher token and stored it at $TOKEN_FILE (value not shown)"
  fi
  admin_token=""
  printf 'DESKTOP_FEED_PUBLIC_KEY=%s\n' "$site_key"
  ok "site profile, workspace binding and publisher token"
}

verify_runtime() {
  local expected aliases listing
  expected="$(public_key)"
  aliases="$(jq -cn --arg p "$PROFILE" --arg a "$KEY_ALIAS" '{($p):$a}')"
  k get deployment "$CONTROL_DEPLOYMENT" -o json | jq -e \
    --arg aliases "$aliases" --arg bucket "$BUCKET" --arg region "$AWS_REGION" --arg prefix "$FEED_PREFIX" '
      [.spec.template.spec.containers[].env[]? | {(.name):.value}] | add as $e |
      $e.SELFHOST_DESKTOP_FEED_SIGNER == "awskms" and
      $e.SELFHOST_DESKTOP_FEED_STORAGE == "s3" and
      $e.SELFHOST_DESKTOP_FEED_KMS_KEY_ALIASES == $aliases and
      $e.SELFHOST_DESKTOP_FEED_S3_BUCKET == $bucket and
      $e.SELFHOST_DESKTOP_FEED_S3_REGION == $region and
      $e.SELFHOST_DESKTOP_FEED_S3_PREFIX == $prefix' >/dev/null \
    || die "deployment/$CONTROL_DEPLOYMENT does not carry the expected Desktop feed configuration"
  listing="$(private_tmp)"; publisher_listing "$listing"
  jq -e '.versions | type == "array"' "$listing" >/dev/null \
    || die "the Desktop feed listing is not valid"
  printf 'DESKTOP_FEED_PUBLIC_KEY=%s\n' "$expected"
  ok "relay-control feed route accepted the publisher token"
}

ensure_sha256sum() {
  local shim shasum_path
  command -v sha256sum >/dev/null 2>&1 && return 0
  shasum_path="$(command -v shasum || true)"
  [[ -n "$shasum_path" ]] || die "sha256sum or shasum is required"
  shim="$_PRIV/bin"; mkdir -p "$shim"
  printf '#!/usr/bin/env bash\nexec %q -a 256 "$@"\n' "$shasum_path" > "$shim/sha256sum"
  chmod 700 "$shim/sha256sum"
  PATH="$shim:$PATH"; export PATH
}

publish_version() {
  local version="$1" repository="${DESKTOP_FEED_PULL_REPOSITORY:-}"
  local bootstrap expected actual run_dir listing channel
  need gh curl jq
  ensure_sha256sum
  [[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    || die "set DESKTOP_FEED_PULL_REPOSITORY=owner/name in env.sh"
  [[ "$version" =~ ^[0-9]{4}\.([1-9]|1[0-2])\.(0|[1-9][0-9]*)(-beta\.(0|[1-9][0-9]*))?$ ]] \
    || die "version must be YYYY.M.N or YYYY.M.N-beta.N"
  bootstrap="$_PRIV/operator"; mkdir -p "$bootstrap"
  gh release download "v$version" --repo "$repository" --dir "$bootstrap" \
    --pattern agent-relay-desktop-update.sh --pattern SHA256SUMS --pattern SHA256SUMS.sigstore.json \
    || die "downloading the attested operator bootstrap failed"
  gh attestation verify "$bootstrap/SHA256SUMS" --bundle "$bootstrap/SHA256SUMS.sigstore.json" \
    --owner AgentWorkforce \
    --cert-identity 'https://github.com/AgentWorkforce/relay-app/.github/workflows/desktop-promote.yml@refs/heads/main' \
    --source-ref refs/heads/main >/dev/null \
    || die "SHA256SUMS was not attested by Desktop Promote on main"
  expected="$(awk '$2 == "agent-relay-desktop-update.sh" {print $1}' "$bootstrap/SHA256SUMS")"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || die "SHA256SUMS does not list exactly one operator checksum"
  actual="$(sha256 "$bootstrap/agent-relay-desktop-update.sh")"
  [[ "$actual" == "$expected" ]] || die "the operator script does not match attested SHA256SUMS"
  chmod 700 "$bootstrap/agent-relay-desktop-update.sh"
  run_dir="$_PRIV/bundle"; mkdir -p "$run_dir"
  AGENT_RELAY_PULL_REPOSITORY="$repository" AGENT_RELAY_SITE="$SITE" \
    bash "$bootstrap/agent-relay-desktop-update.sh" --profile "$PROFILE" \
      --dir "$run_dir" --token-stdin --apply "$version" < "$TOKEN_FILE"
  listing="$(private_tmp)"; publisher_listing "$listing"
  if [[ "$version" == *-beta.* ]]; then channel=beta; else channel=stable; fi
  jq -e --arg version "$version" --arg channel "$channel" '
    any(.versions[]; .version == $version and .channel == $channel and .state == "published")' \
    "$listing" >/dev/null || die "the feed listing does not show v$version as published"
  ok "feed lists v$version as published on $channel"
}

case "$command_name" in
  setup)
    [[ $# == 1 ]] || usage
    require_common; check_account
    log "KMS signing key"; ensure_key
    log "Private feed storage"; ensure_bucket
    log "relay-control workload identity"; ensure_control_role
    log "relay-control feed configuration"; write_feed_values; apply_feed_values
    log "Feed profile and publisher credential"; provision_profile
    log "Runtime verification"; verify_runtime
    ;;
  verify)
    [[ $# == 1 ]] || usage
    require_common; check_account; ensure_key; verify_runtime
    ;;
  print-key)
    [[ $# == 1 ]] || usage
    need aws openssl; check_account; ensure_key
    printf 'DESKTOP_FEED_PUBLIC_KEY=%s\n' "$(public_key)"
    ;;
  publish)
    [[ $# == 2 ]] || usage
    require_common; publish_version "$2"
    ;;
  *) usage ;;
esac
