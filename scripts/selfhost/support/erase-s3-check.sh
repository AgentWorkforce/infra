#!/usr/bin/env bash
# shellcheck disable=SC2015  # `a && b || c` lines are intentional: c is a harmless fallback
# READ-ONLY: find which S3 call the session-delete ("transcriptObjects" step) fails on.
# It runs a short-lived pod as the SAME service account the delete runs under, assumes the
# SAME eraser role, and makes only the read calls the delete makes first. Nothing is written
# or deleted. No transcript content is read.
#   bash erase-s3-check.sh > erase-s3-check-out.txt     then send the .txt back
set -uo pipefail
NS="${NS:-agent-relay}"
DEP=$(for d in $(kubectl -n "$NS" get deploy -o name); do
  kubectl -n "$NS" get "$d" -o jsonpath='{.spec.template.spec.containers[*].env[*].name}' | grep -qw SESSION_ERASE_AWS_ROLE_ARN && { echo "${d#*/}"; break; }; done)
[ -n "$DEP" ] || { echo "No deployment has SESSION_ERASE_AWS_ROLE_ARN: delete is not configured with an eraser role."; exit 1; }
envv() { kubectl -n "$NS" get deploy "$DEP" -o jsonpath="{.spec.template.spec.containers[0].env[?(@.name=='$1')].value}"; }
SA=$(kubectl -n "$NS" get deploy "$DEP" -o jsonpath='{.spec.template.spec.serviceAccountName}')
ROLE=$(envv SESSION_ERASE_AWS_ROLE_ARN); BUCKET=$(envv SESSION_ERASE_S3_BUCKET)
REGION=$(envv SESSION_ERASE_S3_REGION); ROOT=$(envv SESSION_ERASE_KEY_ROOT)
echo "delete runs in: $DEP   service account: $SA"
echo "eraser role: ${ROLE##*:}   bucket: $BUCKET   region: $REGION   key root: $ROOT"
[ -n "$ROLE" ] && [ -n "$BUCKET" ] || { echo "Missing role or bucket in $DEP env."; exit 1; }

read -r -d '' SCRIPT <<'EOS'
set -u
t() { n="$1"; shift; out=$("$@" 2>&1); rc=$?
      if [ $rc -eq 0 ]; then echo "PASS  $n"; else echo "FAIL  $n :: $(echo "$out" | grep -o -E '\((AccessDenied|[A-Za-z]+)\)[^.]*' | head -1)"; FAILS=$((FAILS+1)); fi; }
FAILS=0
echo "--- as the pod (writer) identity"
aws sts get-caller-identity --query Arn --output text 2>&1 | sed -E 's/[0-9]{12}/<acct>/'
C=$(aws sts assume-role --role-arn "$ROLE" --role-session-name erase-s3-check --query Credentials --output json 2>&1) \
  || { echo "FAIL  sts:AssumeRole into the eraser role :: $(echo "$C" | tail -1)"; echo "=> FIX: the pod role must be allowed sts:AssumeRole on the eraser role, and the eraser role's trust policy must trust the pod role."; exit 0; }
echo "PASS  sts:AssumeRole into the eraser role"
export AWS_ACCESS_KEY_ID=$(echo "$C" | sed -n 's/.*"AccessKeyId": "\([^"]*\)".*/\1/p')
export AWS_SECRET_ACCESS_KEY=$(echo "$C" | sed -n 's/.*"SecretAccessKey": "\([^"]*\)".*/\1/p')
export AWS_SESSION_TOKEN=$(echo "$C" | sed -n 's/.*"SessionToken": "\([^"]*\)".*/\1/p')
unset AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_ARN
echo "--- as the eraser role: $(aws sts get-caller-identity --query Arn --output text 2>&1 | sed -E 's/[0-9]{12}/<acct>/')"
B="--bucket $BUCKET --region $REGION"
t "s3:GetBucketVersioning"          aws s3api get-bucket-versioning $B
out=$(aws s3api get-bucket-lifecycle-configuration $B 2>&1); rc=$?
if [ $rc -eq 0 ] || echo "$out" | grep -q NoSuchLifecycleConfiguration; then echo "PASS  s3:GetLifecycleConfiguration"; else echo "FAIL  s3:GetLifecycleConfiguration :: $(echo "$out" | tail -1)"; FAILS=$((FAILS+1)); fi
t "s3:GetEncryptionConfiguration"   aws s3api get-bucket-encryption $B
for p in "$ROOT/" "$ROOT/.admission-inbox/" "$ROOT/.upload-inbox/"; do
  t "s3:ListBucketVersions prefix=$p" aws s3api list-object-versions $B --prefix "$p" --max-items 1
done
echo "--- bucket facts (shown for diagnosis)"
aws s3api get-bucket-versioning $B --output text 2>&1 | head -2
aws s3api get-bucket-encryption $B --query 'ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm' --output text 2>&1 | sed 's/^/encryption: /'
aws s3api get-object-lock-configuration $B --output text 2>&1 | head -1 | sed 's/^/object lock: /'
echo "--- RESULT: $FAILS read check(s) failed as the eraser role"
[ "$FAILS" -eq 0 ] && echo "Reads pass. Next suspects: s3:PutObject on <dir>/summary/*.json.enc, s3:DeleteObjectVersion, Object Lock/retention, an SCP/boundary/bucket-policy deny. Send this file back to Agent Relay support."
EOS

kubectl -n "$NS" run erase-s3-check --rm -i --restart=Never --image=public.ecr.aws/aws-cli/aws-cli:2.22.35 \
  --overrides="$(python3 - "$SA" "$ROLE" "$BUCKET" "$REGION" "$ROOT" "$SCRIPT" <<'PY'
import json,sys
sa,role,bucket,region,root,script=sys.argv[1:]
print(json.dumps({"spec":{"serviceAccountName":sa,"restartPolicy":"Never","containers":[{"name":"erase-s3-check","image":"public.ecr.aws/aws-cli/aws-cli:2.22.35","stdin":True,
 "command":["sh","-c",script],"env":[{"name":"ROLE","value":role},{"name":"BUCKET","value":bucket},{"name":"REGION","value":region},{"name":"ROOT","value":root},{"name":"AWS_PAGER","value":""}],
 "securityContext":{"allowPrivilegeEscalation":False,"capabilities":{"drop":["ALL"]}}}]}}))
PY
)" 2>&1 | grep -v -E '^pod .* deleted|If you don.t see a command prompt'
