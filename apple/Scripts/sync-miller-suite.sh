#!/bin/sh
# Refresh the in-repo copy of MillerSuite (Packages/MillerSuite) from a commit of github.com/blaineam/ark.
# The project links the copy by a relative path, so every checkout and Xcode Cloud build the same code.
# Usage: Scripts/sync-miller-suite.sh <ark commit> [path to an ark checkout]
set -eu
REV="${1:?usage: sync-miller-suite.sh <ark commit> [ark checkout]}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ARK="${2:-}"
if [ -z "$ARK" ]; then
  ARK="$(mktemp -d)"; trap 'rm -rf "$ARK"' EXIT
  git clone -q https://github.com/blaineam/ark.git "$ARK"
fi
SHORT="$(git -C "$ARK" rev-parse --short "$REV")"
rm -rf "$ROOT/Packages/MillerSuite"
git -C "$ARK" archive "$REV" MillerSuite/Sources MillerSuite/Package.swift | tar -x -C "$ROOT/Packages"
P="$ROOT/Packages/MillerSuite/Package.swift"
grep -v 'testTarget' "$P" | sed "1a\\
// In-repo copy of MillerSuite from github.com/blaineam/ark at $SHORT (sources only; its tests run in ark).\\
// Refresh with Scripts/sync-miller-suite.sh; do not edit here.
" > "$P.tmp" && mv "$P.tmp" "$P"
echo "MillerSuite synced to ark $SHORT"
