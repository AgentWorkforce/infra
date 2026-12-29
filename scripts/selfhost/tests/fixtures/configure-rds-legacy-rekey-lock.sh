# Verbatim rekey_lock_acquire / rekey_lock_release from configure-rds.sh before
# #792 (dbef06af^), the release-pinned installer a newer one can share a
# STATE_DIR with. Sourced after configure-rds.sh by configure-rds-guards-test.sh
# to replace the current functions in a "legacy" contender. Test fixture only.
rekey_lock_acquire() {
  local lock="$STATE_DIR/rekey.lock" owner again nonce _
  [[ -z "$REKEY_LOCK_HELD" ]] || return 0
  nonce="$(openssl rand -hex 16)" && [[ ${#nonce} == 32 ]] || die "could not make a re-key lock token; nothing was changed"
  REKEY_LOCK_TOKEN="$$ $(uname -n) $nonce"
  mkdir -p "$STATE_DIR" || die "could not prepare $STATE_DIR; nothing was changed"
  for _ in 1 2 3; do
    if mkdir "$lock" 2>/dev/null; then
      REKEY_LOCK_HELD="$lock"
      { printf '%s\n' "$REKEY_LOCK_TOKEN" >"$lock/owner.tmp" && mv -f "$lock/owner.tmp" "$lock/owner"; } \
        || die "could not write the re-key lock $lock; nothing was changed"
      return 0
    fi
    owner="$(cat "$lock/owner" 2>/dev/null || true)"
    rekey_lock_owner_dead "$owner" \
      || die "another configure-rds.sh run on this STATE_DIR holds the re-key lock $lock (${owner:-its owner is still being written}). Wait for it to finish; if that run is gone, remove $lock and rerun. Nothing was changed"
    # Only one contender replaces a dead owner's lock, and only that same lock.
    mkdir "$lock.takeover" 2>/dev/null \
      || die "another run is recovering the re-key lock $lock; rerun once it is done (if no run is, remove $lock.takeover). Nothing was changed"
    again="$(cat "$lock/owner" 2>/dev/null || true)"
    if [[ "$again" == "$owner" ]]; then
      info "taking over the re-key lock of run ${owner%% *} on $(uname -n) (no longer running)"
      rm -rf "$lock"
    fi
    rmdir "$lock.takeover"
  done
  die "could not take the re-key lock $lock; nothing was changed"
}
rekey_lock_release() { # only our own lock: a replacement owner's is left alone
  [[ -n "${REKEY_LOCK_HELD:-}" ]] || return 0
  if [[ "$(cat "$REKEY_LOCK_HELD/owner" 2>/dev/null || true)" == "$REKEY_LOCK_TOKEN" ]]; then rm -rf "$REKEY_LOCK_HELD"; fi
  REKEY_LOCK_HELD=""
}
