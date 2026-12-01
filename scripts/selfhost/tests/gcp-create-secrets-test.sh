#!/usr/bin/env bash
# Offline behavioral tests for docs/gcp-install/create-secrets.sh (step 10a)
# and the key guard in docs/gcp-install/helm-secrets-prepare.sh (infra#641).
# kubectl is a fake that keeps Secrets as JSON files and applies JSON patches,
# including the resourceVersion test; no cluster is used. Values are synthetic.
# shellcheck disable=SC2015 # "A && B || fail" is the intended assertion form here
set -euo pipefail

TEST_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CS="${TEST_DIR}/../../../docs/gcp-install/create-secrets.sh"
HP="${TEST_DIR}/../../../docs/gcp-install/helm-secrets-prepare.sh"
TEST_BASH="${TEST_BASH:-bash}"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
BIN="$ROOT/bin"
mkdir -p "$BIN"
export MOCK_STORE="$ROOT/store"

fail() { printf 'not ok - gcp-create-secrets: %s\n' "$*" >&2; exit 1; }
pass() { printf 'ok - gcp-create-secrets: %s\n' "$*"; }

# kubectl -n NS get secret NAME -o json | create secret generic NAME --from-file=DIR
#   | patch secret NAME --type json --patch-file FILE
# MOCK_CONCURRENT=1 changes the Secret (new key, new resourceVersion) just
# before a patch, as another writer would.
cat >"$BIN/kubectl" <<'MOCK'
#!/usr/bin/env python3
import base64, json, os, sys
a = sys.argv[1:]
if a[:1] == ["-n"]: a = a[2:]
store = os.environ["MOCK_STORE"]; os.makedirs(store, exist_ok=True)
path = lambda n: os.path.join(store, n + ".json")
def load(n): return json.load(open(path(n)))
def save(n, o):
    o["metadata"]["resourceVersion"] = str(int(o["metadata"].get("resourceVersion", "0")) + 1)
    json.dump(o, open(path(n), "w"))
verb = a[0]
if verb == "get":
    n = a[2]
    if not os.path.exists(path(n)):
        print('Error from server (NotFound): secrets "%s" not found' % n, file=sys.stderr); sys.exit(1)
    print(json.dumps(load(n))); sys.exit(0)
if verb == "create":
    n = a[3]; srcs = [x.split("=", 1)[1] for x in a if x.startswith("--from-file=")]
    if os.path.exists(path(n)):
        print('error: failed to create secret secrets "%s" already exists' % n, file=sys.stderr); sys.exit(1)
    files = []
    for p in srcs:  # like kubectl: a directory contributes every regular file, hidden ones included
        files += [os.path.join(p, k) for k in sorted(os.listdir(p))] if os.path.isdir(p) else [p]
    data = {os.path.basename(f): base64.b64encode(open(f, "rb").read()).decode() for f in files if os.path.isfile(f)}
    save(n, {"metadata": {"name": n}, "data": data}); sys.exit(0)
if verb == "patch":
    n = a[2]; ops = json.load(open(a[a.index("--patch-file") + 1]))
    if os.environ.get("MOCK_PATCH_FAIL"):
        print("Error from server (Forbidden): secrets is forbidden", file=sys.stderr); sys.exit(1)
    if os.environ.get("MOCK_CONCURRENT"):
        o = load(n); o["data"]["concurrent-key"] = base64.b64encode(b"SYNTHETIC-concurrent").decode(); save(n, o)
    o = load(n)
    for op in ops:
        if op["op"] == "test":
            if o["metadata"]["resourceVersion"] != op["value"]:
                print("the server rejected our request: test failed", file=sys.stderr); sys.exit(1)
        elif op["op"] == "add":
            parts = op["path"].split("/")[1:]
            if parts == ["data"]: o["data"] = op["value"]
            else: o["data"][parts[1].replace("~1", "/").replace("~0", "~")] = op["value"]
    save(n, o); sys.exit(0)
sys.exit(2)
MOCK
cat >"$BIN/openssl" <<'MOCK'
#!/usr/bin/env bash
[ "$1" = rand ] || exit 1
[ -n "${MOCK_OPENSSL_FAIL:-}" ] && exit 1
if [ -n "${MOCK_OPENSSL_FAIL_AFTER:-}" ]; then
  n=$(( $(cat "$MOCK_OPENSSL_COUNT" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$MOCK_OPENSSL_COUNT"
  [ "$n" -gt "$MOCK_OPENSSL_FAIL_AFTER" ] && exit 1
fi
printf '%064d\n' "$RANDOM$$$RANDOM"
MOCK
# mktemp under $MOCK_TMP when set (TMPDIR is not honored everywhere), so a
# test can see temporary folders a script leaves behind.
REAL_MKTEMP="$(command -v mktemp)"
cat >"$BIN/mktemp" <<MOCK
#!/usr/bin/env bash
if [ -n "\${MOCK_MKTEMP_FAIL:-}" ]; then exit 1; fi
if [ -n "\${MOCK_MKTEMP_RETURN:-}" ] && [ "\${1:-}" != -d ]; then echo "\$MOCK_MKTEMP_RETURN"; exit 0; fi
if [ -n "\${MOCK_TMP:-}" ] && [ "\${1:-}" = -d ]; then d="\$MOCK_TMP/tmp.\$\$.\$RANDOM"; mkdir -p "\$d"; echo "\$d"; else exec "$REAL_MKTEMP" "\$@"; fi
MOCK
# cp that, with MOCK_CP_FAIL set, writes half the source and then fails, as
# a full disk would.
REAL_CP="$(command -v cp)"
cat >"$BIN/cp" <<MOCK
#!/usr/bin/env bash
if [ -n "\${MOCK_CP_FAIL:-}" ] && [ "\$#" = 2 ] && [ -f "\$1" ] && case "\${2##*/}" in .*.tmp.*) true ;; *) false ;; esac; then
  head -c 10 "\$1" >"\$2"; exit 1
fi
exec "$REAL_CP" "\$@"
MOCK
# mv that fails with MOCK_MV_FAIL set.
REAL_MV="$(command -v mv)"
cat >"$BIN/mv" <<MOCK
#!/usr/bin/env bash
if [ -n "\${MOCK_MV_FAIL:-}" ]; then echo "mv: mock failure" >&2; exit 1; fi
exec "$REAL_MV" "\$@"
MOCK
chmod +x "$BIN/kubectl" "$BIN/openssl" "$BIN/mktemp" "$BIN/cp" "$BIN/mv"
export PATH="$BIN:$PATH"

NAMES="agent-relay-secrets agent-relay-read-api agent-relay-ingest-edge-runtime search-indexer-runtime search-indexer-owner"
GEN="selfhost-bootstrap-token selfhost-setup-key relaycast-internal-secret relaycast-workspace-bootstrap-secret relaycontrol-introspect-secret session-read-api-secret selfhost-encryption-key SUMMARY_MASTER_KEYS"
folder() { # folder DIR: the files cloud-sql-setup.sh pre leaves (synthetic)
  for n in $NAMES; do mkdir -p "$1/$n"; printf 'SYNTHETIC-%s' "$n" >"$1/$n/db-url"; done
}
snap() { for f in "$MOCK_STORE"/*.json; do [ -f "$f" ] && python3 -c 'import json,sys
o = json.load(open(sys.argv[1])); [print(o["metadata"]["name"], k, v) for k, v in sorted(o["data"].items())]' "$f"; done | sort; }
tree_sum() { (cd "$1" && find . -type f | LC_ALL=C sort | while read -r f; do printf '%s ' "$f"; cksum <"$f"; done) | cksum; }
run_cs() { local rc=0; SECRET_FILES="$1" "$TEST_BASH" "$CS" >"$ROOT/out" 2>&1 || rc=$?; cat "$ROOT/out" >>"$ROOT/all-out"; return $rc; }
: >"$ROOT/all-out"

O="$ROOT/no-rand"; folder "$O"; osum="$(cd "$O" && find . -type f | LC_ALL=C sort | xargs cat | cksum)"
set +e; MOCK_OPENSSL_FAIL=1 run_cs "$O"; rc=$?; set -e
[ "$rc" = 1 ] && [ "$osum" = "$(cd "$O" && find . -type f | LC_ALL=C sort | xargs cat | cksum)" ] && [ ! -e "$MOCK_STORE/agent-relay-secrets.json" ] \
  || fail "openssl failure: expected exit 1, folder and cluster unchanged"
pass "a failed openssl rand stops the first install before anything is saved"

W="$ROOT/partial"; folder "$W"; ws="$(tree_sum "$W")"
set +e; MOCK_CP_FAIL=1 run_cs "$W"; rc=$?; set -e
[ "$rc" = 1 ] && grep -q 'could not write' "$ROOT/out" && [ "$ws" = "$(tree_sum "$W")" ] && [ -z "$(find "$W" -name '.*.tmp.*')" ] && [ ! -e "$MOCK_STORE/agent-relay-secrets.json" ] \
  || fail "failed local write: expected exit 1, no partial key, no temporary file, nothing in the cluster"
run_cs "$W" || fail "retry after a failed local write: exited non-zero"
for k in $GEN; do [ "$(wc -c <"$W/agent-relay-secrets/$k" | tr -d ' ')" -ge 64 ] || fail "retry after a failed local write: $k is short"; done
rm -rf "$MOCK_STORE"; mkdir -p "$MOCK_STORE"
pass "a failed local write leaves no partial key; the retry generates whole keys"

V="$ROOT/mvfail"; folder "$V"; : >"$V/agent-relay-secrets/selfhost-setup-key"
set +e; MOCK_MV_FAIL=1 run_cs "$V"; rc=$?; set -e
[ "$rc" = 1 ] && grep -q 'could not write' "$ROOT/out" && [ -z "$(find "$V" -name '.*.tmp.*')" ] && [ ! -e "$MOCK_STORE/agent-relay-secrets.json" ] && [ ! -e "$V/.secret-files.lock" ] \
  || fail "failed mv: expected exit 1, no temporary file, nothing in the cluster, lock released"
for f in "$V"/agent-relay-secrets/*; do [ ! -s "$f" ] || [ "$(wc -c <"$f" | tr -d ' ')" -ge 18 ] || fail "failed mv: a partial key was left: ${f##*/}"; done
# Keys installed before the failure stay; the cluster is still empty, so the
# retry is a first install that keeps them and creates the Secrets from them.
run_cs "$V" || fail "retry after a failed mv: exited non-zero"
python3 - "$MOCK_STORE/agent-relay-secrets.json" "$V/agent-relay-secrets" <<'PY' || fail "retry after a failed mv: folder and cluster differ"
import base64, json, os, sys
data = json.load(open(sys.argv[1]))["data"]; d = sys.argv[2]
sys.exit(0 if all(data.get(k) == base64.b64encode(open(os.path.join(d, k), "rb").read()).decode() for k in os.listdir(d) if not k.startswith(".")) else 1)
PY
rm -rf "$MOCK_STORE"; mkdir -p "$MOCK_STORE"
pass "a failed mv leaves no temporary file or partial key and writes nothing to the cluster; the retry matches folder and cluster"

DD="$ROOT/dirdest"; folder "$DD"; mkdir "$DD/agent-relay-secrets/selfhost-setup-key"
set +e; run_cs "$DD"; rc=$?; set -e
[ "$rc" = 3 ] && grep -q 'not a regular file: agent-relay-secrets/selfhost-setup-key' "$ROOT/out" && [ ! -e "$MOCK_STORE/agent-relay-secrets.json" ] && [ -z "$(ls -A "$DD/agent-relay-secrets/selfhost-setup-key")" ] \
  || fail "directory at a key path: expected exit 3, nothing written into it, nothing in the cluster"
set +e; (cd "$ROOT" && SECRET_FILES="$DD" "$TEST_BASH" "$HP") >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$rc" = 3 ] && grep -q 'not a regular file' "$ROOT/out" && [ -z "$(ls -A "$DD/agent-relay-secrets/selfhost-setup-key")" ] || fail "helper with a directory at a key path: expected exit 3"
rm -rf "$MOCK_STORE"; mkdir -p "$MOCK_STORE"
pass "a directory where a key belongs stops the run before the cluster is touched"

SL="$ROOT/symlinks"; folder "$SL"; mkdir -p "$ROOT/elsewhere"
planted="$SL/agent-relay-secrets/.planted.tmp.AAAAAA"; ln -s "$ROOT/elsewhere" "$planted"
set +e; MOCK_MKTEMP_RETURN="$planted" run_cs "$SL"; rc=$?; set -e
[ "$rc" = 1 ] && grep -q 'could not create a temporary file' "$ROOT/out" && [ -z "$(ls -A "$ROOT/elsewhere")" ] && [ -d "$ROOT/elsewhere" ] && [ ! -e "$planted" ] && [ ! -L "$planted" ] \
  && [ -z "$(find "$SL" -name '.*.tmp.*')" ] && [ ! -e "$MOCK_STORE/agent-relay-secrets.json" ] \
  || fail "mktemp handing back a planted link: expected exit 1, nothing written through it, the link removed (target kept), nothing in the cluster"
ln -s "$ROOT/elsewhere" "$planted"
set +e; (cd "$ROOT" && MOCK_MKTEMP_RETURN="$planted" SECRET_FILES="$SL" "$TEST_BASH" "$HP") >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$rc" = 1 ] && [ -z "$(ls -A "$ROOT/elsewhere")" ] && [ ! -L "$planted" ] && [ -z "$(find "$SL" -name '.*.tmp.*')" ] \
  || fail "helper with mktemp handing back a planted link: expected exit 1, nothing written through it, no temporary entry left"
rm -f "$planted"; rm -rf "$MOCK_STORE"; mkdir -p "$MOCK_STORE"
SD="$ROOT/linkdir"; folder "$SD"; mv "$SD/search-indexer-owner" "$ROOT/real-owner"; ln -s "$ROOT/real-owner" "$SD/search-indexer-owner"; rs="$(tree_sum "$ROOT/real-owner")"
set +e; run_cs "$SD"; rc=$?; set -e
[ "$rc" = 3 ] && grep -q 'not a regular file: search-indexer-owner/' "$ROOT/out" && [ ! -e "$MOCK_STORE/agent-relay-secrets.json" ] && [ "$rs" = "$(tree_sum "$ROOT/real-owner")" ] \
  || fail "a Secret folder that is a link: expected exit 3, nothing written"
set +e; (cd "$ROOT" && SECRET_FILES="$SD" "$TEST_BASH" "$HP") >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$rc" = 3 ] && grep -q 'search-indexer-owner/' "$ROOT/out" || fail "helper with a Secret folder that is a link: expected exit 3"
rm -rf "$MOCK_STORE"; mkdir -p "$MOCK_STORE"
pass "temporary files are created exclusively (a planted link is never followed) and a linked Secret folder stops the run"

E="$ROOT/empty"; folder "$E"; : >"$E/agent-relay-secrets/selfhost-encryption-key"
run_cs "$E" || { cat "$ROOT/out" >&2; fail "first install with an empty key file: exited non-zero"; }
[ "$(wc -c <"$E/agent-relay-secrets/selfhost-encryption-key" | tr -d ' ')" = 64 ] && snap | grep -q '^agent-relay-secrets selfhost-encryption-key ' \
  || fail "first install with an empty key file: the key was not generated and saved"
python3 - "$MOCK_STORE/agent-relay-secrets.json" "$E/agent-relay-secrets/selfhost-encryption-key" <<'PY' || fail "first install with an empty key file: folder and cluster differ"
import base64, json, sys
sys.exit(0 if json.load(open(sys.argv[1]))["data"]["selfhost-encryption-key"] == base64.b64encode(open(sys.argv[2], "rb").read()).decode() else 1)
PY
run_cs "$E" && [ "$(grep -c ' unchanged$' "$ROOT/out")" = 5 ] || fail "rerun after the empty key file: expected five unchanged"
rm -rf "$MOCK_STORE"; mkdir -p "$MOCK_STORE"
pass "an empty key file left by an interrupted write is replaced on a first install, and a rerun is unchanged"

F="$ROOT/first"; folder "$F"; printf 'SYNTHETIC-hidden' >"$F/agent-relay-read-api/.hidden"
run_cs "$F" || fail "first install exited non-zero"
snap | grep -q '\.hidden' && fail "first install uploaded a hidden file"
rm -f "$F/agent-relay-read-api/.hidden"
[ "$(grep -c ' created$' "$ROOT/out")" = 5 ] || fail "first install: expected five created"
for k in $GEN; do snap | grep -q "^agent-relay-secrets $k " || fail "first install: $k missing"; done
pass "first install creates the five Secrets with every generated key"

python3 - "$MOCK_STORE/agent-relay-secrets.json" <<'PY'
import base64, json, sys
o = json.load(open(sys.argv[1])); o["data"]["oidc-client-secret"] = base64.b64encode(b"SYNTHETIC-oidc").decode()
o["metadata"]["resourceVersion"] = str(int(o["metadata"]["resourceVersion"]) + 1); json.dump(o, open(sys.argv[1], "w"))
PY
before="$(snap)"; run_cs "$F" || fail "rerun exited non-zero"
[ "$(grep -c ' unchanged$' "$ROOT/out")" = 5 ] || fail "rerun: expected five unchanged"
[ "$before" = "$(snap)" ] || fail "rerun changed a key"
pass "an unchanged rerun changes nothing and keeps the cluster-only key"

I="$ROOT/incomplete"; cp -R "$F" "$I"; rm -f "$I/agent-relay-secrets/selfhost-encryption-key" "$I/agent-relay-secrets/SUMMARY_MASTER_KEYS"
before="$(snap)"; set +e; run_cs "$I"; rc=$?; set -e
[ "$rc" = 3 ] || fail "incomplete folder: expected exit 3, got $rc"
grep -q 'selfhost-encryption-key' "$ROOT/out" && grep -q 'SUMMARY_MASTER_KEYS' "$ROOT/out" || fail "incomplete folder: missing keys not named"
[ "$before" = "$(snap)" ] && [ ! -e "$I/agent-relay-secrets/selfhost-encryption-key" ] || fail "incomplete folder: something changed"
pass "an incomplete folder stops, generating and changing nothing"

M="$ROOT/mismatch"; cp -R "$F" "$M"; printf 'SYNTHETIC-other' >"$M/agent-relay-read-api/db-url"
before="$(snap)"; set +e; run_cs "$M"; rc=$?; set -e
[ "$rc" = 3 ] && grep -q 'agent-relay-read-api: .*db-url' "$ROOT/out" && [ "$before" = "$(snap)" ] || fail "mismatch: expected exit 3 naming db-url, cluster unchanged"
pass "a local value that differs from the cluster stops, changing nothing"

B="$ROOT/both"; cp -R "$F" "$B"; cp -R "$MOCK_STORE" "$ROOT/store-saved"
rm -f "$B/agent-relay-secrets/selfhost-setup-key" "$B/agent-relay-ingest-edge-runtime/introspect-secret"
python3 - "$MOCK_STORE/agent-relay-secrets.json" <<'PY'
import json, sys
o = json.load(open(sys.argv[1])); del o["data"]["selfhost-setup-key"]; json.dump(o, open(sys.argv[1], "w"))
PY
printf 'SYNTHETIC-other' >"$B/search-indexer-runtime/db-url"
folder_before="$(tree_sum "$B")"; before="$(snap)"; set +e; run_cs "$B"; rc=$?; set -e
[ "$rc" = 3 ] || fail "refusal with keys to generate: expected exit 3, got $rc"
[ "$folder_before" = "$(tree_sum "$B")" ] || fail "refusal with keys to generate: the local folder changed"
[ "$before" = "$(snap)" ] || fail "refusal with keys to generate: the cluster changed"
pass "a refused run leaves the local folder and the cluster unchanged, even with a key to generate"
D="$ROOT/deleted"; cp -R "$F" "$D"; rm -f "$D/agent-relay-secrets/selfhost-encryption-key" "$D/agent-relay-secrets/SUMMARY_MASTER_KEYS"
rm -f "$MOCK_STORE/agent-relay-secrets.json"
folder_before="$(tree_sum "$D")"; before="$(snap)"; set +e; run_cs "$D"; rc=$?; set -e
[ "$rc" = 3 ] && grep -q 'already has Secrets' "$ROOT/out" && grep -q SUMMARY_MASTER_KEYS "$ROOT/out" || fail "deleted agent-relay-secrets: expected exit 3"
[ "$folder_before" = "$(tree_sum "$D")" ] && [ "$before" = "$(snap)" ] || fail "deleted agent-relay-secrets: something changed"
pass "with agent-relay-secrets gone but other Secrets present, nothing is generated"
rm -rf "$MOCK_STORE"; mv "$ROOT/store-saved" "$MOCK_STORE"

A="$ROOT/add"; cp -R "$F" "$A"; printf 'SYNTHETIC-new' >"$A/search-indexer-owner/new-key"
before="$(snap)"; run_cs "$A" || fail "add: exited non-zero"
grep -q 'search-indexer-owner added 1' "$ROOT/out" || fail "add: expected one added key"
[ -z "$(comm -23 <(echo "$before") <(snap))" ] && [ "$(comm -13 <(echo "$before") <(snap) | wc -l | tr -d ' ')" = 1 ] || fail "add: an existing key changed"
pass "a key missing from the cluster is added on its own"

python3 - "$MOCK_STORE/agent-relay-secrets.json" <<'PY'
import json, sys
o = json.load(open(sys.argv[1])); del o["data"]["SUMMARY_MASTER_KEYS"]
o["metadata"]["resourceVersion"] = str(int(o["metadata"]["resourceVersion"]) + 1); json.dump(o, open(sys.argv[1], "w"))
PY
before="$(snap)"; run_cs "$A" || fail "generated key missing from the cluster only: exited non-zero"
grep -q 'agent-relay-secrets added 1' "$ROOT/out" && [ -z "$(comm -23 <(echo "$before") <(snap))" ] && snap | grep -q '^agent-relay-secrets SUMMARY_MASTER_KEYS ' \
  || fail "generated key missing from the cluster only: expected it added from the folder, nothing else changed"
pass "a generated key the folder has but the cluster lacks is added from the folder, not regenerated"

mkdir "$A/.secret-files.lock"; printf 'SYNTHETIC-new5' >"$A/search-indexer-owner/new-key-5"
before="$(snap)"; set +e; run_cs "$A"; rc=$?; set -e
[ "$rc" = 5 ] && grep -q 'another run' "$ROOT/out" && [ "$before" = "$(snap)" ] || fail "lock held: expected exit 5, nothing changed"
rmdir "$A/.secret-files.lock"; rm -f "$A/search-indexer-owner/new-key-5"
pass "a second run on the same folder waits for the first (lock), changing nothing"

set +e; MOCK_MKTEMP_FAIL=1 run_cs "$A"; rc=$?; set -e
[ "$rc" != 0 ] && [ ! -e "$A/.secret-files.lock" ] || fail "mktemp failure: expected a failure that releases the lock"
pass "a failure right after taking the lock still releases it"

printf 'SYNTHETIC-new3' >"$A/search-indexer-owner/new-key-3"
before="$(snap)"; set +e; MOCK_PATCH_FAIL=1 run_cs "$A"; rc=$?; set -e
[ "$rc" = 1 ] && grep -q 'kubectl patch failed' "$ROOT/out" && grep -q Forbidden "$ROOT/out" && ! grep -q 'changed while this ran' "$ROOT/out" \
  || { cat "$ROOT/out" >&2; echo "rc=$rc" >&2; fail "a failed patch that is not a conflict: expected exit 1 with kubectl error"; }
[ "$before" = "$(snap)" ] || fail "a failed patch changed the cluster"
rm -f "$A/search-indexer-owner/new-key-3"
pass "a failed patch that is not a conflict shows kubectl's error, not a retry hint"

printf 'SYNTHETIC-new2' >"$A/search-indexer-owner/new-key-2"
set +e; MOCK_CONCURRENT=1 run_cs "$A"; rc=$?; set -e
[ "$rc" != 0 ] || fail "concurrent edit: expected the patch to be refused"
snap | grep -q '^search-indexer-owner concurrent-key ' && ! snap | grep -q 'new-key-2' || fail "concurrent edit: lost or overwrote a key"
before="$(snap)"; run_cs "$A" || fail "retry after concurrent edit failed"
[ -z "$(comm -23 <(echo "$before") <(snap))" ] && snap | grep -q 'new-key-2' || fail "retry: an existing key changed"
pass "a concurrent edit makes the patch fail; the retry keeps both writers' keys"

H="$ROOT/helper"; folder "$H"; cd "$ROOT"
SECRET_FILES="$H" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1 || fail "helper first install failed"
for k in $GEN; do [ -s "$H/agent-relay-secrets/$k" ] || fail "helper: $k not generated"; done
sum="$(cat "$H"/agent-relay-secrets/* | cksum)"
SECRET_FILES="$H" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1 || fail "helper rerun failed"
[ "$sum" = "$(cat "$H"/agent-relay-secrets/* | cksum)" ] || fail "helper rerun changed a local key"
rm -f "$H/agent-relay-secrets/selfhost-encryption-key" secrets.yaml
hfolder="$(tree_sum "$H")"
set +e; SECRET_FILES="$H" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$hfolder" = "$(tree_sum "$H")" ] || fail "helper incomplete folder: the local folder changed"
[ "$rc" = 3 ] && grep -q selfhost-encryption-key "$ROOT/out" && [ ! -e secrets.yaml ] && [ ! -e "$H/agent-relay-secrets/selfhost-encryption-key" ] \
  || fail "helper incomplete folder: expected exit 3, nothing written"
pass "helper: generates on a first install only; an incomplete folder stops"

G="$ROOT/helper-partial"; folder "$G"; rm -rf "$G/search-indexer-owner"; gsum="$(tree_sum "$G")"
set +e; SECRET_FILES="$G" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$rc" = 1 ] && grep -q 'no .*search-indexer-owner' "$ROOT/out" && [ "$gsum" = "$(tree_sum "$G")" ] || fail "helper with a missing Secret folder: expected exit 1, nothing generated"
pass "helper: a missing Secret folder stops before any key is generated"

HO="$ROOT/helper-no-rand"; folder "$HO"; hs="$(cd "$HO" && find . -type f | LC_ALL=C sort | xargs cat | cksum)"
set +e; MOCK_OPENSSL_FAIL=1 SECRET_FILES="$HO" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$rc" != 0 ] && [ "$hs" = "$(cd "$HO" && find . -type f | LC_ALL=C sort | xargs cat | cksum)" ] && [ ! -e "$HO/agent-relay-secrets/SUMMARY_MASTER_KEYS" ] \
  || fail "helper openssl failure: expected a failure with nothing written"
pass "helper: a failed openssl rand writes no key"

# No create-secrets.sh output contains a value from any folder used above.
find "$ROOT" -path "$ROOT/store*" -prune -o -type f \( -path '*/agent-relay-*/*' -o -path '*/search-indexer-*/*' \) -print >"$ROOT/value-files"
while read -r f; do
  v="$(cat "$f")"; [ -n "$v" ] || continue
  if grep -qF -- "$v" "$ROOT/all-out"; then fail "create-secrets.sh printed the value of ${f#"$ROOT"/}"; fi
done <"$ROOT/value-files"
pass "create-secrets.sh output never contains a secret value"

HE="$ROOT/helper-empty"; folder "$HE"; : >"$HE/agent-relay-secrets/SUMMARY_MASTER_KEYS"
SECRET_FILES="$HE" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1 || { cat "$ROOT/out" >&2; fail "helper with an empty key file: exited non-zero"; }
for k in $GEN; do [ -s "$HE/agent-relay-secrets/$k" ] || fail "helper with an empty key file: $k empty"; done
grep -q '^k1:' "$HE/agent-relay-secrets/SUMMARY_MASTER_KEYS" || fail "helper with an empty key file: SUMMARY_MASTER_KEYS not replaced"
pass "helper: an empty key file left by an interrupted write is replaced on a first install"

HT="$ROOT/helper-midfail"; folder "$HT"; hts="$(tree_sum "$HT")"; mkdir -p "$ROOT/tmp-helper"
set +e; MOCK_OPENSSL_FAIL_AFTER=3 MOCK_OPENSSL_COUNT="$ROOT/openssl-count" MOCK_TMP="$ROOT/tmp-helper" SECRET_FILES="$HT" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$rc" != 0 ] && [ "$hts" = "$(tree_sum "$HT")" ] || fail "helper openssl failure after 3 keys: expected a failure with the folder unchanged"
[ "$(cat "$ROOT/openssl-count")" = 4 ] || fail "helper openssl failure after 3 keys: the failure was not reached"
[ -z "$(ls -A "$ROOT/tmp-helper")" ] || fail "helper openssl failure after 3 keys: temporary key copies were left in TMPDIR"
pass "helper: an openssl failure partway through leaves no temporary key copies and no saved key"

HL="$ROOT/helper-lock"; folder "$HL"; mkdir "$HL/.secret-files.lock"; hls="$(tree_sum "$HL")"
set +e; SECRET_FILES="$HL" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$rc" = 5 ] && grep -q 'another run' "$ROOT/out" && [ "$hls" = "$(tree_sum "$HL")" ] || fail "helper with the folder locked: expected exit 5, nothing written"
rmdir "$HL/.secret-files.lock"
pass "helper: waits for another writer of the same folder (shared lock)"

HM="$ROOT/helper-mvfail"; folder "$HM"; SECRET_FILES="$HM" "$TEST_BASH" "$HP" >/dev/null 2>&1 || fail "helper setup run failed"
rm -f "$HM/agent-relay-ingest-edge-runtime/introspect-secret"; hms="$(tree_sum "$HM")"
set +e; MOCK_CP_FAIL=1 SECRET_FILES="$HM" "$TEST_BASH" "$HP" >"$ROOT/out" 2>&1; rc=$?; set -e
[ "$rc" = 1 ] && [ "$hms" = "$(tree_sum "$HM")" ] && [ -z "$(find "$HM" -name '.*.tmp.*')" ] && [ ! -e "$HM/.secret-files.lock" ] \
  || fail "helper failed introspect install: expected exit 1, folder unchanged, no temporary file, lock released"
SECRET_FILES="$HM" "$TEST_BASH" "$HP" >/dev/null 2>&1 && cmp -s "$HM/agent-relay-secrets/relaycontrol-introspect-secret" "$HM/agent-relay-ingest-edge-runtime/introspect-secret" \
  || fail "helper retry: the introspect copy was not installed"
pass "helper: the introspect copy is installed atomically; a failed write leaves no temporary or partial file"

