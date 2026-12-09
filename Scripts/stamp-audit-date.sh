#!/usr/bin/env bash
# Stamp the date of the FINAL security audit into the one source (web/data/claims.json) and every
# baked English copy of it. Run at release time:  Scripts/stamp-audit-date.sh 2026-12-20
# The release gate (node Scripts/check-claims.mjs --release) refuses an empty or >90-day-old date.
set -euo pipefail
[[ "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || { echo "usage: $0 YYYY-MM-DD" >&2; exit 2; }
cd "$(dirname "$0")/.."
node Scripts/check-claims.mjs --stamp "$1"
node Scripts/check-claims.mjs
