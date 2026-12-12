# syntax=docker/dockerfile:1

# The edge Caddy of Faclab (S8.1): the official build plus caddy-ratelimit, the module that limits
# requests by client IP (Caddy has no rate limit of its own). The module has no releases since
# v0.1.0 (2024): it is pinned to a commit. Same Caddy version in both stages
ARG CADDY_VERSION=2.11.9

FROM caddy:${CADDY_VERSION}-builder AS builder

ARG CADDY_VERSION
ARG CADDY_RATELIMIT_COMMIT=5625512f24f6f59d6f64fb3aafe5eecff0b286db
# Caddy 2.11.9 still builds with x/net v0.60.0 (GO-2026-6860, its HTML parser) and
# klauspost/compress v1.20.1 (CVE-2026-116591, a zstd decoder panic): the image scan fails on a
# HIGH with a fix (S9.3). compress 1.20.3 is the one Caddy's master already pins. Remove each
# replacement once Caddy's own go.mod has it
ARG X_NET_VERSION=v0.62.0
ARG COMPRESS_VERSION=v1.20.3
RUN xcaddy build "v${CADDY_VERSION}" \
    --with "github.com/mholt/caddy-ratelimit@${CADDY_RATELIMIT_COMMIT}" \
    --replace "golang.org/x/net=golang.org/x/net@${X_NET_VERSION}" \
    --replace "github.com/klauspost/compress=github.com/klauspost/compress@${COMPRESS_VERSION}"


FROM caddy:${CADDY_VERSION}-alpine

# The Alpine fixes the base image doesn't have yet (busybox and OpenSSL in December 2026): the
# image scan fails on a HIGH with a fix (S9.3), like faclab-web's image, which also upgrades
RUN apk upgrade --no-cache

COPY --from=builder /usr/bin/caddy /usr/bin/caddy

# The configuration is mounted by the compose file (Caddyfile and tls-*.caddy in /etc/caddy)
