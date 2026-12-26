# syntax=docker/dockerfile:1.7
#
# Dashboard edge for the Render Blueprint (../../render.yaml): Caddy routing
# the Control API paths to relay-control and everything else to relay-webapp
# on one public origin. See Caddyfile.
FROM caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0

COPY Caddyfile /etc/caddy/Caddyfile

# Fail the build, not the deploy, on a Caddyfile error. The upstreams are
# placeholders here; Render supplies the real ones at runtime.
RUN CONTROL_HOSTPORT=control:3000 WEBAPP_HOSTPORT=webapp:8080 \
    caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile

CMD ["caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
