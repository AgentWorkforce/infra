#!/bin/bash
# Run on an idle host before enrolling it. No GitHub credentials required.
set -euo pipefail
cd "$(dirname "$0")"
python=/opt/homebrew/bin/python3
base="/Volumes/T7/RelayWork/$USER/ci-vm"
rc=0
"$python" vm-job.py cancel || rc=$?
[ "$rc" = 130 ] || { echo "unexpected cancellation result $rc"; exit 1; }
test ! -e "$base/tart-home/vms/fleet-job"
test ! -e "$base/job-input"
echo "Cancelled job discarded"
# The previous VM wrote a marker. prepare() rejects it in the fresh guest.
"$python" vm-job.py smoke
test ! -e "$base/tart-home/vms/fleet-job"
test ! -e "$base/job-input"
echo "Fresh guest and cleanup verified"
