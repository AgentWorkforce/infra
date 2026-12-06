#!/usr/bin/env bash
# Offline checks for cost-backstop.sh down/verify against a stub aws CLI (no AWS):
#   bash bench/relaycast/infra/cost-backstop/test_backstop.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; SCRIPT="$HERE/../cost-backstop.sh"
STUB="$(mktemp -d)"; trap 'rm -rf "$STUB"' EXIT
FN=arn:aws:lambda:us-west-2:805532413586:function:t-cost-backstop
TOPIC=arn:aws:sns:us-west-2:805532413586:t-cost-backstop
cat >"$STUB/aws" <<'STUBEOF'
#!/usr/bin/env bash
# MODE: gone | denied | present | logdenied | wired | disabled | wrongtarget | wrongtopic | nosub
a="$*"
deny() { echo "An error occurred (AccessDenied) when calling the $1 operation: denied" >&2; exit 254; }
case "$a" in *"sts get-caller-identity"*) echo 805532413586; exit 0 ;; esac
case "$MODE" in
  denied) deny Any ;;
  gone|present|logdenied)
    case "$a" in
      *delete-*) exit 0 ;;
      *describe-log-groups*) [[ $MODE == logdenied ]] && deny DescribeLogGroups; echo ""; exit 0 ;;
      *"lambda get-function"*) [[ $MODE == present ]] && exit 0
        echo "An error occurred (ResourceNotFoundException) when calling the GetFunction operation" >&2; exit 254 ;;
      *describe-budget*) echo "An error occurred (NotFoundException) when calling the DescribeBudget operation" >&2; exit 254 ;;
      *get-schedule*) echo "An error occurred (ResourceNotFoundException) when calling the GetSchedule operation" >&2; exit 254 ;;
      *get-topic-attributes*) echo "An error occurred (NotFound) when calling the GetTopicAttributes operation" >&2; exit 254 ;;
      *"iam get-role"*) echo "An error occurred (NoSuchEntity) when calling the GetRole operation" >&2; exit 254 ;;
    esac ;;
  *)
    case "$a" in
      *describe-subscribers-for-notification*) [[ $MODE == wrongtopic && "$a" == *FORECASTED* ]] && { echo arn:aws:sns:us-west-2:805532413586:other; exit 0; }
        echo "$EXPECT_TOPIC"; exit 0 ;;
      *list-subscriptions-by-topic*) [[ $MODE == nosub ]] && { echo ""; exit 0; }; echo "$EXPECT_FN"; exit 0 ;;
      *"lambda get-function"*) echo Active; exit 0 ;;
      *get-schedule*)
        state=ENABLED; target="$EXPECT_FN"
        [[ $MODE == disabled ]] && state=DISABLED
        [[ $MODE == wrongtarget ]] && target=arn:aws:lambda:us-west-2:805532413586:function:other
        printf '%s\t%s\t%s\n' "$state" "$target" "at(2026-12-06T10:00:00)"; exit 0 ;;
    esac ;;
esac
exit 0
STUBEOF
chmod +x "$STUB/aws"
fails=0
expect() { # name expected-exit expected-text command...
  local name="$1" code="$2" text="$3" out rc; shift 3
  out="$(PATH="$STUB:$PATH" EXPECT_FN="$FN" EXPECT_TOPIC="$TOPIC" BENCH_NAME=t "$@" 2>&1)"; rc=$?
  if [[ $rc == "$code" && "$out" == *"$text"* ]]; then echo "ok   $name"; else echo "FAIL $name (exit $rc)"; echo "$out" | sed 's/^/     /'; fails=1; fi
}
expect "down: everything gone"            0 "no residuals"                       env MODE=gone bash "$SCRIPT" down
expect "down: every call denied"          1 "UNREADABLE budget"                  env MODE=denied bash "$SCRIPT" down
expect "down: denied reads are not gone"  1 "teardown INCOMPLETE"                env MODE=denied bash "$SCRIPT" down
expect "down: a resource still present"   1 "residual lambda t-cost-backstop"    env MODE=present bash "$SCRIPT" down
expect "down: log listing denied"         1 "UNREADABLE log-group"               env MODE=logdenied bash "$SCRIPT" down
expect "verify: exact wiring"             0 "backstop verified"                  env MODE=wired bash "$SCRIPT" verify
expect "verify: schedule disabled"        1 "not ENABLED"                        env MODE=disabled bash "$SCRIPT" verify
expect "verify: schedule wrong target"    1 "targets arn:aws:lambda:us-west-2:805532413586:function:other" env MODE=wrongtarget bash "$SCRIPT" verify
expect "verify: budget wrong topic"       1 "FORECASTED notification does not publish" env MODE=wrongtopic bash "$SCRIPT" verify
expect "verify: no sns subscription"      1 "does not deliver to"                env MODE=nosub bash "$SCRIPT" verify
expect "verify: everything denied"        1 "backstop NOT armed"                 env MODE=denied bash "$SCRIPT" verify
exit "$fails"
