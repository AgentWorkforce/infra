# Build from the NEW_DIRECTORY produced by stage.mjs, never the repository root.
# Public Node 24 multi-architecture index; linux/amd64 child is documented below.
FROM node:24-bookworm-slim@sha256:873f586f3794f52281bd039bf02c048a0be08fde619338f9941bad1eb6b34530
WORKDIR /app
COPY --chown=0:0 --chmod=0444 receiver.mjs envelope.ts /app/
USER 10001:10001
ENTRYPOINT ["node", "/app/receiver.mjs"]
