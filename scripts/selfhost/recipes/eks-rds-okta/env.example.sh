# Recipe settings. Copy to env.sh, fill in, then every script reads it:
#   cp env.example.sh env.sh && $EDITOR env.sh
# No passwords or tokens go in this file. Scripts ask for those, without echoing.

# --- Cluster ----------------------------------------------------------------
export KUBE_CONTEXT='<kubectl context for the EKS cluster>'
export EKS_CLUSTER='<EKS cluster name>'
export AWS_REGION='<region, e.g. us-west-2>'
export NAMESPACE='agent-relay'
export RELEASE='agent-relay'

# --- Release (the versions this recipe was proven with) ----------------------
# Upgrade later with  bash 09-upgrade.sh <version>: it rewrites these two lines
# (copy kept under $STATE_DIR/upgrades/). Set each one once.
export RELEASE_VERSION='2026.11.24'
export HELM_CHART='oci://ghcr.io/agentworkforce/charts/agent-relay'
export CHART_VERSION='0.7.91'                     # chart of release 2026.11.24
export HELM_EXTRA_VALUES='values-eks.yaml values-eks-native.yaml'

# --- Values file and first admin -------------------------------------------
export VALUES="$HOME/agent-relay/values.yaml"     # your filled-in values file (no spaces in the name)
export ADMIN_EMAIL='<first admin, real address>'

# --- Database ---------------------------------------------------------------
export RDS_HOST='<rds endpoint>.<region>.rds.amazonaws.com'
export RDS_ADMIN_USER='postgres'

# --- OpenSearch -------------------------------------------------------------
export OPENSEARCH_DOMAIN='<OpenSearch domain name>'
export OPENSEARCH_ENDPOINT=''                     # vpc-....es.amazonaws.com, if this login can't describe the domain
# Role ARNs exactly as IAM shows them (include any path, e.g. role/team/x).
export INDEXER_ROLE_ARN='arn:aws:iam::<account>:role/agent-relay-search-indexer'
export READER_ROLE_ARN='arn:aws:iam::<account>:role/agent-relay-session-read'
export ERASER_ROLE_ARN="${ERASER_ROLE_ARN:-}"       # optional: session eraser role to map to relayhistory_eraser

# --- Pod Identity (filled in on the day from 01-preflight's output) ---------
# "serviceaccount=roleArn,..." for associations that are MISSING. Leave empty
# to only check; configure-rds.sh then stops and prints the exact command.
export POD_IDENTITY_ROLES=''

# --- Edge (ALB, DNS, TLS) ---------------------------------------------------
export DOMAIN='<app hostname, e.g. agent-relay.example.com>'             # dashboard; api./cast./history. hang off it
# A wildcard covers one level: if DOMAIN is ar.example.com, *.example.com does NOT
# cover api.ar.example.com. Request DOMAIN + *.DOMAIN (or the four names).
export CERT_ARN='<ACM cert ARN covering DOMAIN, api., cast., history.>'
export ALB_SCHEME='internal'                      # internal | internet-facing
export ALB_INBOUND_CIDRS=''                       # optional: only these CIDRs reach the ALB (comma-separated)

# --- Okta -------------------------------------------------------------------
export OKTA_ORG='https://<their-org>.okta.com'
export OKTA_ISSUER=''                             # empty = org issuer (recommended)
export OKTA_GROUP='<Okta group allowed to use Agent Relay>'
export ALLOWED_DOMAIN='<email domain allowed to sign in, e.g. example.com>'

# --- Operator session erase (optional; 08-session-erase.sh) -----------------
# Kubernetes Secret NAMES only; the values never go in this file. Defaults shown.
# If the release already references a Secret, that name wins.
export ERASE_API_SECRET='session-erase-api'        # API bearer; --stage api creates it if missing
export ERASE_S3_SECRET='session-erase-s3'          # the eraser's own static S3 key (see --print-s3-policy)
export ERASE_PG_SECRET='session-erase-search-runtime'  # PostgreSQL search only: bulls96_session_erase_search URL
export ERASE_OPENSEARCH_SECRET=''                  # OpenSearch only: dedicated basic-auth eraser user (FGAC internal DB)
export ERASE_AWS_ROLE_ARN=''                       # eraser role mode (Pod Identity): S3 + OpenSearch SigV4; see --print-iam-policy
export ERASE_INGEST_ROLE_ARN=''                    # ingest Pod Identity role, if this login can't read the association

# Where configure-rds.sh keeps credential files (back this folder up)
export STATE_DIR="$HOME/.agent-relay-install"
