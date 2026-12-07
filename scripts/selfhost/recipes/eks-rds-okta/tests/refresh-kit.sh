#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034  # expect strings (which read o, rc) are eval'd later
# Offline tests for refresh-kit.sh: a stub curl plays the GitHub API and
# raw.githubusercontent.com, serving this checkout's recipe as the "published"
# one. Run on its own (bash tests/refresh-kit.sh) or through tests/offline.sh.
set -uo pipefail
umask 077
KIT="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
t_ok()  { echo "PASS  $*"; PASS=$((PASS+1)); }
t_bad() { echo "FAIL  $*"; FAIL=$((FAIL+1)); }
expect() { if eval "$2"; then t_ok "$1"; else t_bad "$1"; fi; }
B="${REFRESH_TEST_BASH:-bash}"
SHA=89abcdef0123456789abcdef0123456789abcdef

# The published recipe: the tracked and new files of this folder (no env.sh,
# evidence or fetched vendor scripts), plus an env.sh to prove it is never written.
PUB="$T/pub"; mkdir -p "$PUB" "$T/bin"
( cd "$KIT" && find . -type f ! -path './evidence/*' ! -path './vendor/scripts/*' ! -path './kit-backups/*' ! -name env.sh ! -name '*.pyc' ! -name '.go-*' \
    ! -name eraser-iam-policy.json | sed 's#^\./##' ) | while read -r f; do mkdir -p "$PUB/$(dirname "$f")"; cp -p "$KIT/$f" "$PUB/$f"; done
echo "export KUBE_CONTEXT=from-the-repo" > "$PUB/env.sh"
python3 - "$PUB" "$T" "$SHA" <<'PY'
import hashlib, json, os, sys
pub, t, sha = sys.argv[1:4]
tree = []
for root, _, files in os.walk(pub):
    for f in files:
        p = os.path.join(root, f); rel = os.path.relpath(p, pub); data = open(p, "rb").read()
        tree.append({"path": rel, "type": "blob", "mode": "100755" if os.access(p, os.X_OK) else "100644",
                     "sha": hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()})
json.dump({"sha": "f" * 40, "tree": tree, "truncated": False}, open(os.path.join(t, "tree.json"), "w"))
json.dump({"sha": sha}, open(os.path.join(t, "commit.json"), "w"))
json.dump([{"name": "eks-rds-okta", "type": "dir", "sha": "f" * 40}], open(os.path.join(t, "parent.json"), "w"))
PY
cat > "$T/bin/curl" <<'X'
#!/usr/bin/env bash
url=""; out=""; cfg=""; while (( $# )); do case "$1" in -o) out="$2"; shift ;; -K) cfg="$2"; shift ;; https://*) url="$1" ;; esac; shift; done
echo "$url" >> "$T/curl.log"; [[ -s "$cfg" ]] && cat "$cfg" >> "$T/curl-cfg.log"
[[ -n "${STUB_API_FAIL:-}" && "$url" == https://api.test/* ]] && { echo "curl: (22) 403" >&2; exit 22; }
case "$url" in
  https://api.test/repos/AgentWorkforce/infra/commits/*) cp "$T/commit.json" "$out" ;;
  https://api.test/repos/AgentWorkforce/infra/contents/scripts/selfhost/recipes\?ref=*) cp "$T/parent.json" "$out" ;;
  https://api.test/repos/AgentWorkforce/infra/git/trees/*) cp "$T/tree.json" "$out" ;;
  https://raw.test/AgentWorkforce/infra/*/scripts/selfhost/recipes/eks-rds-okta/*)
    p="${url#*/eks-rds-okta/}"; [[ -f "$PUB/$p" ]] || exit 22; cp "$PUB/$p" "$out"
    [[ "${STUB_TAMPER:-}" == "$p" ]] && echo "# changed" >> "$out" ;;
  *) exit 22 ;;
esac
exit 0
X
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" T PUB KIT_GITHUB_API=https://api.test KIT_GITHUB_RAW=https://raw.test

# An old kit: the operator's env.sh and values (inside the kit), STATE_DIR inside
# it too, an outdated lib.sh, a file of their own, evidence, a stale vendor script.
old_kit() {
  O="$T/ar-kit"; rm -rf "$O" "$T/curl.log" "$T/curl-cfg.log"; mkdir -p "$O/evidence/run1" "$O/state" "$O/vendor/scripts/selfhost"
  printf 'export KUBE_CONTEXT=customer-ctx\nexport VALUES="%s/values.yaml"\nexport STATE_DIR="%s/state"\n' "$O" "$O" > "$O/env.sh"
  echo "relay-control: {}" > "$O/values.yaml"; echo "secret" > "$O/state/passwords"; echo "old" > "$O/lib.sh"; echo "old" > "$O/07-verify.sh"
  echo "mine" > "$O/notes.txt"; echo "log" > "$O/evidence/run1/x.txt"
  cp "$KIT/vendor/SHA256SUMS" "$O/vendor/"; echo "stale" > "$O/vendor/scripts/selfhost/configure-rds.sh"
  cp "$KIT/refresh-kit.sh" "$O/refresh-kit.sh"   # what the one-liner downloads
  cp "$O/env.sh" "$T/env.before"
}
same_as_old() { [[ "$(cat "$O/lib.sh")" == old && ! -e "$O/update.sh" && ! -d "$O/kit-backups" ]] && cmp -s "$O/env.sh" "$T/env.before"; }

old_kit
o="$(cd "$O" && "$B" refresh-kit.sh --ref agent-relay-2026.12.9 2>&1)"; rc=$?
expect "refresh: exit 0, every file checked against the git tree, commit and kit digest printed" \
  '[[ $rc == 0 ]] && grep -q "every file matches the git tree at $SHA" <<<"$o" && grep -qE "kit digest [0-9a-f]{64}" <<<"$o"'
expect "refresh: env.sh, VALUES and STATE_DIR untouched (even though the published tree has an env.sh)" \
  'cmp -s "$O/env.sh" "$T/env.before" && [[ "$(cat "$O/values.yaml")" == "relay-control: {}" && "$(cat "$O/state/passwords")" == secret ]] && grep -q "kept yours: env.sh" <<<"$o"'
expect "refresh: new scripts in place (update.sh executable, lib.sh replaced)" '[[ -x "$O/update.sh" ]] && cmp -s "$O/lib.sh" "$PUB/lib.sh" && cmp -s "$O/09-upgrade.sh" "$PUB/09-upgrade.sh"'
expect "refresh: the old kit is backed up (private), without evidence or STATE_DIR" \
  'b="$(ls -d "$O"/kit-backups/*/)"; [[ "$(cat "$b/lib.sh")" == old && -f "$b/env.sh" && ! -e "$b/evidence" && ! -e "$b/state" ]] && [[ "$(ls -ld "$O/kit-backups" | cut -c1-10)" == drwx------ ]]'
expect "refresh: evidence and the operator's own file stay; the latter is reported" '[[ -f "$O/evidence/run1/x.txt" && -f "$O/notes.txt" ]] && grep -q "left in place):.*notes.txt" <<<"$o"'
expect "refresh: a vendored script that no longer matches its pin moves to the backup" '[[ ! -e "$O/vendor/scripts/selfhost/configure-rds.sh" ]] && grep -q "moved vendor/scripts/selfhost/configure-rds.sh" <<<"$o"'
expect "refresh: the ref is resolved to one commit and every file comes from it" \
  'grep -q "api.test/repos/AgentWorkforce/infra/commits/agent-relay-2026.12.9" "$T/curl.log" && grep -q "raw.test/AgentWorkforce/infra/$SHA/" "$T/curl.log" && ! grep "raw.test" "$T/curl.log" | grep -qv "/$SHA/"'
DIGEST="$(sed -nE 's/^ *kit digest ([0-9a-f]{64})$/\1/p' <<<"$o" | head -n1)"

old_kit
o="$(cd "$O" && STUB_TAMPER=08-session-erase.sh "$B" refresh-kit.sh --ref main 2>&1)"; rc=$?
expect "a download that differs from the git tree: refused, kit unchanged" '[[ $rc != 0 ]] && grep -q "do not match the git tree" <<<"$o" && same_as_old'
old_kit
o="$(cd "$O" && "$B" refresh-kit.sh --ref main --sha256 "$(printf '0%.0s' {1..64})" 2>&1)"; rc=$?
expect "--sha256 that is not the kit digest: refused, kit unchanged" '[[ $rc != 0 ]] && grep -q "is not the --sha256 you gave" <<<"$o" && same_as_old'
old_kit
o="$(cd "$O" && "$B" refresh-kit.sh --ref main --sha256 "$DIGEST" 2>&1)"; rc=$?
expect "--sha256 equal to the kit digest: accepted" '[[ $rc == 0 ]] && grep -q "kit digest matches --sha256" <<<"$o"'
old_kit
o="$(cd "$O" && STUB_API_FAIL=1 "$B" refresh-kit.sh --ref main 2>&1)"; rc=$?
expect "GitHub API unreachable: refused, kit unchanged" '[[ $rc != 0 ]] && grep -q "nothing changed" <<<"$o" && same_as_old'
old_kit
o="$(cd "$O" && GITHUB_TOKEN=ghp_synthetictoken "$B" refresh-kit.sh --ref main 2>&1)"; rc=$?
expect "GITHUB_TOKEN: sent in a curl config file (not argv), never printed" '[[ $rc == 0 ]] && grep -q "Bearer ghp_synthetictoken" "$T/curl-cfg.log" && ! grep -q ghp_synthetictoken <<<"$o"'
old_kit
o="$(cd "$O" && "$B" refresh-kit.sh --ref 'main;rm' 2>&1)"; rc=$?
expect "a ref that is not a git ref: refused" '[[ $rc != 0 ]] && grep -q "is not a git ref" <<<"$o" && same_as_old'
old_kit
mkdir -p "$O/data/state"; echo "secret" > "$O/data/state/passwords"; echo "x" > "$O/data/other.txt"
sed -i.bak "s#STATE_DIR=.*#STATE_DIR=\"$O/data/state\"#" "$O/env.sh"; rm -f "$O/env.sh.bak"
o="$(cd "$O" && "$B" refresh-kit.sh --ref main 2>&1)"; rc=$?
expect "STATE_DIR deeper inside a kit folder: that folder is not backed up (secrets stay out of the backup)" \
  'b="$(ls -d "$O"/kit-backups/*/)"; [[ $rc == 0 && ! -e "$b/data" && "$(cat "$O/data/state/passwords")" == secret ]] && grep -q "not backed up: data (holds STATE_DIR" <<<"$o"'
old_kit
mkdir -p "$T/outside"; rm -rf "$O/vendor"; ln -s "$T/outside" "$O/vendor"
o="$(cd "$O" && "$B" refresh-kit.sh --ref main 2>&1)"; rc=$?
expect "a symlinked folder in the kit: refused before installing, nothing written through it" \
  '[[ $rc != 0 ]] && grep -q "is a symlink" <<<"$o" && [[ -z "$(ls -A "$T/outside")" && "$(cat "$O/lib.sh")" == old ]]'
rm -f "$O/vendor"

echo; echo "refresh-kit tests: $PASS passed, $FAIL failed"
(( FAIL == 0 ))
