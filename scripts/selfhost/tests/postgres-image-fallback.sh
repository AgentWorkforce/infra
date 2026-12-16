#!/usr/bin/env bash
# Resolve a Docker Hub PostgreSQL test image before starting a fixture. The
# public ECR mirror is used only if pulling the same pinned index from Hub fails.
postgres_test_image() {
  local primary="$1" digest mirror
  if [[ ! "$primary" =~ ^(postgres|docker\.io/library/postgres):[0-9]+@sha256:([0-9a-f]{64})$ ]]; then
    printf '%s\n' "$primary"
    return
  fi
  digest="${BASH_REMATCH[2]}"
  if docker pull "$primary" >/dev/null 2>&1; then
    printf '%s\n' "$primary"
    return
  fi
  mirror="public.ecr.aws/docker/library/postgres@sha256:$digest"
  printf 'Docker Hub pull failed; trying the same PostgreSQL digest from public ECR\n' >&2
  docker pull "$mirror" >/dev/null || return 1
  printf '%s\n' "$mirror"
}
