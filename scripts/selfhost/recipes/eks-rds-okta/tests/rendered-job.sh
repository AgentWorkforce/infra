# shellcheck shell=bash
# The in-cluster psql Jobs of this recipe, exactly as the cluster gets them, for tests.
#   rendered_job JOB OUT [RUN]     JOB: wt-read | wt-select | erase-db | db-ownership
# Runs the recipe's own function for that Job (all of 08 up to its actions, with lib.sh) against a
# kubectl that keeps what it is sent: OUT/script.sh is the script in the ConfigMap, OUT/job.json the Job.
# So a test never cuts a script out of the source. RUN, a command, gets OUT/script.sh and OUT/job.json
# and prints the pod's log; rendered_job then prints what the function makes of it.
rendered_job() {
  local job="$1" out="$2" run="${3:-}" kit tmp rc=0
  kit="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"; tmp="$(mktemp -d)"
  mkdir -p "$out" "$tmp/kit/vendor" "$tmp/bin" "$tmp/state"; rm -f "$out/script.sh" "$out/job.json"
  cp "$kit/lib.sh" "$kit/redact.py" "$tmp/kit/"; : > "$tmp/kit/vendor/SHA256SUMS"
  printf 'export KUBE_CONTEXT=stub NAMESPACE=test RELEASE=test STATE_DIR=%q\n' "$tmp/state" > "$tmp/kit/env.sh"
  printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/kubectl"; chmod +x "$tmp/bin/kubectl"; cp "$tmp/bin/kubectl" "$tmp/bin/helm"
  grep -qx 'if \[\[ "$MODE" == policy \]\]; then' "$kit/08-session-erase.sh" || { echo "rendered_job: 08 has no start of its actions" >&2; rm -rf "$tmp"; return 1; }
  { sed '/^if \[\[ "$MODE" == policy \]\]; then$/,$d' "$kit/08-session-erase.sh"
    cat <<'TAIL'
k() {
  local x
  case "$*" in
    "create cm "*) for x in "$@"; do case "$x" in --from-file=*) cp "${x#--from-file=*=}" "$RJ_OUT/script.sh" ;; esac; done ;;
    "apply "*) cat > "$RJ_OUT/job.json" ;;
    "get job "*succeeded*) printf '1/' ;;
    "logs "*) if [[ -n "$RJ_RUN" ]]; then "$RJ_RUN" "$RJ_OUT/script.sh" "$RJ_OUT/job.json"; else echo DONE; fi ;;
  esac
}
WT_SECRET=owner; WT_KEY=url
case "$RJ_JOB" in
  wt-read) worker_transition_job read ;;
  wt-select) worker_transition_job select "$(printf 'a%.0s' {1..64})" "$(printf 'b%.0s' {1..64})" ;;
  erase-db) erase_db_job owner url ;;
  db-ownership) db_ownership_check ;;
  *) die "no such Job: $RJ_JOB" ;;
esac
TAIL
  } > "$tmp/kit/08-session-erase.sh"
  RJ_JOB="$job" RJ_OUT="$out" RJ_RUN="$run" PATH="$tmp/bin:$PATH" KIT_NO_ENV='' bash "$tmp/kit/08-session-erase.sh" --check || rc=$?
  rm -rf "$tmp"
  # without RUN only the rendering counts: the function has no answer to work with
  [[ ( $rc == 0 || -z "$run" ) && -s "$out/script.sh" && -s "$out/job.json" ]] || { echo "rendered_job: $job was not rendered (exit $rc)" >&2; return 1; }
}
