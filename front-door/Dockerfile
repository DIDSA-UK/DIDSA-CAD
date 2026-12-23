# The front door: the official Caddy image (Apache-2.0), x86-64 and ARM, with DIDSA's Caddyfile in it. The files are copied in, not mounted, so that
# `up -d --build` after an update makes a new image and Compose replaces the running container; a changed mounted file would go unnoticed.
FROM caddy:2.10.2-alpine@sha256:4c6e91c6ed0e2fa03efd5b44747b625fec79bc9cd06ac5235a779726618e530d

COPY Caddyfile /etc/caddy/Caddyfile
COPY check-settings.sh /usr/local/bin/check-settings.sh
