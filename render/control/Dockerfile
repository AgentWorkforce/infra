# syntax=docker/dockerfile:1.7
#
# relay-control for the Render Blueprint (../../render.yaml). It is the
# published image, pinned by the digest that self-hosted/customer-images.yaml
# and charts/relay-control record, plus control-entrypoint.sh, which derives
# the database URLs and public origins that a Blueprint cannot express.
# Nothing is rebuilt from source.
FROM ghcr.io/agentworkforce/relay-control:0.5.49-include-stale@sha256:a0d6e0f9fe18e0a51de80522a56c71e13727ffe67428742f86edea5fd32478da

COPY --chmod=0555 control-entrypoint.sh render-db.mjs /opt/agent-relay-render/

ENTRYPOINT ["/opt/agent-relay-render/control-entrypoint.sh"]
CMD ["serve"]
