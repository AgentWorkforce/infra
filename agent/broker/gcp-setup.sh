#!/bin/bash
# Run plan first. apply is an explicitly authorized GCP IAM operation.
# Fixed initial profile: read-only project access, no service-account keys.
set -euo pipefail
project=${GCP_BROKER_PROJECT:?Set the reviewed target project}
reader=${GCP_BROKER_READER_ID:-agent-cred-reader}
operator=${GCP_BROKER_OPERATOR_SERVICE_ACCOUNT:?Set the existing operator service account}
[[ "$project" =~ ^[a-z][a-z0-9-]{4,61}[a-z0-9]$ ]] || exit 2
[[ "$reader" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || exit 2
[[ "$operator" =~ ^[a-z][a-z0-9-]+@[a-z][a-z0-9-]+\.iam\.gserviceaccount\.com$ ]] || exit 2
target=$reader@$project.iam.gserviceaccount.com
[[ "$target" != "$operator" ]] || exit 2
case "${1:-plan}" in
  plan)
    printf '%s\n' "Create $target (no key)." \
      "Grant roles/viewer on $project to $target." \
      "Grant roles/iam.serviceAccountTokenCreator on $target to $operator." \
      'Enable iamcredentials.googleapis.com if needed.'
    ;;
  apply)
    gcloud services enable iamcredentials.googleapis.com --project="$project" --quiet
    if ! gcloud iam service-accounts describe "$target" --project="$project" >/dev/null; then
      gcloud iam service-accounts create "$reader" --project="$project" --display-name='Agent credential broker: project reader' --quiet
    fi
    gcloud projects add-iam-policy-binding "$project" --member="serviceAccount:$target" --role=roles/viewer --condition=None --quiet >/dev/null
    gcloud iam service-accounts add-iam-policy-binding "$target" --project="$project" --member="serviceAccount:$operator" --role=roles/iam.serviceAccountTokenCreator --condition=None --quiet >/dev/null
    printf '%s\n' 'GCP reader identity configured. Activate the broker only after IAM and host-file verification in GCP.md.'
    ;;
  *) echo 'usage: gcp-setup.sh plan|apply' >&2; exit 2 ;;
esac
