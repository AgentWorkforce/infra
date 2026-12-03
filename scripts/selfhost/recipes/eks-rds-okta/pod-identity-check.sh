#!/usr/bin/env bash
# Read-only Pod Identity check for Agent Relay. Needs only the AWS CLI and jq.
#
#   bash pod-identity-check.sh <eks-cluster-name> [region] [namespace] [release]
#
# For each ServiceAccount that needs AWS access it prints the IAM role linked
# to it, or MISSING. It also checks the Pod Identity agent is available.
# Nothing is created or changed.
set -uo pipefail
CLUSTER="${1:?usage: bash pod-identity-check.sh <eks-cluster-name> [region] [namespace] [release]}"
REGION="${2:-${AWS_REGION:-us-west-2}}"
NS="${3:-agent-relay}"
REL="${4:-agent-relay}"
command -v aws >/dev/null || { echo "aws CLI not found"; exit 2; }
command -v jq  >/dev/null || { echo "jq not found"; exit 2; }

# ServiceAccount suffix | what it needs
NEEDED="worker|S3 read/write
session-ingest-api|S3 read/write
search-indexer|S3 read + OpenSearch write
session-read|S3 read + OpenSearch read"

echo "Cluster $CLUSTER ($REGION), namespace $NS"
echo

# The Pod Identity agent: an add-on, or built in on EKS Auto Mode.
agent_bad=0
st="$(aws eks describe-addon --cluster-name "$CLUSTER" --region "$REGION" \
     --addon-name eks-pod-identity-agent --query 'addon.status' --output text 2>/dev/null || true)"
if [[ "$st" == ACTIVE ]]; then
  echo "OK       Pod Identity agent add-on ACTIVE"
elif [[ -n "$st" ]]; then
  echo "MISSING  Pod Identity agent add-on is $st (needs ACTIVE)"; agent_bad=1
elif [[ "$(aws eks describe-cluster --name "$CLUSTER" --region "$REGION" \
           --query 'cluster.computeConfig.enabled' --output text 2>/dev/null)" == "True" ]]; then
  echo "OK       EKS Auto Mode (Pod Identity agent built in)"
else
  echo "MISSING  Pod Identity agent: install the eks-pod-identity-agent add-on"; agent_bad=1
fi
echo

if ! LIST="$(aws eks list-pod-identity-associations --cluster-name "$CLUSTER" --region "$REGION" \
              --namespace "$NS" --output json 2>&1)"; then
  echo "ERROR    could not list associations: $(head -c 200 <<<"$LIST")"
  echo "         (needs eks:ListPodIdentityAssociations and eks:DescribePodIdentityAssociation)"
  exit 2
fi

missing=0; check=0
printf '%-8s %-38s %-28s %s\n' STATUS SERVICEACCOUNT NEEDS ROLE
while IFS='|' read -r suffix needs; do
  sa="$REL-$suffix"
  id="$(jq -r --arg sa "$sa" '[.associations[] | select(.serviceAccount==$sa) | .associationId][0] // empty' <<<"$LIST")"
  if [[ -z "$id" ]]; then
    printf '%-8s %-38s %-28s %s\n' MISSING "$sa" "$needs" "-"; missing=$((missing+1)); continue
  fi
  role="$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER" --region "$REGION" \
            --association-id "$id" --query 'association.roleArn' --output text 2>/dev/null || echo '?')"
  name="${role##*/}"
  if [[ "$role" == "?" ]] || ! aws iam get-role --role-name "$name" >/dev/null 2>&1; then
    printf '%-8s %-38s %-28s %s\n' CHECK "$sa" "$needs" "$role (role not readable or gone)"; check=$((check+1))
  else
    printf '%-8s %-38s %-28s %s\n' OK "$sa" "$needs" "$role"
  fi
done <<<"$NEEDED"

echo
if (( missing )); then
  echo "$missing ServiceAccount(s) have no association. Send us the role ARN for each;"
  echo "the installer creates them, or your AWS admin can run, per ServiceAccount:"
  echo "  aws eks create-pod-identity-association --cluster-name $CLUSTER --region $REGION \\"
  echo "    --namespace $NS --service-account <ServiceAccount> --role-arn <role ARN>"
  exit 1
fi
if (( check || agent_bad )); then
  (( check )) && echo "$check linked role(s) could not be read or no longer exist: check the ROLE column with your AWS admin."
  (( agent_bad )) && echo "The Pod Identity agent is not ready: no pod can get AWS credentials until it is."
  exit 1
fi
echo "Every ServiceAccount has a role. Their S3 and OpenSearch permissions are checked during the install."
