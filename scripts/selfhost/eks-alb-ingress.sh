#!/usr/bin/env bash
#
# Prints the ALB Ingress for an agent-relay release on EKS (Auto Mode's
# built-in ALB controller, IngressClass "alb", or the AWS Load Balancer
# Controller with the same annotations). The chart ships only the GKE edge
# (gkeIngress), so on EKS the edge is applied next to the release:
#
#   EKS_ALB_DOMAIN=relay.example.com EKS_ALB_CERT_ARN=arn:aws:acm:... \
#     scripts/selfhost/eks-alb-ingress.sh agent-relay | kubectl apply -f -
#
# One internet-facing ALB with host rules, the same layout as the GKE edge:
#
#   <domain>          dashboard, with /cloud/api, /login and /relay-node
#                     (relay-node broker routes and node WebSocket) routed to
#                     the control API
#   api.<domain>      control API
#   cast.<domain>     Relaycast
#   history.<domain>  native History: the Sessions read API and the ingest edge
#                     (only with EKS_ALB_HISTORY=true, the default)
#
# TLS terminates at the ALB with the ACM certificate EKS_ALB_CERT_ARN (it must
# cover all four names); port 80 redirects to 443. Health-check paths come
# from each Service's alb.ingress.kubernetes.io/healthcheck-path annotation
# (values-eks.yaml), so each target group checks its backend on its own path.
#
# The edge denials of the GKE Ingress answer at the ALB with a fixed 404:
# /internal on api and cast, and Relaycast's workspace-create paths. The ALB
# does not collapse a leading "//" and an Exact/Prefix Ingress path may not
# contain "//", so "//internal*" is denied with an ImplementationSpecific
# path (the ALB's own wildcard syntax). The controller orders a host's rules
# Exact, then Prefix, then ImplementationSpecific (in spec order), so the api
# and cast catch-alls are ImplementationSpecific "/*" listed after it; a
# Prefix "/" catch-all would win first.
#
# The history.<domain> origin routes only to native History (the standalone
# RelayHistory server was removed). Native session ingest (EKS_ALB_INGEST,
# default true whenever the history host is on and not read-only) shares that
# origin, so it needs no new name on the certificate. The four public ingest
# paths in docs/self-hosted-native-ingest.md go to the ingest edge Service as
# Exact paths and /internal is denied as on api and cast. The ingest edge
# receives all of /v1/delivery (delivery records stay on the read API),
# /v1/turns and /v1/onboarding; the read API receives its read paths, and
# anything else on that host is a fixed 404 at the edge
# (docs/self-hosted-no-relayauth.md). Exact paths match any method: the ingest
# edge refuses the wrong one. Services without their own health-check
# annotation use /healthz from an Ingress-level default, which a Service
# annotation overrides; it is the one path both backends serve.
# EKS_ALB_HISTORY_READ_ONLY=true (with EKS_ALB_INGEST unset or false) publishes
# only the read API on that host. EKS_ALB_HISTORY_LEGACY_SERVICE, which kept a
# standalone RelayHistory behind the origin, is refused.
#
# Flows on relayfile-control (off by default; EKS_ALB_RELAYFILE_CONTROL=true)
# route /api/v1/{flows,workers,workflows} on api.<domain> and the
# /cloud/api/v1/{flows,workers,workflows} aliases on <domain> and api.<domain>
# to that Service instead of the control API. EKS_ALB_RELAYFILE_CONTROL_SERVICE
# defaults to relayfile-control and EKS_ALB_RELAYFILE_CONTROL_PORT to 3100. The
# Service needs its own alb.ingress.kubernetes.io/healthcheck-path annotation.
#
# EKS_ALB_CHIEF_SERVICE (default empty) sends the dashboard's Chief calls on
# <domain> to a separately installed relaychief-control Service, port
# EKS_ALB_CHIEF_PORT (default 3200), ahead of the control API. Those routes need
# a wildcard for the workspace id, and wildcards are ImplementationSpecific, so
# with Chief on, this host's Prefix paths become Exact plus ordered wildcards.
#
# EKS_ALB_SCHEME (default internet-facing) is the ALB scheme: internal puts the
# ALB on the VPC's private subnets only (reach it over a VPN or peering; the
# DNS records still point at its name). EKS_ALB_INBOUND_CIDRS (default empty:
# the controller's default, 0.0.0.0/0) is a comma-separated list of source
# CIDRs allowed to reach the ALB, e.g. a corporate VPN range.
#
# Modes (default: print the Ingress, nothing else):
#
#   --check-backends  read-only: every backend Service and port the Ingress
#                     routes to exists in the namespace (an Ingress whose
#                     Service or port is missing gets an empty target group).
#   --apply           --check-backends, then kubectl apply, then --verify.
#   --verify          read-only: wait for the ALB address, then until every
#                     backend has a target group and every target in them is
#                     exactly "healthy" (no target group, or one with no
#                     targets, is not healthy). Fails after
#                     EKS_ALB_WAIT_SECONDS (default 600), polling every
#                     EKS_ALB_POLL_SECONDS (default 15). Needs the AWS CLI
#                     with elasticloadbalancing:Describe*, and jq.
#
# EKS_ALB_KUBE_CONTEXT selects a kubectl context for those modes; the AWS
# region is AWS_REGION, else the one in the ALB's DNS name.
#
#   EKS_ALB_DOMAIN=... EKS_ALB_CERT_ARN=... EKS_ALB_SCHEME=internal \
#     scripts/selfhost/eks-alb-ingress.sh --apply agent-relay

set -euo pipefail
MODE=print
NS=agent-relay
for arg in "$@"; do
  case "$arg" in
    --check-backends) MODE=check-backends ;;
    --apply) MODE=apply ;;
    --verify) MODE=verify ;;
    -*) printf 'unknown option %s (--check-backends, --apply or --verify)\n' "$arg" >&2; exit 2 ;;
    *) NS="$arg" ;;
  esac
done
SCHEME="${EKS_ALB_SCHEME:-internet-facing}"
[[ "$SCHEME" == internet-facing || "$SCHEME" == internal ]] ||
  { printf '%s\n' 'EKS_ALB_SCHEME must be internet-facing or internal' >&2; exit 2; }
INBOUND_CIDRS="${EKS_ALB_INBOUND_CIDRS:-}"
CIDR='([0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}|[0-9a-fA-F:]*:[0-9a-fA-F:]*/[0-9]{1,3})'
[[ -z "$INBOUND_CIDRS" || "$INBOUND_CIDRS" =~ ^$CIDR(,$CIDR)*$ ]] ||
  { printf '%s\n' 'EKS_ALB_INBOUND_CIDRS must be comma-separated CIDRs (e.g. 10.0.0.0/8,192.168.0.0/16), no spaces' >&2; exit 2; }
INBOUND_ANNOTATION=""
[[ -z "$INBOUND_CIDRS" ]] ||
  INBOUND_ANNOTATION=$'\n    alb.ingress.kubernetes.io/inbound-cidrs: "'"$INBOUND_CIDRS"'"'
CLASS="${EKS_INGRESS_CLASS:-alb}"
DOMAIN="${EKS_ALB_DOMAIN:?EKS_ALB_DOMAIN=<base domain> is required}"
CERT="${EKS_ALB_CERT_ARN:?EKS_ALB_CERT_ARN=<ACM certificate ARN> is required}"
HISTORY="${EKS_ALB_HISTORY:-true}"
# Read API only on history.<domain>, for installs with no ingest edge yet. Upload
# paths then answer the fixed 404 rather than a missing backend.
HISTORY_READ_ONLY="${EKS_ALB_HISTORY_READ_ONLY:-false}"
# The ingest edge is on whenever the history host is published and not read-only.
INGEST_DEFAULT=false
[[ "$HISTORY" == true && "$HISTORY_READ_ONLY" != true ]] && INGEST_DEFAULT=true
INGEST="${EKS_ALB_INGEST:-$INGEST_DEFAULT}"
INGEST_SVC="${EKS_ALB_INGEST_SERVICE:-agent-relay-ingest-edge}"
INGEST_PORT="${EKS_ALB_INGEST_PORT:-80}"
READ_API_SVC="${EKS_ALB_READ_API_SERVICE:-agent-relay-read-api}"
READ_API_PORT="${EKS_ALB_READ_API_PORT:-80}"
RELAYFILE_CONTROL="${EKS_ALB_RELAYFILE_CONTROL:-false}"
RELAYFILE_CONTROL_SVC="${EKS_ALB_RELAYFILE_CONTROL_SERVICE:-relayfile-control}"
RELAYFILE_CONTROL_PORT="${EKS_ALB_RELAYFILE_CONTROL_PORT:-3100}"
NAME="${EKS_ALB_INGRESS_NAME:-agent-relay}"
CONTROL_SVC="${EKS_ALB_CONTROL_SERVICE:-relay-control}"
WEBAPP_SVC="${EKS_ALB_WEBAPP_SERVICE:-relay-webapp}"
CHIEF_SVC="${EKS_ALB_CHIEF_SERVICE:-}"
CHIEF_PORT="${EKS_ALB_CHIEF_PORT:-3200}"
if [[ -n "$CHIEF_SVC" ]]; then
  [[ ${#CHIEF_SVC} -le 63 && "$CHIEF_SVC" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] ||
    { printf '%s\n' 'EKS_ALB_CHIEF_SERVICE must be a DNS label' >&2; exit 2; }
  [[ "$CHIEF_PORT" =~ ^[1-9][0-9]{0,4}$ && "$CHIEF_PORT" -le 65535 ]] ||
    { printf '%s\n' 'EKS_ALB_CHIEF_PORT must be 1-65535' >&2; exit 2; }
fi
for service in "$CONTROL_SVC" "$WEBAPP_SVC"; do
  [[ ${#service} -le 63 && "$service" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] ||
    { printf '%s\n' 'Control/Webapp Service overrides must be DNS labels' >&2; exit 2; }
done
[[ "$INGEST" == true || "$INGEST" == false ]] ||
  { printf '%s\n' 'EKS_ALB_INGEST must be true or false' >&2; exit 2; }
[[ -z "${EKS_ALB_HISTORY_LEGACY_SERVICE:-}" ]] ||
  { printf '%s\n' 'EKS_ALB_HISTORY_LEGACY_SERVICE was removed: the history host routes only to native History (read API and ingest edge)' >&2; exit 2; }
if [[ "$HISTORY" == true && "$HISTORY_READ_ONLY" != true && "$INGEST" != true ]]; then
  printf '%s\n' 'EKS_ALB_INGEST=false needs EKS_ALB_HISTORY_READ_ONLY=true: the history host has no standalone RelayHistory backend' >&2
  exit 2
fi
[[ "$RELAYFILE_CONTROL" == true || "$RELAYFILE_CONTROL" == false ]] ||
  { printf '%s\n' 'EKS_ALB_RELAYFILE_CONTROL must be true or false' >&2; exit 2; }
if [[ "$RELAYFILE_CONTROL" == true ]]; then
  [[ ${#RELAYFILE_CONTROL_SVC} -le 63 && "$RELAYFILE_CONTROL_SVC" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] ||
    { printf '%s\n' 'EKS_ALB_RELAYFILE_CONTROL_SERVICE must be a DNS label' >&2; exit 2; }
  [[ "$RELAYFILE_CONTROL_PORT" =~ ^[1-9][0-9]{0,4}$ && "$RELAYFILE_CONTROL_PORT" -le 65535 ]] ||
    { printf '%s\n' 'EKS_ALB_RELAYFILE_CONTROL_PORT must be 1-65535' >&2; exit 2; }
fi
[[ "$HISTORY_READ_ONLY" == true || "$HISTORY_READ_ONLY" == false ]] ||
  { printf '%s\n' 'EKS_ALB_HISTORY_READ_ONLY must be true or false' >&2; exit 2; }
if [[ "$HISTORY_READ_ONLY" == true ]]; then
  [[ "$HISTORY" == true && "$INGEST" == false ]] ||
    { printf '%s\n' 'EKS_ALB_HISTORY_READ_ONLY=true needs EKS_ALB_HISTORY=true and EKS_ALB_INGEST=false' >&2; exit 2; }
  [[ ${#READ_API_SVC} -le 63 && "$READ_API_SVC" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] ||
    { printf '%s\n' 'Read API Service override must be a DNS label' >&2; exit 2; }
  [[ "$READ_API_PORT" =~ ^[1-9][0-9]{0,4}$ && "$READ_API_PORT" -le 65535 ]] ||
    { printf '%s\n' 'Read API port must be 1-65535' >&2; exit 2; }
fi
INGEST_HEALTHCHECK=""
if [[ "$HISTORY_READ_ONLY" == true ]]; then
  INGEST_HEALTHCHECK=$'\n    alb.ingress.kubernetes.io/healthcheck-path: /healthz'
fi
if [[ "$INGEST" == true ]]; then
  [[ "$HISTORY" == true ]] ||
    { printf '%s\n' 'EKS_ALB_INGEST=true needs the history host (EKS_ALB_HISTORY=true)' >&2; exit 2; }
  for service in "$INGEST_SVC" "$READ_API_SVC"; do
    [[ ${#service} -le 63 && "$service" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] ||
      { printf '%s\n' 'Ingest/read API Service overrides must be DNS labels' >&2; exit 2; }
  done
  for port in "$INGEST_PORT" "$READ_API_PORT"; do
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ && "$port" -le 65535 ]] ||
      { printf '%s\n' 'Ingest/read API ports must be 1-65535' >&2; exit 2; }
  done
  INGEST_HEALTHCHECK=$'\n    alb.ingress.kubernetes.io/healthcheck-path: /healthz'
fi
deny() {
  printf '%s\n' \
    "          - path: $1" \
    "            pathType: $2" \
    "            backend: { service: { name: edge-deny, port: { name: use-annotation } } }"
}

route() { # path service port [pathType]
  printf '%s\n' \
    "          - path: $1" \
    "            pathType: ${4:-Prefix}" \
    "            backend: { service: { name: $2, port: { number: $3 } } }"
}

flows_routes() { # base path; a no-op unless EKS_ALB_RELAYFILE_CONTROL=true
  [[ "$RELAYFILE_CONTROL" == true ]] || return 0
  local resource
  for resource in flows workers workflows; do
    route "$1/$resource" "$RELAYFILE_CONTROL_SVC" "$RELAYFILE_CONTROL_PORT"
  done
}

host() {
  printf '%s\n' "    - host: $1" "      http:" "        paths:"
}

render_ingress() {
cat <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: ${NAME}
  namespace: ${NS}
  annotations:${INGEST_HEALTHCHECK}
    alb.ingress.kubernetes.io/scheme: ${SCHEME}${INBOUND_ANNOTATION}
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP": 80}, {"HTTPS": 443}]'
    alb.ingress.kubernetes.io/ssl-redirect: "443"
    alb.ingress.kubernetes.io/certificate-arn: ${CERT}
    alb.ingress.kubernetes.io/ssl-policy: ELBSecurityPolicy-TLS13-1-2-2021-06
    alb.ingress.kubernetes.io/load-balancer-attributes: idle_timeout.timeout_seconds=3600
    alb.ingress.kubernetes.io/actions.edge-deny: >-
      {"type":"fixed-response","fixedResponseConfig":{"contentType":"text/plain","statusCode":"404","messageBody":"not found"}}
spec:
  ingressClassName: ${CLASS}
  tls:
    - hosts: [${DOMAIN}, api.${DOMAIN}, cast.${DOMAIN}$([[ "$HISTORY" == true ]] && printf ', history.%s' "$DOMAIN")]
  rules:
EOF

host "$DOMAIN"
flows_routes /cloud/api/v1
# Keep in step with relay-webapp.controlPaths and the Azure dashboard rule.
control_paths=(/cloud/api /login /relay-node
  /mcp /cloud/mcp
  /.well-known/oauth-protected-resource
  /.well-known/oauth-authorization-server
  /.well-known/openid-configuration
  /cloud/.well-known /cloud/oauth)
if [[ -n "$CHIEF_SVC" ]]; then
  for path in "${control_paths[@]}"; do
    route "$path" "$CONTROL_SVC" 80 Exact
  done
  for prefix in /cloud/api/v1 /api/v1; do
    route "\"$prefix/workspaces/*/chiefs\"" "$CHIEF_SVC" "$CHIEF_PORT" ImplementationSpecific
    route "\"$prefix/workspaces/*/chiefs/*\"" "$CHIEF_SVC" "$CHIEF_PORT" ImplementationSpecific
  done
  for path in "${control_paths[@]}"; do
    route "\"$path/*\"" "$CONTROL_SVC" 80 ImplementationSpecific
  done
  route '"/*"' "$WEBAPP_SVC" 8080 ImplementationSpecific
else
  for path in "${control_paths[@]}"; do
    route "$path" "$CONTROL_SVC" 80
  done
  route / "$WEBAPP_SVC" 8080
fi

host "api.$DOMAIN"
deny /internal Prefix
deny '"//internal*"' ImplementationSpecific
flows_routes /cloud/api/v1
flows_routes /api/v1
if [[ -n "$CHIEF_SVC" ]]; then
  for prefix in /cloud/api/v1 /api/v1; do
    route "\"$prefix/workspaces/*/chiefs\"" "$CHIEF_SVC" "$CHIEF_PORT" ImplementationSpecific
    route "\"$prefix/workspaces/*/chiefs/*\"" "$CHIEF_SVC" "$CHIEF_PORT" ImplementationSpecific
  done
fi
route '"/*"' "$CONTROL_SVC" 80 ImplementationSpecific

host "cast.$DOMAIN"
deny /internal Prefix
deny '"//internal*"' ImplementationSpecific
deny /v1/workspaces Exact
deny /v1/workspaces/ Exact
route '"/*"' relaycast 8787 ImplementationSpecific

if [[ "$HISTORY" == true ]]; then
  host "history.$DOMAIN"
  if [[ "$HISTORY_READ_ONLY" == true ]]; then
    for path in /v1/delivery/records /v1/cli/login /v1/events /v1/auth/token/revoke; do
      route "$path" "$READ_API_SVC" "$READ_API_PORT" Exact
    done
    route /v1/sessions "$READ_API_SVC" "$READ_API_PORT" Prefix
    route /v1/digest "$READ_API_SVC" "$READ_API_PORT" Prefix
    route /v1/relayfacts "$READ_API_SVC" "$READ_API_PORT" Prefix
    route /v1/coordination "$READ_API_SVC" "$READ_API_PORT" Prefix
    deny /internal Prefix
    deny '"//internal*"' ImplementationSpecific
    deny '"/*"' ImplementationSpecific
  else
    for path in /v1/delivery/batches /v1/turns/batches /v1/delivery/limits /v1/auth/token/refresh; do
      route "$path" "$INGEST_SVC" "$INGEST_PORT" Exact
    done
    # The ingest edge owns /v1/delivery/*, /v1/turns/* and /v1/onboarding/*,
    # except delivery records, which the read API serves (relayhistory-pipeline
    # docs/selfhost-composition.md section 2). The controller orders Exact
    # before Prefix.
    for path in /v1/delivery/records /v1/cli/login /v1/events /v1/auth/token/revoke; do
      route "$path" "$READ_API_SVC" "$READ_API_PORT" Exact
    done
    route /v1/sessions "$READ_API_SVC" "$READ_API_PORT" Prefix
    route /v1/digest "$READ_API_SVC" "$READ_API_PORT" Prefix
    route /v1/relayfacts "$READ_API_SVC" "$READ_API_PORT" Prefix
    route /v1/coordination "$READ_API_SVC" "$READ_API_PORT" Prefix
    for path in /v1/delivery /v1/turns /v1/onboarding; do
      route "$path" "$INGEST_SVC" "$INGEST_PORT" Prefix
    done
    deny /internal Prefix
    deny '"//internal*"' ImplementationSpecific
    # Everything not named above is a fixed 404 at the edge, probes included.
    deny '"/*"' ImplementationSpecific
  fi
fi
}

if [[ "$MODE" == print ]]; then
  render_ingress
  exit 0
fi

# --check-backends, --apply and --verify ------------------------------------
for tool in kubectl jq; do
  command -v "$tool" >/dev/null || { printf '%s is required for --%s\n' "$tool" "$MODE" >&2; exit 2; }
done
WAIT_SECONDS="${EKS_ALB_WAIT_SECONDS:-600}"
POLL_SECONDS="${EKS_ALB_POLL_SECONDS:-15}"
[[ "$WAIT_SECONDS" =~ ^[0-9]+$ && "$POLL_SECONDS" =~ ^[0-9]+$ ]] ||
  { printf '%s\n' 'EKS_ALB_WAIT_SECONDS and EKS_ALB_POLL_SECONDS must be whole seconds' >&2; exit 2; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/eks-alb.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
RENDERED="$WORK/ingress.yaml"
render_ingress > "$RENDERED"

kube() {
  if [[ -n "${EKS_ALB_KUBE_CONTEXT:-}" ]]; then
    kubectl --context "$EKS_ALB_KUBE_CONTEXT" -n "$NS" "$@"
  else
    kubectl -n "$NS" "$@"
  fi
}

# "service port" for every Service backend, once each (the edge-deny fixed
# response is an annotation action, not a Service).
backends() {
  grep -oE 'backend: \{ service: \{ name: [a-z0-9-]+, port: \{ number: [0-9]+ \} \} \}' "$RENDERED" |
    sed -E 's/.*name: ([a-z0-9-]+), port: \{ number: ([0-9]+).*/\1 \2/' | sort -u
}

check_backends() {
  local svc port missing=0 err="$WORK/svc.err" json="$WORK/svc.json"
  while read -r svc port; do
    if ! kube get service "$svc" -o json > "$json" 2> "$err"; then
      if grep -q NotFound "$err"; then
        printf 'FAIL backend Service %s/%s does not exist\n' "$NS" "$svc"
      else
        printf "FAIL can't read Service %s/%s: %s\n" "$NS" "$svc" "$(head -c 300 "$err" | tr '\n' ' ')"
      fi
      missing=1
      continue
    fi
    if jq -e --argjson p "$port" '[.spec.ports[]? | select(.port == $p)] | length > 0' "$json" >/dev/null; then
      printf 'PASS backend %s:%s\n' "$svc" "$port"
    else
      printf 'FAIL Service %s/%s has no port %s (has %s)\n' "$NS" "$svc" "$port" \
        "$(jq -r '[.spec.ports[]?.port] | map(tostring) | join(", ")' "$json")"
      missing=1
    fi
  done < <(backends)
  return "$missing"
}

# The verdict over one snapshot: {namespace, backends: [{service, port}],
# targetGroups: [{name, states: [...]}]}. First line READY or NOTREADY, then
# one line per finding. The controller names a target group
# k8s-<namespace, 8 alphanumerics>-<service, 8>-<hash>, so each backend's
# groups are found by that prefix (Services that share the prefix are counted
# together). If no group follows that pattern, the count and health of every
# group on the ALB are checked instead. A group with no targets is not healthy.
# shellcheck disable=SC2016 # a jq program: $names are jq variables
TG_VERDICT='
def san: gsub("[^A-Za-z0-9]"; "");
.namespace as $ns
| .targetGroups as $tgs
| ([$tgs[] | select(.name | startswith("k8s-"))] | length > 0) as $named
| (if $named then
     [.backends | group_by("k8s-" + ($ns | san)[0:8] + "-" + (.service | san)[0:8] + "-")[]
      | ("k8s-" + ($ns | san)[0:8] + "-" + (.[0].service | san)[0:8] + "-") as $p
      | {backends: map("\(.service):\(.port)"), want: length,
         groups: [$tgs[] | select(.name | startswith($p))]}]
   else
     [{backends: [.backends[] | "\(.service):\(.port)"], want: (.backends | length), groups: $tgs}]
   end) as $sets
| [ $sets[]
    | (if (.groups | length) < .want
       then "FAIL \(.backends | join(", ")): \(.groups | length) target group(s) for \(.want) backend(s)"
       else empty end),
      (.groups[]
       | if (.states | length) == 0 then "FAIL target group \(.name): no targets"
         elif all(.states[]; . == "healthy") then "PASS target group \(.name): \(.states | length) healthy"
         else "FAIL target group \(.name): \(.states | join(" "))" end) ] as $lines
| ((if $named then [] else ["WARN no target group is named k8s-<namespace>-<service>-...: checked the count and health of every target group on this ALB"] end) + $lines) as $all
| (if any($all[]; startswith("FAIL")) then "NOTREADY" else "READY" end), $all[]'

# One snapshot of the ALB's target groups; prints the verdict lines, or
# "NOTREADY" and the AWS error.
tg_snapshot() { # hostname region
  local lb tgs name arn states doc="$WORK/doc.json" err="$WORK/aws.err"
  if ! lb="$(aws elbv2 describe-load-balancers --region "$2" --output json 2> "$err" |
        jq -r --arg h "$1" '[.LoadBalancers[]? | select((.DNSName | ascii_downcase) == ($h | ascii_downcase)) | .LoadBalancerArn][0] // empty')"; then
    printf "NOTREADY\nFAIL can't list load balancers in %s: %s\n" "$2" "$(head -c 300 "$err" | tr '\n' ' ')"; return
  fi
  [[ -n "$lb" ]] || { printf 'NOTREADY\nFAIL no load balancer named %s in %s yet\n' "$1" "$2"; return; }
  if ! tgs="$(aws elbv2 describe-target-groups --region "$2" --load-balancer-arn "$lb" --output json 2> "$err" |
        jq -r '.TargetGroups[]? | "\(.TargetGroupName) \(.TargetGroupArn)"')"; then
    printf "NOTREADY\nFAIL can't list target groups: %s\n" "$(head -c 300 "$err" | tr '\n' ' ')"; return
  fi
  : > "$WORK/tgs.jsonl"
  while read -r name arn; do
    [[ -n "$name" ]] || continue
    if ! states="$(aws elbv2 describe-target-health --region "$2" --target-group-arn "$arn" --output json 2> "$err" |
          jq -c '[.TargetHealthDescriptions[]?.TargetHealth.State]')"; then
      printf "NOTREADY\nFAIL can't read target health of %s: %s\n" "$name" "$(head -c 300 "$err" | tr '\n' ' ')"; return
    fi
    jq -cn --arg n "$name" --argjson s "$states" '{name: $n, states: $s}' >> "$WORK/tgs.jsonl"
  done <<< "$tgs"
  backends | jq -R 'split(" ") | {service: .[0], port: (.[1] | tonumber)}' | jq -s . > "$WORK/backends.json"
  jq -n --arg ns "$NS" --slurpfile b "$WORK/backends.json" --slurpfile t "$WORK/tgs.jsonl" \
    '{namespace: $ns, backends: $b[0], targetGroups: $t}' > "$doc"
  jq -r "$TG_VERDICT" "$doc"
}

verify() {
  local name host="" region deadline out
  command -v aws >/dev/null || { printf '%s\n' 'the AWS CLI is required for --verify' >&2; return 2; }
  name="$(sed -n 's/^  name: //p' "$RENDERED" | head -n1)"
  deadline=$(( $(date +%s) + WAIT_SECONDS ))
  printf 'Waiting for the ALB address of Ingress %s/%s (up to %ss)\n' "$NS" "$name" "$WAIT_SECONDS"
  while :; do
    host="$(kube get ingress "$name" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    [[ -n "$host" ]] && break
    if (( $(date +%s) >= deadline )); then
      printf 'FAIL Ingress %s/%s has no ALB address after %ss: kubectl -n %s describe ingress %s (controller events)\n' \
        "$NS" "$name" "$WAIT_SECONDS" "$NS" "$name"
      return 1
    fi
    sleep "$POLL_SECONDS"
  done
  printf 'PASS ALB address %s\n' "$host"
  region="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"
  if [[ -z "$region" && "$host" =~ \.([a-z0-9-]+)\.elb\.amazonaws\.com$ ]]; then region="${BASH_REMATCH[1]}"; fi
  [[ -n "$region" ]] || { printf 'FAIL no AWS region: set AWS_REGION\n'; return 1; }
  printf 'Waiting for a target group per backend and every target healthy (up to %ss in all)\n' "$WAIT_SECONDS"
  while :; do
    out="$(tg_snapshot "$host" "$region")"
    if [[ "$(head -n1 <<< "$out")" == READY ]]; then
      tail -n +2 <<< "$out"
      printf 'PASS every backend has a target group and every target is healthy\n'
      return 0
    fi
    if (( $(date +%s) >= deadline )); then
      tail -n +2 <<< "$out"
      printf 'FAIL not every target is healthy after %ss (above): kubectl -n %s describe ingress %s, and check the backends'"'"' endpoints and health-check paths\n' \
        "$WAIT_SECONDS" "$NS" "$name"
      return 1
    fi
    printf '  waiting: %s\n' "$(grep '^FAIL' <<< "$out" | head -n 3 | tr '\n' ' ' | head -c 300)"
    sleep "$POLL_SECONDS"
  done
}

case "$MODE" in
  check-backends)
    check_backends || { printf 'FAIL a backend is missing: install or fix it before applying the Ingress\n'; exit 1; }
    ;;
  apply)
    check_backends || { printf 'FAIL a backend is missing: not applying the Ingress (an ALB would get empty target groups)\n'; exit 1; }
    kube apply -f "$RENDERED"
    verify
    ;;
  verify)
    verify
    ;;
esac
