#!/usr/bin/env bash
# pass/miss/warn always return 0, so "test && pass || miss" is a safe if/else.
# shellcheck disable=SC2015
# preflight.sh  READ-ONLY check of the main prerequisites of an Agent Relay GKE
# install, for the edge profile you chose ("Before step 1" in 0-START-HERE.md).
# It changes nothing and prints no secret values (only names and counts). It is
# a checklist aid: each step's "Done when" check still applies.
#
#   PROJECT=<project id> REGION=<region> CLUSTER=<cluster> PROFILE=internal bash preflight.sh
#
# PROFILE is public, cloudflare or internal.
#
# Optional, to check exact resources instead of "a suitable one exists":
#   CLOUD_SQL_INSTANCE   Cloud SQL instance name
#   SESSIONS_BUCKET      sessions bucket name (also checks its grants)
#   REDIS_INSTANCE       Memorystore instance name
#   PUBSUB_TOPIC         pipeline topic id
#   PUBSUB_SUBSCRIPTION  pipeline subscription id
#   ADMIN_SECRET         Secret Manager secret id of the Cloud SQL admin password
#   INGRESS_ADDRESS      reserved address name (public: global; internal: regional)
#   SECURITY_POLICY      Cloud Armor policy name (cloudflare)
#   NAMESPACE (agent-relay), HELM_RELEASE (agent-relay),
#   STATE_BUCKET (<project>-tfstate), MIRROR_REPO (agent-relay-mirror)
#
# Limits: without the optional names above, the sessions bucket, its grants,
# the admin secret and the Pub/Sub queue are not verified: they print CHECK
# when something exists that might be them, MISSING when nothing does.
# A read that Google Cloud refuses (permission denied) is reported as CHECK,
# never as MISSING: verify it with someone who can read it before creating
# anything.
#
# Exit code: 0 when nothing is MISSING, 1 otherwise. Needs gcloud and jq;
# kubectl for the cluster-access and Kubernetes Secret checks.
set -uo pipefail

: "${PROJECT:?set PROJECT}" "${REGION:?set REGION}" "${CLUSTER:?set CLUSTER}" "${PROFILE:?set PROFILE to public, cloudflare or internal}"
case "$PROFILE" in public | cloudflare | internal) ;; *) echo "PROFILE must be public, cloudflare or internal" >&2; exit 2 ;; esac
command -v gcloud >/dev/null || { echo "needs gcloud" >&2; exit 2; }
command -v jq >/dev/null || { echo "needs jq" >&2; exit 2; }

NAMESPACE="${NAMESPACE:-agent-relay}"
HELM_RELEASE="${HELM_RELEASE:-agent-relay}"
STATE_BUCKET="${STATE_BUCKET:-$PROJECT-tfstate}"
MIRROR_REPO="${MIRROR_REPO:-agent-relay-mirror}"
missing=0
kube_ok=0
network=""

DENIED="$(mktemp)"
trap 'rm -f "$DENIED"' EXIT
pass() { printf '  PASS     %s\n' "$*"; }
# A MISSING right after a refused read is downgraded to CHECK: the resource may
# exist. g() records only its own call, so a refused read earlier in a section
# never hides a later real MISSING.
miss() {
  if [[ -s "$DENIED" ]]; then
    printf '  CHECK    %s (could not read: permission denied)\n' "$*"
  else
    printf '  MISSING  %s\n' "$*"; missing=$((missing + 1))
  fi
}
warn() { printf '  CHECK    %s\n' "$*"; }
head_() { printf '\n%s\n' "$*"; }
# gcloud read; records whether this call was refused (and only this call).
g() {
  local err rc
  err="$(mktemp)"
  gcloud --project "$PROJECT" --quiet "$@" 2>"$err"
  rc=$?
  if grep -qiE 'PERMISSION_DENIED|HTTPError 403|does not have .*permission|forbidden' "$err"; then echo denied >"$DENIED"; else : >"$DENIED"; fi
  rm -f "$err"
  return $rc
}
# Was the last g() call refused?
denied() { [[ -s "$DENIED" ]]; }
# Each check starts with a clean permission record.
check() { : >"$DENIED"; }
# projects/<p>/global/networks/<n> from a network name, path or URL.
netpath() { sed -E 's#^.*(projects/[^/]+/global/networks/[^/]+)$#\1#' <<<"$1"; }

echo "Agent Relay preflight: project $PROJECT, region $REGION, cluster $CLUSTER, profile $PROFILE"

head_ "Cluster"
check
cl="$(g container clusters describe "$CLUSTER" --location "$REGION" --format=json || true)"
if [[ -z "$cl" ]]; then
  miss "GKE cluster $CLUSTER in $REGION (or no permission to describe it)"
else
  pass "GKE cluster $CLUSTER ($(jq -r .status <<<"$cl"))"
  network="$(netpath "$(jq -r '.networkConfig.network // empty' <<<"$cl")")"
  pool="$(jq -r '.workloadIdentityConfig.workloadPool // empty' <<<"$cl")"
  [[ "$pool" == "$PROJECT.svc.id.goog" ]] && pass "Workload Identity pool $pool" || miss "Workload Identity on the cluster (workloadPool $PROJECT.svc.id.goog)"
  if [[ "$(jq -r '.autopilot.enabled // false' <<<"$cl")" == true ]]; then
    pass "Autopilot: node pools always use the GKE metadata server"
  else
    bad_pools="$(jq -r '[.nodePools[]? | select((.config.workloadMetadataConfig.mode // "") != "GKE_METADATA") | .name] | join(" ")' <<<"$cl")"
    [[ -z "$bad_pools" ]] && pass "every node pool uses the GKE metadata server" || miss "node pools without workloadMetadataConfig GKE_METADATA: $bad_pools"
  fi
  [[ "$(jq -r '.addonsConfig.httpLoadBalancing.disabled // false' <<<"$cl")" != true ]] && pass "HTTP load balancing add-on on" || miss "HTTP load balancing add-on (it creates the Ingress load balancer)"
  dp="$(jq -r '.networkConfig.datapathProvider // empty' <<<"$cl")"
  np="$(jq -r '.networkPolicy.enabled // false' <<<"$cl")"
  if [[ "$dp" == ADVANCED_DATAPATH ]]; then
    pass "NetworkPolicy enforcement (Dataplane V2)"
  elif [[ "$np" == true ]]; then
    warn "NetworkPolicy add-on enabled: confirm calico-node runs on every node (step 2) before relying on it"
  else
    miss "NetworkPolicy enforcement (Dataplane V2 or the NetworkPolicy add-on, step 2)"
  fi
  private_ep="$(jq -r '.privateClusterConfig.enablePrivateEndpoint // false' <<<"$cl")"
  enforced="$(jq -r '.masterAuthorizedNetworksConfig.privateEndpointEnforcementEnabled // false' <<<"$cl")"
  nets="$(jq -r '[.masterAuthorizedNetworksConfig.cidrBlocks[]?.cidrBlock] | join(",")' <<<"$cl")"
  if [[ "$private_ep" == true || "$enforced" == true ]]; then
    warn "control plane is private-only: kubectl/helm work only from the VPC/VPN or authorized networks [$nets]"
  else
    warn "control plane public endpoint allowed for authorized networks [${nets:-any}]"
  fi
  # kubectl must point at THIS cluster, not whatever context happens to be current.
  endpoints="$(jq -r '[.endpoint, .privateClusterConfig.privateEndpoint, .controlPlaneEndpointsConfig.dnsEndpointConfig.endpoint] | map(select(. != null and . != "")) | join(" ")' <<<"$cl")"
  if ! command -v kubectl >/dev/null; then
    warn "kubectl not installed: cluster access and Kubernetes Secret checks skipped"
  else
    # Pin one context for every kubectl call below, so a context switch while
    # this runs cannot make another cluster answer.
    kctx="$(kubectl config current-context 2>/dev/null || true)"
    server="$(kubectl config view --minify --context "$kctx" -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null || true)"
    host="$(sed -E 's#^https?://##; s#[:/].*$##' <<<"$server")"
    if [[ -z "$host" ]] || ! grep -qw -- "$host" <<<"$endpoints"; then
      miss "current kubectl context (${server:-none}) is not $CLUSTER: run gcloud container clusters get-credentials $CLUSTER --location $REGION"
    elif kubectl --context "$kctx" version --request-timeout=8s >/dev/null 2>&1; then
      kube_ok=1
      pass "kubectl reaches $CLUSTER ($host) from here"
    else
      miss "kubectl cannot reach $CLUSTER ($host) from this machine (VPN, or authorized networks)"
    fi
  fi
fi

on_network() { [[ -z "$network" ]] || [[ "$(netpath "$1")" == "$network" ]]; }

head_ "Edge ($PROFILE)"
check
if [[ "$PROFILE" == internal ]]; then
  pos=""
  while IFS='|' read -r n cidr net; do
    on_network "$net" && pos="$n $cidr"
  done < <(g compute networks subnets list --regions "$REGION" --filter='purpose=REGIONAL_MANAGED_PROXY AND role=ACTIVE' --format='value[separator="|"](name,ipCidrRange,network)')
  [[ -n "$pos" ]] && pass "proxy-only subnet on the cluster VPC: $pos" || miss "active proxy-only subnet in $REGION on the cluster VPC (terraform/modules/gcp/internal-edge)"
  filter='addressType=INTERNAL AND purpose=SHARED_LOADBALANCER_VIP'
  [[ -n "${INGRESS_ADDRESS:-}" ]] && filter="$filter AND name=$INGRESS_ADDRESS"
  ia=""
  while IFS='|' read -r n addr sub; do
    sn="$(g compute networks subnets describe "${sub##*/}" --region "$REGION" --format='value(network)' || true)"
    on_network "$sn" && ia="$n $addr"
  done < <(g compute addresses list --regions "$REGION" --filter="$filter" --format='value[separator="|"](name,address,subnetwork)')
  [[ -n "$ia" ]] && pass "internal ingress address on the cluster VPC: $ia" || miss "reserved INTERNAL SHARED_LOADBALANCER_VIP address on the cluster VPC${INGRESS_ADDRESS:+ named $INGRESS_ADDRESS} (internal-edge module)"
  ga="$(g compute addresses list --global --filter='addressType=EXTERNAL' --format='value(name)' | tr '\n' ' ' || true)"
  [[ -z "$ga" ]] || warn "global external address(es) exist ($ga): not used by the internal profile; do not point DNS at them"
else
  name="${INGRESS_ADDRESS:-agent-relay-ingress}"
  ga="$(g compute addresses describe "$name" --global --format='value[separator=" "](address,addressType,status)' || true)"
  [[ "$ga" == *EXTERNAL* ]] && pass "global external address $name: $ga" || miss "global EXTERNAL address $name (step 6)"
  pos="$(g compute networks subnets list --regions "$REGION" --filter='purpose=REGIONAL_MANAGED_PROXY' --format='value(name)' | tr '\n' ' ' || true)"
  [[ -z "$pos" ]] || warn "proxy-only subnet $pos exists: that belongs to the internal profile; check you did not mix profiles"
  if [[ "$PROFILE" == cloudflare ]]; then
    if [[ -n "${SECURITY_POLICY:-}" ]]; then
      sp="$(g compute security-policies describe "$SECURITY_POLICY" --format='value(name)' || true)"
    else
      sp="$(g compute security-policies list --format='value(name)' | tr '\n' ' ' || true)"
    fi
    if [[ -z "$sp" ]]; then
      miss "Cloud Armor policy that admits only Cloudflare with the origin header (3-EDGE-HARDENING.md §3)"
    else
      attached="$(g compute backend-services list --global --format='value(securityPolicy.basename())' | sort -u | tr '\n' ' ' || true)"
      for pol in $sp; do
        if grep -qw -- "$pol" <<<"$attached"; then
          pass "Cloud Armor policy $pol is attached to a backend service"
          # Heuristic only: a header deny rule is necessary, not proof of the
          # origin-header rule, so this never prints PASS.
          if ! pj="$(g compute security-policies describe "$pol" --format=json)"; then
            warn "Cloud Armor policy $pol rules not checked (could not read the policy)"
          elif jq -e '[.rules[]? | select((.action // "") | startswith("deny")) | .match.expr.expression // "" | select(test("request\\.headers") and (test("request\\.headers\\[.host.\\]") | not))] | length > 0' <<<"$pj" >/dev/null; then
            warn "Cloud Armor policy $pol has a deny rule on a request header: confirm it rejects requests without the correct origin header"
          else
            warn "Cloud Armor policy $pol has no deny rule on a request header: check it admits only requests with the origin header"
          fi
        else
          warn "Cloud Armor policy $pol is not attached to any backend service yet (the chart attaches it at install)"
        fi
      done
    fi
    if (( kube_ok )); then
      kerr="$(kubectl --context "$kctx" -n "$NAMESPACE" get secret agent-relay-origin-tls -o name 2>&1 >/dev/null)"
      if [[ -z "$kerr" ]]; then
        pass "origin certificate Secret $NAMESPACE/agent-relay-origin-tls"
      elif grep -q NotFound <<<"$kerr"; then
        : >"$DENIED"; miss "origin certificate Secret $NAMESPACE/agent-relay-origin-tls (Cloudflare Origin CA, 3-EDGE-HARDENING.md §3)"
      else
        warn "origin certificate Secret $NAMESPACE/agent-relay-origin-tls not checked (could not read: $(head -1 <<<"$kerr"))"
      fi
    else
      warn "origin certificate Secret $NAMESPACE/agent-relay-origin-tls not checked (no cluster access)"
    fi
  fi
fi

head_ "Data services"
check
psa=""
while IFS='|' read -r n net; do
  on_network "$net" && psa="$n"
done < <(g compute addresses list --global --filter='purpose=VPC_PEERING' --format='value[separator="|"](name,network)')
[[ -n "$psa" ]] && pass "Private Services Access range on the cluster VPC: $psa" || miss "Private Services Access range on the cluster VPC"

check
if [[ -n "${CLOUD_SQL_INSTANCE:-}" ]]; then
  sql="$(g sql instances describe "$CLOUD_SQL_INSTANCE" --format=json | jq -s . || true)"
else
  sql="$(g sql instances list --format=json || true)"
fi
sql_ok=""; sql_bad=""
while IFS='|' read -r iname ver ca priv pnet dns ireg; do
  [[ -n "$iname" ]] || continue
  if [[ "$ver" == POSTGRES_17 && "$ca" == GOOGLE_MANAGED_CAS_CA && "$priv" == true && "$ireg" == "$REGION" ]] && on_network "$pnet"; then
    sql_ok="$iname"; sql_dns="$dns"; sql_ip="$(jq -r --arg n "$iname" '.[] | select(.name==$n) | [.ipAddresses[]? | select(.type=="PRIVATE") | .ipAddress][0] // ""' <<<"$sql")"
  else
    sql_bad="$sql_bad $iname($ver,${ca:-?},private=$priv,$ireg)"
  fi
done < <(jq -r '.[] | [.name, .databaseVersion, (.settings.ipConfiguration.serverCaMode // ""), ([.ipAddresses[]? | select(.type=="PRIVATE")] | length > 0), (.settings.ipConfiguration.privateNetwork // ""), ([.dnsNames[]? | select(.connectionType=="PRIVATE_SERVICES_ACCESS") | .name][0] // ""), (.region // "")] | map(tostring) | join("|")' <<<"${sql:-[]}" 2>/dev/null)
if [[ -n "$sql_ok" ]]; then
  pass "Cloud SQL $sql_ok (POSTGRES_17, GOOGLE_MANAGED_CAS_CA, $REGION, private IP on the cluster VPC)"
  zone_ok=""
  dns_denied=0
  if [[ -n "$sql_dns" ]]; then
    zones="$(g dns managed-zones list --filter='visibility=private' --format='value[separator="|"](name,dnsName,privateVisibilityConfig.networks[].networkUrl.list(separator=";"))' || true)"
    denied && dns_denied=1
    # The instance's own zone, or an enclosing one such as sql-psa.goog. Cloud
    # DNS answers from the most specific matching zone, so check only that one.
    best=""; best_len=0
    while IFS='|' read -r z zdns nets_; do
      [[ -n "$z" ]] || continue
      [[ "$sql_dns" == "$zdns" || "$sql_dns" == *".$zdns" ]] || continue
      if [[ -n "$network" ]]; then
        on_vpc=0; IFS=';' read -ra zone_nets <<<"$nets_"
        for u in "${zone_nets[@]}"; do [[ "$(netpath "$u")" == "$network" ]] && on_vpc=1; done
        (( on_vpc )) || continue
      fi
      (( ${#zdns} > best_len )) && { best="$z"; best_len=${#zdns}; }
    done <<<"$zones"
    if [[ -n "$best" ]]; then
      rr="$(g dns record-sets list --zone "$best" --name "$sql_dns" --type A --format='value(rrdatas[0])' || true)"
      denied && dns_denied=1
      [[ -n "$rr" && "$rr" == "$sql_ip" ]] && zone_ok="$best"
    fi
  fi
  if [[ -n "$zone_ok" ]]; then
    pass "private DNS zone $zone_ok resolves $sql_dns to $sql_ip on the cluster VPC"
  else
    (( dns_denied )) && echo denied >"$DENIED" || : >"$DENIED"
    miss "private DNS zone on the cluster VPC with an A record ${sql_dns:-<instance>.sql-psa.goog.} -> ${sql_ip:-private IP}"
  fi
else
  miss "Cloud SQL for PostgreSQL 17, GOOGLE_MANAGED_CAS_CA, in $REGION, private IP on the cluster VPC${sql_bad:+ (not suitable:$sql_bad)}"
fi

check
if [[ -n "${SESSIONS_BUCKET:-}" ]]; then
  bj="$(g storage buckets describe "gs://$SESSIONS_BUCKET" --format=json || true)"
  if [[ -z "$bj" ]]; then
    miss "sessions bucket $SESSIONS_BUCKET"
  else
    loc="$(jq -r '.location // ""' <<<"$bj" | tr '[:upper:]' '[:lower:]')"
    ubla="$(jq -r '.uniform_bucket_level_access // .iamConfiguration.uniformBucketLevelAccess.enabled // false' <<<"$bj")"
    pap="$(jq -r '.public_access_prevention // .iamConfiguration.publicAccessPrevention // ""' <<<"$bj")"
    [[ "$loc" == "$REGION" && "$ubla" == true && "$pap" == enforced ]] && pass "sessions bucket $SESSIONS_BUCKET ($loc, uniform access, public access prevention enforced)" \
      || miss "sessions bucket $SESSIONS_BUCKET must be in $REGION with uniform access and public access prevention enforced (is $loc, ubla=$ubla, pap=${pap:-unset})"
  fi
else
  b="$(g storage buckets list --format='value(name)' | grep -v -x -e "$STATE_BUCKET" | tr '\n' ' ' || true)"
  [[ -n "$b" ]] && warn "buckets present ($b): set SESSIONS_BUCKET to check the sessions bucket and its grants" || miss "sessions bucket"
fi

check
if [[ -n "${REDIS_INSTANCE:-}" ]]; then
  r="$(g redis instances describe "$REDIS_INSTANCE" --region "$REGION" --format=json | jq -s . || true)"
else
  r="$(g redis instances list --region "$REGION" --format=json || true)"
fi
redis_ok=""; redis_bad=""
while IFS='|' read -r rname tier te auth anet; do
  [[ -n "$rname" ]] || continue
  if [[ "$tier" == STANDARD_HA && "$te" == SERVER_AUTHENTICATION && "$auth" == false ]] && on_network "$anet"; then redis_ok="$rname ($tier)"; else redis_bad="$redis_bad $rname($tier,${te:-none},auth=$auth)"; fi
done < <(jq -r '.[] | [(.name | split("/") | last), .tier, (.transitEncryptionMode // ""), (.authEnabled // false), (.authorizedNetwork // "")] | map(tostring) | join("|")' <<<"${r:-[]}" 2>/dev/null)
[[ -n "$redis_ok" ]] && pass "Memorystore $redis_ok, TLS, AUTH off, on the cluster VPC" || miss "Memorystore in $REGION, STANDARD_HA, transit encryption SERVER_AUTHENTICATION, AUTH off, on the cluster VPC${redis_bad:+ (not suitable:$redis_bad)}"

check
# Pull delivery: no push endpoint and no BigQuery or Cloud Storage export.
PULL='(.pushConfig.pushEndpoint // "") == "" and .bigqueryConfig == null and .cloudStorageConfig == null'
if [[ -n "${PUBSUB_TOPIC:-}" && -n "${PUBSUB_SUBSCRIPTION:-}" ]]; then
  t="$(g pubsub topics describe "${PUBSUB_TOPIC##*/}" --format='value(name)' || true)"
  [[ -n "$t" ]] && pass "Pub/Sub topic ${PUBSUB_TOPIC##*/}" || miss "Pub/Sub topic ${PUBSUB_TOPIC##*/}"
  sj="$(g pubsub subscriptions describe "${PUBSUB_SUBSCRIPTION##*/}" --format=json || true)"
  if [[ -z "$sj" ]]; then
    miss "Pub/Sub subscription ${PUBSUB_SUBSCRIPTION##*/}"
  else
    st="$(jq -r '.topic // ""' <<<"$sj")"; dl="$(jq -r '.deadLetterPolicy.deadLetterTopic // ""' <<<"$sj")"
    want_topic="${t:-projects/$PROJECT/topics/${PUBSUB_TOPIC##*/}}"
    jq -e "$PULL" <<<"$sj" >/dev/null && pass "subscription ${PUBSUB_SUBSCRIPTION##*/} is a pull subscription" || miss "subscription ${PUBSUB_SUBSCRIPTION##*/} must be a pull subscription (it has a push endpoint or a BigQuery/Cloud Storage export)"
    [[ "$st" == "$want_topic" ]] && pass "subscription ${PUBSUB_SUBSCRIPTION##*/} reads $want_topic" || miss "subscription ${PUBSUB_SUBSCRIPTION##*/} reads $st, not $want_topic"
    if [[ -n "$dl" ]] && g pubsub topics describe "${dl##*/}" --format='value(name)' >/dev/null; then
      pass "dead-letter topic ${dl##*/}"
      dls=""; dl_denied=0
      cands="$(g pubsub topics list-subscriptions "${dl##*/}" --format='value(name)' || true)"
      denied && dl_denied=1
      while read -r cand; do
        [[ -n "$cand" ]] || continue
        # Accept only a subscription whose read succeeded and shows pull delivery.
        if cj="$(g pubsub subscriptions describe "${cand##*/}" --format=json)"; then
          jq -e "$PULL" <<<"$cj" >/dev/null && dls="${cand##*/}"
        else
          denied && dl_denied=1
        fi
      done <<<"$cands"
      if [[ -n "$dls" ]]; then
        pass "dead-letter pull subscription $dls"
      else
        (( dl_denied )) && echo denied >"$DENIED" || : >"$DENIED"
        miss "a pull subscription on dead-letter topic ${dl##*/}"
      fi
    else
      miss "dead-letter policy and topic on ${PUBSUB_SUBSCRIPTION##*/}"
    fi
  fi
else
  topics="$(g pubsub topics list --format='value(name.basename())' | tr '\n' ' ' || true)"
  [[ -n "$topics" ]] && warn "Pub/Sub topics present ($topics): set PUBSUB_TOPIC and PUBSUB_SUBSCRIPTION to check the pipeline queue" || miss "Pub/Sub pipeline topic, subscription and dead-letter topic"
fi

head_ "Images and identity"
check
ar="$(g artifacts repositories describe "$MIRROR_REPO" --location "$REGION" --format='value(name)' || true)"
if [[ -n "$ar" ]]; then
  pass "Artifact Registry mirror $MIRROR_REPO"
  cljson="${cl:-}"; [[ -n "$cljson" ]] || cljson='{}'
  number="$(g projects describe "$PROJECT" --format='value(projectNumber)' || true)"
  readers="$(g artifacts repositories get-iam-policy "$MIRROR_REPO" --location "$REGION" --format=json | jq -r '.bindings[]? | select(.role=="roles/artifactregistry.reader" or .role=="roles/artifactregistry.admin" or .role=="roles/artifactregistry.repoAdmin") | .members[]?' || true)"
  while read -r node_sa; do
    if [[ "$node_sa" == default ]]; then
      [[ -n "$number" ]] || { warn "default node service account not checked (project number unreadable)"; continue; }
      node_sa="$number-compute@developer.gserviceaccount.com"
    fi
    if grep -qxF -- "serviceAccount:$node_sa" <<<"$readers"; then
      pass "node service account $node_sa can pull from $MIRROR_REPO"
    else
      warn "node service account $node_sa has no reader grant on $MIRROR_REPO itself (a project-level roles/artifactregistry.reader also works; check image pulls)"
    fi
  done < <(jq -r '[.nodePools[]? | (.config.serviceAccount // "default")] | if length == 0 then ["default"] else . end | unique[]' <<<"$cljson")
else
  miss "Artifact Registry repository $MIRROR_REPO in $REGION (step 5)"
fi
if [[ -n "${SESSIONS_BUCKET:-}" ]]; then
  check
  [[ -n "${number:-}" ]] || number="$(g projects describe "$PROJECT" --format='value(projectNumber)' || true)"
  if [[ -z "$number" ]]; then
    warn "roles/storage.objectUser on $SESSIONS_BUCKET not checked (project number unreadable)"
  else
    policy="$(g storage buckets get-iam-policy "gs://$SESSIONS_BUCKET" --format=json || true)"
    [[ -n "$policy" ]] || policy='{}'
    # Unconditional grants verify access; a conditional one may cover only part of the bucket.
    members="$(jq -r '.bindings[]? | select(.role=="roles/storage.objectUser" and .condition == null) | .members[]?' <<<"$policy" 2>/dev/null)"
    cmembers="$(jq -r '.bindings[]? | select(.role=="roles/storage.objectUser" and .condition != null) | .members[]?' <<<"$policy" 2>/dev/null)"
    absent=""; conditional=""
    for sa in "$HELM_RELEASE-worker" "$HELM_RELEASE-alleyoop" "$HELM_RELEASE-session-ingest-api" agent-relay-read-api agent-relay-search-indexer; do
      want="principal://iam.googleapis.com/projects/$number/locations/global/workloadIdentityPools/$PROJECT.svc.id.goog/subject/ns/$NAMESPACE/sa/$sa"
      if grep -qxF -- "$want" <<<"$members"; then
        :
      elif grep -qxF -- "$want" <<<"$cmembers"; then
        conditional="$conditional $sa"
      else
        absent="$absent $sa"
      fi
    done
    if [[ -n "$absent" ]]; then
      miss "roles/storage.objectUser on $SESSIONS_BUCKET for:$absent"
    elif [[ -n "$conditional" ]]; then
      warn "roles/storage.objectUser on $SESSIONS_BUCKET is conditional for:$conditional (check the condition covers every object)"
    else
      pass "roles/storage.objectUser on $SESSIONS_BUCKET for all 5 pipeline service accounts"
    fi
  fi
else
  warn "set SESSIONS_BUCKET to check its Workload Identity grants"
fi

head_ "Secrets (names only)"
check
if [[ -n "${ADMIN_SECRET:-}" ]]; then
  adm="$(g secrets describe "${ADMIN_SECRET##*/}" --format='value(name)' || true)"
  [[ -n "$adm" ]] && pass "Cloud SQL admin password secret ${ADMIN_SECRET##*/}" || miss "Cloud SQL admin password secret ${ADMIN_SECRET##*/}"
else
  adm="$(g secrets list --filter='name~admin' --format='value(name.basename())' | tr '\n' ' ' || true)"
  [[ -n "$adm" ]] && warn "set ADMIN_SECRET to check the Cloud SQL admin password secret (admin-like names: $adm)" || miss "Cloud SQL admin password secret (no secret with admin in its name; set ADMIN_SECRET if it has another name)"
fi
gen="$(g secrets list --filter='name~/agent-relay--' --format='value(name)' | wc -l | tr -d ' ')"
if [[ "$gen" -ge 19 ]]; then
  pass "$gen generated install secrets in Secret Manager (step 10 c/d)"
else
  warn "$gen of 19 generated install secrets in Secret Manager: fine with step 10 a/b (Kubernetes Secrets only), needed for c/d"
fi

head_ "Terraform state"
check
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
echo "RESULT: $missing MISSING. Create them and run again. To reuse an existing Cloud SQL instance or bucket, follow the install guide's bring-your-own section for the release you install."
exit 1
