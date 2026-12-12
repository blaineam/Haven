# Haven relay in a container — pulls the prebuilt STATIC musl binary from the GitHub
# release (no Rust toolchain needed) and runs it. The binary is fully static and bundles
# its own TLS roots (webpki-roots), so it needs nothing from the OS but a place to store data.
#
# Ships official `cloudflared` next to haven-relay so free trycloudflare / named-token tunnels
# work out of the box (same model as Mac/desktop). Without it, Alpine has no curl at runtime
# and auto-download fails silently → LAN-only media URL and remote members never get media.
#
# Multi-arch: BuildKit/buildx sets TARGETARCH; the LEGACY builder (older NAS Docker) does NOT —
# there the declared-but-unset ARG tripped `set -u` (exit 2) before wget even ran, so we default
# it to "" and fall back to `uname -m` on the build machine (NAS builds are native-arch anyway).
# The default is a PINNED release whose SHA-256 is checked at build time (below); after that the
# relay keeps itself current with signed self-updates. To build a different tag, pass both
# `--build-arg HAVEN_RELAY_VERSION=vX.Y.Z --build-arg HAVEN_RELAY_SHA256=<hex>` (the digest is on
# the release page, or `gh api repos/blaineam/haven/releases/tags/vX.Y.Z --jq '.assets[]|.name+" "+.digest'`)
# — and set HAVEN_RELAY_UPDATE_CHANNEL=off if it should not self-update past your pin.
#
# ── SELF-UPDATING ──────────────────────────────────────────────────────────────────────────
# You only ever build this image ONCE. After that the relay updates itself: it checks GitHub
# Releases (anonymous GET, no telemetry), verifies each new binary's Ed25519 release signature,
# installs it into the DATA VOLUME (/data/update/bin — survives container recreation), and the
# entrypoint supervisor restarts into it. A new binary that fails its health check is rolled back
# and never retried. Channel: HAVEN_RELAY_UPDATE_CHANNEL=stable (default) | rc | off.
# ── SOURCE mode ────────────────────────────────────────────────────────────────────────────
# `--build-arg HAVEN_RELAY_SOURCE=1` builds the relay from GitHub at `HAVEN_RELAY_REF` (a branch,
# tag or commit sha) instead of downloading a release asset — so a relay fix can be tested on the
# box that actually has the problem WITHOUT cutting a release for every iteration.
#
#     docker compose build --build-arg HAVEN_RELAY_SOURCE=1 --build-arg HAVEN_RELAY_REF=main
#
# Be warned this is a REAL Rust build (the relay pulls in iroh and the whole net stack): minutes on
# a fast machine, considerably longer on a NAS CPU, and it wants a couple of GB of RAM. The default
# download path is untouched and still needs no toolchain at all.
# Base images are pinned by digest (multi-arch index): a moved tag cannot change what we build on.
# Refresh with: Scripts/docker-digest.sh rust:1-alpine alpine:3.24   (Dependabot's docker ecosystem also bumps these)
FROM rust:1-alpine@sha256:18f976945a72e7862f00f6aa3b3c96e4abb0db4316dbb098498b0eb1b936c915 AS build
ARG HAVEN_RELAY_SOURCE=0
ARG HAVEN_RELAY_REF=main
ARG HAVEN_RELAY_REPO=blaineam/haven
WORKDIR /src
RUN set -eux; \
    if [ "$HAVEN_RELAY_SOURCE" != "1" ]; then : > /haven-relay; exit 0; fi; \
    apk add --no-cache musl-dev pkgconfig openssl-dev wget tar; \
    wget -O /tmp/src.tgz "https://codeload.github.com/${HAVEN_RELAY_REPO}/tar.gz/${HAVEN_RELAY_REF}"; \
    tar -xzf /tmp/src.tgz -C /src --strip-components=1; \
    cargo build --release -p haven-relay --manifest-path core/Cargo.toml; \
    cp core/target/release/haven-relay /haven-relay

FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
# Keep in sync with core/haven-net/src/cfquicktunnel.rs CLOUDFLARED_VERSION.
ARG CLOUDFLARED_VERSION=2026.10.4
ARG HAVEN_RELAY_VERSION=v2.3.0
# Empty = use the digest pinned below for the default version; required for any other version.
ARG HAVEN_RELAY_SHA256=""
ARG HAVEN_RELAY_SOURCE=0
ARG TARGETARCH=""
COPY --from=build /haven-relay /tmp/haven-relay-src
RUN set -eux; \
    apk add --no-cache ca-certificates wget su-exec; \
    addgroup -S -g 10001 haven; \
    adduser -S -D -H -u 10001 -G haven -h /data haven; \
    update-ca-certificates; \
    arch="$TARGETARCH"; \
    if [ -z "$arch" ]; then \
      case "$(uname -m)" in \
        x86_64) arch=amd64 ;; \
        aarch64|arm64) arch=arm64 ;; \
        armv7l|armv6l|armhf) arch=arm ;; \
      esac; \
    fi; \
    # ── haven-relay binary ──────────────────────────────────────────────────
    if [ "$HAVEN_RELAY_SOURCE" = "1" ]; then \
      install -m 0755 /tmp/haven-relay-src /usr/local/bin/haven-relay; \
      rm -f /tmp/haven-relay-src; \
      # A branch build: the entrypoint defaults auto-update OFF so a release can't replace it.
      touch /etc/haven-relay-source-build; \
    else \
      rm -f /tmp/haven-relay-src; \
      case "$arch" in \
        amd64) asset="haven-relay-x86_64-unknown-linux-musl" ;; \
        arm64) asset="haven-relay-aarch64-unknown-linux-musl" ;; \
        arm)   asset="haven-relay-armv7-unknown-linux-musleabihf" ;; \
        *) echo "unsupported arch: '$arch' (uname -m: $(uname -m)) — set --build-arg TARGETARCH=amd64|arm64|arm" >&2; exit 1 ;; \
      esac; \
      want="$HAVEN_RELAY_SHA256"; \
      if [ -z "$want" ] && [ "$HAVEN_RELAY_VERSION" = "v2.3.0" ]; then \
        case "$asset" in \
          haven-relay-x86_64-unknown-linux-musl) want=2a3e7c581bf826614bc1c873a63008bbdb53be1fb5134f8cc7106c32d503202f ;; \
          haven-relay-aarch64-unknown-linux-musl) want=19a76ccd13f16af05807666510602cf02dd32ddea718c5a650b2bd298f934841 ;; \
          haven-relay-armv7-unknown-linux-musleabihf) want=5e02ce3815307187e3867ca8d96f27ec1dde80b20f0d046cd1b4b2daf97eb73a ;; \
        esac; \
      fi; \
      if [ -z "$want" ]; then \
        echo "HAVEN_RELAY_VERSION=$HAVEN_RELAY_VERSION needs --build-arg HAVEN_RELAY_SHA256=<sha256 of $asset>" >&2; exit 1; \
      fi; \
      url="https://github.com/blaineam/haven/releases/download/$HAVEN_RELAY_VERSION/$asset"; \
      wget -O /usr/local/bin/haven-relay "$url"; \
      echo "$want  /usr/local/bin/haven-relay" | sha256sum -c -; \
      chmod 0755 /usr/local/bin/haven-relay; \
    fi; \
    /usr/local/bin/haven-relay version; \
    # ── cloudflared (official CF release; Apache-2.0) ───────────────────────
    # Placed next to haven-relay so ensure_cloudflared finds it via PATH / exe dir
    # without a runtime download (Alpine has no curl after we strip the build tools).
    # SHA-256 pins for CLOUDFLARED_VERSION (keep in step with CLOUDFLARED_SHA256 in cfquicktunnel.rs).
    case "$arch" in \
      amd64) cf_asset="cloudflared-linux-amd64"; cf_sha=ae5e8add7884b0531d66bbca4570d1de491ff6da51e4ebe7eb160cdf241d9e42 ;; \
      arm64) cf_asset="cloudflared-linux-arm64"; cf_sha=2b7203b4fb0ba28a0c1e12f8855ce2c25f76d266a8d5edafac5540b6812acff6 ;; \
      arm)   cf_asset="cloudflared-linux-arm"; cf_sha=f29b44e97ec18dd2971dfdd9bad0c6d460aaa78223b91b186219f02135c08d8c ;; \
      *) echo "unsupported arch for cloudflared: $arch" >&2; exit 1 ;; \
    esac; \
    wget -O /usr/local/bin/cloudflared \
      "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/${cf_asset}"; \
    echo "$cf_sha  /usr/local/bin/cloudflared" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/cloudflared; \
    /usr/local/bin/cloudflared version; \
    apk del wget; \
    mkdir -p /data; \
    chown haven:haven /data

COPY entrypoint.sh /entrypoint.sh
# EXPLICIT mode, not `+x`: `chmod +x` only ADDS the exec bit to whatever mode COPY brought in.
# If a NAS share/ACL stripped the read bits from the host file, COPY lands it as 600 and `+x`
# yields 700 — unreadable by anyone but the owner ("can't open … Permission denied"). 0755 is
# unambiguous. Ditto the binary above.
RUN chmod 0755 /entrypoint.sh

# Persisted store (identity + sealed-blob mailbox); HAVEN_RELAY_DIR points the relay at it.
ENV HAVEN_RELAY_DIR=/data
# Self-updates land in the data volume (/data/update/bin), never in the image — see above. Also
# what makes `docker compose exec haven-relay haven-relay update --now` install to the right place.
ENV HAVEN_RELAY_UPDATE_INSTALL=volume
# Ensure bundled cloudflared is found even if PATH is minimal.
ENV PATH="/usr/local/bin:${PATH}"
VOLUME ["/data"]
# Media HTTP, iroh DERP (TCP), circle TURN (UDP). Path proxy may use 8675 when fabric is on.
EXPOSE 8674 8675 3340 3478/udp
# The entrypoint starts as root only to hand /data to the unprivileged `haven` user (uid 10001),
# then runs the relay and cloudflared as that user. If /data cannot be made writable for it (some
# NAS shares refuse chown), it says so and keeps running as root rather than not at all. Set
# HAVEN_RELAY_RUN_AS_ROOT=1 to skip the switch entirely.
ENTRYPOINT ["/entrypoint.sh"]
# The running relay self-checks every 30s (HTTP interface answers, iroh endpoint bound, store
# readable) into /data/health.json; this reports it. `docker ps` shows (healthy)/(unhealthy).
HEALTHCHECK --interval=60s --timeout=10s --start-period=120s --retries=3 CMD ["haven-relay", "health"]
