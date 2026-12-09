#!/usr/bin/env bash
# pass/miss/warn always return 0, so "test && pass || miss" is a safe if/else.
# shellcheck disable=SC2015
# preflight.sh  READ-ONLY check of what an Agent Relay GKE install needs, for
# the edge profile you chose ("Before step 1" in 0-START-HERE.md). It changes
# nothing and prints no secret values (only names and counts).
#
#   PROJECT=<project id> REGION=<region> CLUSTER=<cluster> \
#   PROFILE=public|cloudflare|internal bash preflight.sh
#
# Optional: NAMESPACE (agent-relay), STATE_BUCKET (<project>-tfstate),
# MIRROR_REPO (agent-relay-mirror), INGRESS_ADDRESS (agent-relay-ingress for
# public profiles; any RESERVED internal address for internal),
# CLOUD_SQL_INSTANCE, SESSIONS_BUCKET, REDIS_INSTANCE, PUBSUB_TOPIC: names to
# check exactly instead of "any one exists".
#
# Exit code: 0 when nothing is MISSING, 1 otherwise. Needs gcloud and jq.
set -uo pipefail

: "${PROJECT:?set PROJECT}" "${REGION:?set REGION}" "${CLUSTER:?set CLUSTER}" "${PROFILE:?set PROFILE to public, cloudflare or internal}"
case "$PROFILE" in public | cloudflare | internal) ;; *) echo "PROFILE must be public, cloudflare or internal" >&2; exit 2 ;; esac
command -v gcloud >/dev/null || { echo "needs gcloud" >&2; exit 2; }
command -v jq >/dev/null || { echo "needs jq" >&2; exit 2; }

NAMESPACE="${NAMESPACE:-agent-relay}"
STATE_BUCKET="${STATE_BUCKET:-$PROJECT-tfstate}"
MIRROR_REPO="${MIRROR_REPO:-agent-relay-mirror}"
missing=0

pass() { printf '  PASS     %s\n' "$*"; }
miss() { printf '  MISSING  %s\n' "$*"; missing=$((missing + 1)); }
warn() { printf '  CHECK    %s\n' "$*"; }
head_() { printf '\n%s\n' "$*"; }
g() { gcloud --project "$PROJECT" --quiet "$@" 2>/dev/null; }

echo "Agent Relay preflight: project $PROJECT, region $REGION, cluster $CLUSTER, profile $PROFILE"

head_ "Cluster"
cl="$(g container clusters describe "$CLUSTER" --location "$REGION" --format=json || true)"
if [[ -z "$cl" ]]; then
  miss "GKE cluster $CLUSTER in $REGION (or no permission to describe it)"
else
  pass "GKE cluster $CLUSTER ($(jq -r .status <<<"$cl"))"
  pool="$(jq -r '.workloadIdentityConfig.workloadPool // empty' <<<"$cl")"
  [[ "$pool" == "$PROJECT.svc.id.goog" ]] && pass "Workload Identity pool $pool" || miss "Workload Identity on the cluster (workloadPool $PROJECT.svc.id.goog)"
  dp="$(jq -r '.networkConfig.datapathProvider // empty' <<<"$cl")"
  np="$(jq -r '.networkPolicy.enabled // false' <<<"$cl")"
  [[ "$dp" == ADVANCED_DATAPATH || "$np" == true ]] && pass "NetworkPolicy enforcement ($dp${np:+ / policy $np})" || miss "NetworkPolicy enforcement (Dataplane V2 or the NetworkPolicy add-on, step 2)"

  private_ep="$(jq -r '.privateClusterConfig.enablePrivateEndpoint // false' <<<"$cl")"
  enforced="$(jq -r '.masterAuthorizedNetworksConfig.privateEndpointEnforcementEnabled // false' <<<"$cl")"
  nets="$(jq -r '[.masterAuthorizedNetworksConfig.cidrBlocks[]?.cidrBlock] | join(",")' <<<"$cl")"
  if [[ "$private_ep" == true || "$enforced" == true ]]; then
    warn "control plane is private-only: kubectl/helm work only from the VPC/VPN or authorized networks [$nets]"
  else
    warn "control plane public endpoint allowed for authorized networks [${nets:-any}]"
  fi
  if command -v kubectl >/dev/null && kubectl version --request-timeout=8s >/dev/null 2>&1; then
    pass "kubectl reaches the current context's API server from here"
  else
    miss "kubectl cannot reach the cluster API from this machine (get-credentials, VPN, or authorized networks)"
  fi
fi

head_ "Edge ($PROFILE)"
if [[ "$PROFILE" == internal ]]; then
  pos="$(g compute networks subnets list --regions "$REGION" --filter='purpose=REGIONAL_MANAGED_PROXY AND role=ACTIVE' --format='value(name,ipCidrRange)' || true)"
  [[ -n "$pos" ]] && pass "proxy-only subnet: $pos" || miss "active proxy-only subnet in $REGION (terraform/modules/gcp/internal-edge)"
  if [[ -n "${INGRESS_ADDRESS:-}" ]]; then
    ia="$(g compute addresses describe "$INGRESS_ADDRESS" --region "$REGION" --format='value(address)' || true)"
  else
    ia="$(g compute addresses list --regions "$REGION" --filter='addressType=INTERNAL AND purpose=SHARED_LOADBALANCER_VIP' --format='value(name,address)' || true)"
  fi
  [[ -n "$ia" ]] && pass "internal ingress address: $ia" || miss "reserved internal address for the load balancer (internal-edge module)"
  ga="$(g compute addresses list --global --filter='addressType=EXTERNAL' --format='value(name)' || true)"
  [[ -z "$ga" ]] || warn "global external address(es) exist ($ga): not used by the internal profile; do not point DNS at them"
else
  name="${INGRESS_ADDRESS:-agent-relay-ingress}"
  ga="$(g compute addresses describe "$name" --global --format='value(address,status)' || true)"
  [[ -n "$ga" ]] && pass "global ingress address $name: $ga" || miss "global external address $name (step 6)"
  pos="$(g compute networks subnets list --regions "$REGION" --filter='purpose=REGIONAL_MANAGED_PROXY' --format='value(name)' || true)"
  [[ -z "$pos" ]] || warn "proxy-only subnet $pos exists: that is the internal profile; check you did not mix profiles"
fi

head_ "Data services"
psa="$(g compute addresses list --global --filter='purpose=VPC_PEERING' --format='value(name)' || true)"
[[ -n "$psa" ]] && pass "Private Services Access range: $psa" || miss "Private Services Access range on the cluster VPC"

sqlf=(--format=json)
if [[ -n "${CLOUD_SQL_INSTANCE:-}" ]]; then
  sql="$(g sql instances describe "$CLOUD_SQL_INSTANCE" "${sqlf[@]}" | jq -s . || true)"
else
  sql="$(g sql instances list "${sqlf[@]}" || true)"
fi
n="$(jq 'length' <<<"${sql:-[]}" 2>/dev/null || echo 0)"
if [[ "$n" -gt 0 ]]; then
  while IFS=$'\t' read -r iname ver ca priv; do
    [[ "$ver" == POSTGRES_17 && "$ca" == GOOGLE_MANAGED_CAS_CA && "$priv" == true ]] \
      && pass "Cloud SQL $iname ($ver, $ca, private IP)" \
      || miss "Cloud SQL $iname must be POSTGRES_17, GOOGLE_MANAGED_CAS_CA, private IP (is $ver, ${ca:-?}, private=$priv)"
  done < <(jq -r '.[] | [.name, .databaseVersion, (.settings.ipConfiguration.serverCaMode // ""), ([.ipAddresses[]? | select(.type=="PRIVATE")] | length > 0)] | @tsv' <<<"$sql")
  zones="$(g dns managed-zones list --filter='visibility=private AND dnsName~sql-psa.goog' --format='value(name)' || true)"
  [[ -n "$zones" ]] && pass "private DNS zone for the Cloud SQL name: $zones" || miss "private DNS zone resolving the Cloud SQL *.sql-psa.goog. name"
else
  miss "Cloud SQL for PostgreSQL 17 instance"
fi

if [[ -n "${SESSIONS_BUCKET:-}" ]]; then
  b="$(g storage buckets describe "gs://$SESSIONS_BUCKET" --format='value(name)' || true)"
  [[ -n "$b" ]] && pass "sessions bucket $b" || miss "sessions bucket $SESSIONS_BUCKET"
else
  b="$(g storage buckets list --format='value(name)' | grep -v -e "^$STATE_BUCKET\$" || true)"
  [[ -n "$b" ]] && warn "buckets present ($(tr '\n' ' ' <<<"$b")): set SESSIONS_BUCKET to check the sessions bucket exactly" || miss "sessions bucket"
fi

if [[ -n "${REDIS_INSTANCE:-}" ]]; then
  r="$(g redis instances describe "$REDIS_INSTANCE" --region "$REGION" --format=json | jq -s . || true)"
else
  r="$(g redis instances list --region "$REGION" --format=json || true)"
fi
if [[ "$(jq 'length' <<<"${r:-[]}" 2>/dev/null || echo 0)" -gt 0 ]]; then
  while IFS=$'\t' read -r rname tier te auth; do
    [[ "$te" == SERVER_AUTHENTICATION && "$auth" == false ]] \
      && pass "Memorystore $rname ($tier, TLS, AUTH off)" \
      || miss "Memorystore $rname must use transit encryption SERVER_AUTHENTICATION with AUTH off (is $te, auth=$auth)"
  done < <(jq -r '.[] | [(.name | split("/") | last), .tier, (.transitEncryptionMode // ""), (.authEnabled // false)] | @tsv' <<<"$r")
else
  miss "Memorystore for Redis in $REGION"
fi

topics="$(g pubsub topics list --format='value(name.basename())' || true)"
subs="$(g pubsub subscriptions list --format='value(name.basename())' || true)"
if [[ -n "${PUBSUB_TOPIC:-}" ]]; then
  grep -qx "$PUBSUB_TOPIC" <<<"$topics" && pass "Pub/Sub topic $PUBSUB_TOPIC" || miss "Pub/Sub topic $PUBSUB_TOPIC"
else
  [[ -n "$topics" ]] && pass "Pub/Sub topics: $(tr '\n' ' ' <<<"$topics")" || miss "Pub/Sub pipeline topic and dead-letter topic"
fi
[[ -n "$subs" ]] && pass "Pub/Sub subscriptions: $(tr '\n' ' ' <<<"$subs")" || miss "Pub/Sub pipeline subscription"

head_ "Images and identity"
ar="$(g artifacts repositories describe "$MIRROR_REPO" --location "$REGION" --format='value(name)' || true)"
[[ -n "$ar" ]] && pass "Artifact Registry mirror $MIRROR_REPO" || miss "Artifact Registry repository $MIRROR_REPO in $REGION (step 5)"
if [[ -n "${SESSIONS_BUCKET:-}" ]]; then
  bwi="$(g storage buckets get-iam-policy "gs://$SESSIONS_BUCKET" --format=json | jq -r --arg ns "$NAMESPACE" '[.bindings[]?.members[]? | select(test("/ns/" + $ns + "/sa/"))] | length' || echo 0)"
  [[ "${bwi:-0}" -ge 5 ]] && pass "sessions bucket grants $bwi Workload Identity principals in namespace $NAMESPACE" || miss "Workload Identity grants on the sessions bucket for namespace $NAMESPACE (found ${bwi:-0}, need 5)"
else
  warn "set SESSIONS_BUCKET to check its Workload Identity grants"
fi

head_ "Secrets (names only)"
adm="$(g secrets list --filter='name~admin' --format='value(name.basename())' || true)"
[[ -n "$adm" ]] && pass "Cloud SQL admin password secret: $(tr '\n' ' ' <<<"$adm")" || miss "Cloud SQL admin password in Secret Manager"
gen="$(g secrets list --filter='name~/agent-relay--' --format='value(name)' | wc -l | tr -d ' ')"
if [[ "$gen" -ge 19 ]]; then
  pass "$gen generated install secrets in Secret Manager (step 10 c/d)"
else
  warn "$gen of 19 generated install secrets in Secret Manager: fine with step 10 a/b (Kubernetes Secrets only), MISSING for c/d"
fi

head_ "Terraform state"
st="$(g storage buckets describe "gs://$STATE_BUCKET" --format=json || true)"
if [[ -n "$st" ]]; then
  ver="$(jq -r '.versioning_enabled // .versioning.enabled // false' <<<"$st")"
  ubla="$(jq -r '.uniform_bucket_level_access // .iamConfiguration.uniformBucketLevelAccess.enabled // false' <<<"$st")"
  [[ "$ver" == true && "$ubla" == true ]] && pass "state bucket gs://$STATE_BUCKET (versioned, uniform access)" || miss "state bucket gs://$STATE_BUCKET must be versioned with uniform access (versioning=$ver, ubla=$ubla)"
  pre="$(g storage ls "gs://$STATE_BUCKET/" | tr '\n' ' ' || true)"
  [[ -n "$pre" ]] && pass "state prefixes: $pre" || warn "state bucket is empty: no root has stored its state yet"
else
  miss "Terraform state bucket gs://$STATE_BUCKET (step 4); state only on a laptop cannot be shared or recovered"
fi

echo
if [[ "$missing" -eq 0 ]]; then
  echo "RESULT: nothing missing for the $PROFILE profile. Review CHECK lines."
  exit 0
fi
echo "RESULT: $missing MISSING. Create them (step 4 adopts existing resources with the existing_* inputs) and run again."
exit 1
