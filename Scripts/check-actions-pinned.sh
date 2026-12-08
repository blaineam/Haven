#!/usr/bin/env bash
# Guard for the GitHub Actions supply chain: see Scripts/check-actions-pinned.rb for the rules.
# (It parses the workflows instead of grepping them, so layout tricks cannot get past it.)
# Usage: Scripts/check-actions-pinned.sh [repo-root]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
command -v ruby >/dev/null 2>&1 || { echo "check-actions-pinned: ruby is required" >&2; exit 1; }
exec ruby "$here/check-actions-pinned.rb" "$@"
