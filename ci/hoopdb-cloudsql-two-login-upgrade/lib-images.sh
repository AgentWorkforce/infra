# Pinned multi-platform images, shared by fetch-pipeline.sh, test.sh and the
# lint.yml service container (keep PG_IMAGE identical to the workflow's
# services.postgres.image).
# postgres:16 is the same index digest scripts/selfhost/tests/rds-erase-search-postgres-test.sh pins.
PG_IMAGE="${PG_IMAGE:-postgres:16@sha256:07abc3f43c9395b0bdbbab36bc25ddb0e8d83cd4fcafb5fb7d6abe14ff156dd8}"
# Bun 1.4.2: the version relayhistory-pipeline's pg-proof workflow uses at the pin.
BUN_IMAGE="${BUN_IMAGE:-oven/bun:1.4.2@sha256:9114c058aeae42162ee16dd5084b95fe9473970bb6bcb5b232ab1630f0546895}"
