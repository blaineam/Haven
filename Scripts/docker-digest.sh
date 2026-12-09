#!/usr/bin/env bash
# Print the pinned reference (image:tag@sha256:...) for Docker Hub images, from a read-only registry
# query (anonymous pull token, HEAD on the manifest). Use it to refresh the digests in
# relay/docker/Dockerfile and relay/docker-compose.yml / install.sh.
#
#   Scripts/docker-digest.sh rclone/rclone:1.76.0 alpine:3.24 rust:1-alpine
set -euo pipefail
[ $# -gt 0 ] || { echo "usage: $0 image:tag ..." >&2; exit 2; }
for ref in "$@"; do
  name="${ref%%:*}"; tag="${ref#*:}"; [ "$tag" != "$ref" ] || tag=latest
  case "$name" in */*) repo="$name" ;; *) repo="library/$name" ;; esac
  token="$(curl -fsS "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')"
  digest="$(curl -fsSI -H "Authorization: Bearer $token" \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/$repo/manifests/$tag" | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:" {print $2}')"
  [ -n "$digest" ] || { echo "no digest for $ref" >&2; exit 1; }
  echo "$ref@$digest"
done
