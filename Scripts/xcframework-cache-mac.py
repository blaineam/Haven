#!/usr/bin/env python3
"""The mark on a cached HavenFFI.xcframework, so a build restores only what a build of ours stored.

  python3 -I Scripts/xcframework-cache-mac.py <tarball> <cache tag>              prints the mark
  python3 -I Scripts/xcframework-cache-mac.py <tarball> <cache tag> <the mark>   exit 0 when it is the right one

The cache lives in GitHub Releases, where more than Xcode Cloud can write. The mark is an HMAC over
the cache tag and the file, under a key derived from GITHUB_TOKEN as Xcode Cloud holds it: a file from
anywhere else has no valid one, and the build then compiles the core itself. A new token makes the old
entries unusable in the same way, and the next build stores a fresh one.
"""
import hashlib
import hmac
import os
import sys


def mark(token: str, tag: str, path: str) -> str:
    key = hmac.new(token.encode(), b"haven/xcframework-cache/v1", hashlib.sha256).digest()
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            digest.update(block)
    return hmac.new(key, tag.encode() + b"\0" + digest.digest(), hashlib.sha256).hexdigest()


def main() -> int:
    token = os.environ.get("GITHUB_TOKEN", "")
    if len(sys.argv) not in (3, 4) or not token or not sys.argv[2]:
        print("usage: GITHUB_TOKEN=... xcframework-cache-mac.py <tarball> <cache tag> [mark]", file=sys.stderr)
        return 2
    want = mark(token, sys.argv[2], sys.argv[1])
    if len(sys.argv) == 3:
        print(want)
        return 0
    return 0 if hmac.compare_digest(want.encode(), sys.argv[3].encode()) else 1


if __name__ == "__main__":
    sys.exit(main())
