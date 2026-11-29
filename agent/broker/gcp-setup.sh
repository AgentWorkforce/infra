#!/bin/bash
# Run plan first. apply is an explicitly authorized GCP IAM operation.
# Fixed initial profile: read-only project access, no service-account keys.
set -euo pipefail
project=agent-relay-internal
target=agent-cred-reader@$project.iam.gserviceaccount.com
operator=infra-ops-agent@$project.iam.gserviceaccount.com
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
      gcloud iam service-accounts create agent-cred-reader --project="$project" --display-name='Agent credential broker: internal project reader' --quiet
    fi
    gcloud projects add-iam-policy-binding "$project" --member="serviceAccount:$target" --role=roles/viewer --condition=None --quiet >/dev/null
    gcloud iam service-accounts add-iam-policy-binding "$target" --project="$project" --member="serviceAccount:$operator" --role=roles/iam.serviceAccountTokenCreator --condition=None --quiet >/dev/null
    printf '%s\n' 'GCP reader identity configured. Activate the broker only after IAM and host-file verification in GCP.md.'
    ;;
  *) echo 'usage: gcp-setup.sh plan|apply' >&2; exit 2 ;;
esac
