#!/usr/bin/env bash
# refresh-kit.sh: replace this kit's scripts with the recipe as published at a
# git ref of github.com/AgentWorkforce/infra, keeping your settings. Runs from an
# old kit that has none of the new scripts:
#
#   cd ~/ar-kit
#   R=agent-relay-2026.12.9   # the release tag (or branch) whose kit you want
#   curl -fsSLo refresh-kit.sh "https://raw.githubusercontent.com/AgentWorkforce/infra/$R/scripts/selfhost/recipes/eks-rds-okta/refresh-kit.sh"
#   bash refresh-kit.sh --ref "$R"
#
#   --ref REF        tag, branch or commit (default main). It is resolved to one commit first,
#                    and every file comes from that commit.
#   --kit DIR        the kit to refresh (default: the folder this script is in)
#   --sha256 DIGEST  also require this kit digest (printed by every run; a digest given to you
#                    out of band, e.g. by Agent Relay support, pins the exact files)
#
# How the files are checked: the commit, then the recipe folder's git tree at
# that commit, are read from the GitHub API; each file is downloaded from
# raw.githubusercontent.com at the same commit and must hash (git blob SHA-1) to
# the tree's entry, or nothing changes. That catches a truncated, altered or
# mixed-version download; it trusts GitHub (TLS) for what the ref contains, as a
# git clone would. Then:
#   - the whole old kit (except evidence/ and earlier backups) is copied to
#     kit-backups/<time>/ (private),
#   - every recipe file is put in place (old files the recipe no longer has stay),
#   - env.sh, your VALUES file and STATE_DIR (when inside the kit), evidence/
#     and kit-backups/ are never written; env.sh is compared byte for byte after,
#   - a vendored release script whose pin (vendor/SHA256SUMS) changed is moved
#     to the backup, so the next run fetches the pinned one.
# Needs curl and python3 (the kit needs both anyway). GITHUB_TOKEN, if set, is
# sent to api.github.com only (higher rate limit); it is never printed.
main() {
  set -euo pipefail
  umask 077
  local REF="" KIT="" PIN="" REPO="AgentWorkforce/infra" RPATH="scripts/selfhost/recipes/eks-rds-okta"
  local API="${KIT_GITHUB_API:-https://api.github.com}" RAW="${KIT_GITHUB_RAW:-https://raw.githubusercontent.com}"
  while (( $# )); do
    case "$1" in
      --ref) [[ $# -ge 2 ]] || die "--ref needs a tag, branch or commit"; REF="$2"; shift ;;
      --ref=*) REF="${1#--ref=}" ;;
      --kit) [[ $# -ge 2 ]] || die "--kit needs a folder"; KIT="$2"; shift ;;
      --kit=*) KIT="${1#--kit=}" ;;
      --sha256) [[ $# -ge 2 ]] || die "--sha256 needs a digest"; PIN="$2"; shift ;;
      --sha256=*) PIN="${1#--sha256=}" ;;
      -h|--help) sed -n '2,/^main()/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; return 0 ;;
      *) die "unknown option $1 (bash refresh-kit.sh --help)" ;;
    esac
    shift
  done
  if [[ -z "$REF" ]]; then REF=main; echo "    WARN  no --ref: using main (a release tag gives a kit you can name and repeat)"; fi
  [[ "$REF" =~ ^[A-Za-z0-9._/-]{1,200}$ ]] || die "--ref '$REF' is not a git ref"
  [[ -z "$PIN" || "$PIN" =~ ^[0-9a-f]{64}$ ]] || die "--sha256 is 64 hex characters"
  [[ -n "$KIT" ]] || KIT="$(cd "$(dirname "$0")" && pwd)"
  KIT="$(cd "$KIT" && pwd)" || die "no folder $KIT"
  local t; for t in curl python3; do command -v "$t" >/dev/null || die "$t is not installed"; done
  [[ -f "$KIT/env.sh" ]] || echo "    WARN  $KIT has no env.sh: refreshing anyway (copy env.example.sh to env.sh after)"

  W="$(mktemp -d "$KIT/.kit-refresh.XXXXXX")"; chmod 700 "$W"
  trap 'rm -rf "$W"' EXIT
  trap 'exit 130' INT
  local CFG="$W/curl.cfg"; : > "$CFG"
  [[ -z "${GITHUB_TOKEN:-}" ]] || printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" > "$CFG"
  api() { curl -fsSL --max-time 60 -K "$CFG" -H 'Accept: application/vnd.github+json' "$API/$1" -o "$2" 2>"$W/err" \
            || die "GitHub API $1 failed: $(head -c 200 "$W/err") (rate limit? set GITHUB_TOKEN); nothing changed"; }

  printf '==> Resolving %s in %s\n' "$REF" "$REPO"
  api "repos/$REPO/commits/$REF" "$W/commit.json"
  local SHA; SHA="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["sha"])' "$W/commit.json" 2>/dev/null || true)"
  [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || die "could not resolve $REF to a commit; nothing changed"
  echo "    commit $SHA"
  api "repos/$REPO/contents/${RPATH%/*}?ref=$SHA" "$W/parent.json"
  local TREE; TREE="$(python3 -I -c 'import json,sys
for e in json.load(open(sys.argv[1])):
    if e.get("name") == sys.argv[2] and e.get("type") == "dir": print(e["sha"])' "$W/parent.json" "${RPATH##*/}" 2>/dev/null || true)"
  [[ "$TREE" =~ ^[0-9a-f]{40}$ ]] || die "$RPATH does not exist at $REF; nothing changed"
  api "repos/$REPO/git/trees/$TREE?recursive=1" "$W/tree.json"
  # "mode sha path" for every file; refuses links, submodules, odd paths and a truncated tree
  python3 -I - "$W/tree.json" > "$W/files" <<'PY' || die "the recipe tree is not usable (above); nothing changed"
import json, re, sys
t = json.load(open(sys.argv[1]))
if t.get("truncated"): sys.exit("tree listing truncated")
for e in t["tree"]:
    if e["type"] == "tree": continue
    p = e["path"]
    if e["type"] != "blob" or e["mode"] not in ("100644", "100755"): sys.exit(f"unexpected entry {p} ({e['type']} {e['mode']})")
    if not re.fullmatch(r"[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*", p) or any(s in (".", "..") for s in p.split("/")): sys.exit(f"unsafe path {p}")
    print(e["mode"], e["sha"], p)
PY
  [[ -s "$W/files" ]] || die "the recipe tree at $REF is empty; nothing changed"
  grep -q ' update\.sh$' "$W/files" || echo "    WARN  the recipe at $REF has no update.sh (it predates the one-command update; pick a later ref)"

  printf '==> Downloading %s files at %s\n' "$(wc -l < "$W/files" | tr -d ' ')" "${SHA:0:12}"
  mkdir -p "$W/new"
  local mode p
  while read -r _ _ p; do
    mkdir -p "$W/new/$(dirname "$p")"
    curl -fsSL --max-time 120 "$RAW/$REPO/$SHA/$RPATH/$p" -o "$W/new/$p" 2>"$W/err" \
      || die "download of $p failed: $(head -c 200 "$W/err"); nothing changed"
  done < "$W/files"
  # every file hashes to its git tree entry; then the kit digest over all of them
  local DIGEST
  DIGEST="$(python3 -I - "$W/files" "$W/new" <<'PY'
import hashlib, os, sys
files, root = sys.argv[1:3]
bad, lines = [], []
for line in open(files):
    mode, sha, p = line.rstrip("\n").split(" ", 2)
    data = open(os.path.join(root, p), "rb").read()
    if hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest() != sha: bad.append(p)
    lines.append(f"{hashlib.sha256(data).hexdigest()}  {p}\n")
if bad: sys.exit("BAD " + " ".join(bad))
print(hashlib.sha256("".join(sorted(lines, key=lambda l: l[66:])).encode()).hexdigest())
PY
)" || die "downloaded files do not match the git tree of $REF (${DIGEST:-see above}); nothing changed"
  echo "    PASS  every file matches the git tree at $SHA"
  echo "    kit digest $DIGEST"
  if [[ -n "$PIN" ]]; then
    [[ "$DIGEST" == "$PIN" ]] || die "kit digest $DIGEST is not the --sha256 you gave ($PIN); nothing changed"
    echo "    PASS  kit digest matches --sha256"
  fi

  # Never written: env.sh, VALUES and STATE_DIR when they live in the kit, evidence/, kit-backups/.
  local KEEP="$W/keep"; printf '%s\n' env.sh evidence kit-backups > "$KEEP"
  local VALS="" STATE=""
  if [[ -f "$KIT/env.sh" ]]; then
    # shellcheck disable=SC2016  # expanded by the child bash that sources env.sh
    { read -r VALS; read -r STATE; } < <(cd "$KIT" && env -u VALUES -u STATE_DIR bash -c '. ./env.sh >/dev/null 2>&1; printf "%s\n%s\n" "${VALUES:-}" "${STATE_DIR:-}"' || true) || true
  fi
  local x; for x in "$VALS" "$STATE"; do
    [[ -n "$x" ]] || continue
    case "$x" in "$KIT"/*) echo "${x#"$KIT"/}" >> "$KEEP" ;; esac
  done
  kept() { local k; while read -r k; do [[ "$1" == "$k" || "$1" == "$k"/* ]] && return 0; done < "$KEEP"; return 1; }
  local ENV_SUM=""; [[ -f "$KIT/env.sh" ]] && ENV_SUM="$(cksum < "$KIT/env.sh")"

  local TS B; TS="$(date -u +%Y%m%dT%H%M%SZ)"; B="$KIT/kit-backups/$TS"
  mkdir -p "$B"; chmod 700 "$KIT/kit-backups" "$B"
  printf '==> Backing up the old kit to %s\n' "$B"
  local e n
  for e in "$KIT"/* "$KIT"/.[!.]*; do
    [[ -e "$e" || -L "$e" ]] || continue
    n="${e##*/}"
    case "$n" in evidence|kit-backups|.kit-refresh.*) continue ;; esac
    # STATE_DIR (Secret backups, credential files) never goes into the kit backup,
    # also when it sits deeper inside a top-level folder of the kit
    if [[ -n "$STATE" && ( "$e" == "$STATE" || "$STATE" == "$e"/* ) ]]; then
      echo "    not backed up: $n (holds STATE_DIR $STATE)"; continue
    fi
    cp -Rp "$e" "$B/" || die "backup of $n failed; nothing changed"
  done

  # A symlinked folder in the kit would make an install write outside it: refuse first.
  local dd c
  while read -r _ _ p; do
    dd="$(dirname "$p")"; c="$KIT"
    while [[ "$dd" != . ]]; do
      c="$KIT/${dd}"; [[ ! -L "$c" ]] || die "$c is a symlink: the refresh only writes inside $KIT; nothing changed (backup at $B)"
      dd="$(dirname "$dd")"
    done
  done < "$W/files"
  printf '==> Installing\n'
  local added=0 updated=0 same=0 skipped=""
  while read -r mode _ p; do
    if kept "$p"; then skipped="$skipped $p"; continue; fi
    if [[ -f "$KIT/$p" ]] && cmp -s "$W/new/$p" "$KIT/$p"; then same=$((same + 1))
    elif [[ -e "$KIT/$p" ]]; then updated=$((updated + 1)); echo "    updated $p"
    else added=$((added + 1)); echo "    added   $p"; fi
    mkdir -p "$KIT/$(dirname "$p")"
    if [[ "$mode" == 100755 ]]; then chmod 755 "$W/new/$p"; else chmod 644 "$W/new/$p"; fi
    # a new file moved into place (never written over in place): a running copy of this script keeps its own
    mv -f "$W/new/$p" "$KIT/$p" || die "could not install $p: restore from $B"
  done < "$W/files"
  # vendored release scripts whose pin changed: out of the way, fetched again on first use
  if [[ -f "$KIT/vendor/SHA256SUMS" ]]; then
    local want vp have
    while read -r want vp; do
      [[ -f "$KIT/vendor/$vp" ]] || continue
      have="$(python3 -I -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$KIT/vendor/$vp")"
      if [[ "$have" != "$want" ]]; then
        mkdir -p "$B/vendor-stale/$(dirname "$vp")"; mv "$KIT/vendor/$vp" "$B/vendor-stale/$vp"
        echo "    moved vendor/$vp (pin changed) to the backup; it is fetched again on first use"
      fi
    done < "$KIT/vendor/SHA256SUMS"
  fi
  if [[ -n "$ENV_SUM" ]]; then
    [[ "$(cksum < "$KIT/env.sh")" == "$ENV_SUM" ]] || die "env.sh changed during the refresh: restore it from $B/env.sh"
    echo "    PASS  env.sh unchanged"
  fi
  [[ -z "$skipped" ]] || echo "    kept yours:$skipped"
  local extra=""
  while IFS= read -r p; do
    grep -qxF "$p" <(cut -d' ' -f3- "$W/files") || extra="$extra $p"
  done < <(cd "$KIT" && find . -type f ! -path './evidence/*' ! -path './kit-backups/*' ! -path './.kit-refresh.*' ! -path './vendor/scripts/*' \
             ! -name env.sh ! -name '*.pyc' ! -name '.go-*' ! -name 'eraser-iam-policy.json' | sed 's#^\./##' | sort)
  [[ -z "$extra" ]] || echo "    not in the recipe at $REF (left in place):$extra"

  printf '\n==> Kit refreshed: %s (%s), %s added, %s updated, %s unchanged\n' "$REF" "${SHA:0:12}" "$added" "$updated" "$same"
  echo "    kit digest $DIGEST"
  echo "    backup     $B"
  echo "    kept       env.sh${VALS:+, VALUES ($VALS)}${STATE:+, STATE_DIR ($STATE)}"
  if [[ -f "$KIT/update.sh" ]]; then
    echo "Next: bash update.sh <version> --dry-run   then   bash update.sh <version>"
  fi
}
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
main "$@"; exit
