# syntax=docker/dockerfile:1.7
#
# Relaycast engine for the Render Blueprint (../../render.yaml). It is the
# published self-host image, pinned by the digest that
# self-hosted/customer-images.yaml records, with the Render entrypoint from
# AgentWorkforce/relaycast#749 added on top. Nothing is rebuilt from source.
#
# Render mounts persistent disks root-owned, but the engine runs as `node`, so
# the image starts as root only long enough for render-entrypoint.sh to chown
# /data. It then drops to `node` with setpriv.
FROM ghcr.io/agentworkforce/relaycast-self-host:12.15.0-selfhost.1@sha256:33ada5ffc7984c5d3d145d8b8758f91ef8e126fe76f33d89de21c11775a9bd4d

COPY --chmod=0555 render-entrypoint.sh /opt/relaycast/render-entrypoint.sh

# render-entrypoint.sh drops to node after the chown.
# hadolint ignore=DL3002
USER root
ENTRYPOINT ["/opt/relaycast/render-entrypoint.sh"]
