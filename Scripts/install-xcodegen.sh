#!/usr/bin/env bash
# Install a PINNED XcodeGen (release zip from GitHub, SHA-256 checked before anything is unpacked).
# Replaces `brew install xcodegen`, which installs whatever Homebrew serves that day.
#
#   Scripts/install-xcodegen.sh [install-dir]      default: $HOME/.haven-tools/xcodegen-<version>
#
# Prints the bin directory on the last line; in GitHub Actions it is also appended to $GITHUB_PATH.
# To bump: set XCODEGEN_VERSION, then take the digest from
#   gh api repos/yonaskolb/XcodeGen/releases/tags/<version> --jq '.assets[]|select(.name=="xcodegen.zip").digest'
set -euo pipefail

XCODEGEN_VERSION="2.49.0"
XCODEGEN_SHA256="ae5598b33a19ad1e23e775d6648f97375c3529c970905f489358a21055b65e53"

dest="${1:-$HOME/.haven-tools/xcodegen-$XCODEGEN_VERSION}"
bin="$dest/xcodegen/bin"

if [ -x "$bin/xcodegen" ] && [ "$("$bin/xcodegen" --version 2>/dev/null | tr -dc '0-9.')" = "$XCODEGEN_VERSION" ]; then
  echo "xcodegen $XCODEGEN_VERSION already installed" >&2
else
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  curl -fsSL --retry 3 -o "$tmp/xcodegen.zip" \
    "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip"
  got="$(shasum -a 256 "$tmp/xcodegen.zip" | awk '{print $1}')"
  [ "$got" = "$XCODEGEN_SHA256" ] || { echo "xcodegen $XCODEGEN_VERSION: checksum mismatch ($got)" >&2; exit 1; }
  rm -rf "$dest"; mkdir -p "$dest"
  unzip -q "$tmp/xcodegen.zip" -d "$dest"
  [ -x "$bin/xcodegen" ] || { echo "xcodegen binary not found in the archive" >&2; exit 1; }
fi
[ -z "${GITHUB_PATH:-}" ] || echo "$bin" >> "$GITHUB_PATH"
echo "$bin"
