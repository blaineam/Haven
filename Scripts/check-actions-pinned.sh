#!/usr/bin/env bash
# Guard for the GitHub Actions supply chain. Fails when:
#   - a `uses:` in a workflow or composite action points at a tag or branch instead of a full
#     40-character commit SHA (local `./` actions and reusable workflows are exempt), or
#   - a workflow has no top-level `permissions:` block (the token would get the repo default), or
#   - a workflow uses the `pull_request_target` trigger.
# Usage: Scripts/check-actions-pinned.sh [repo-root]
set -euo pipefail

root="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
cd "$root"

fail=0
shopt -s nullglob
files=(.github/workflows/*.yml .github/workflows/*.yaml .github/actions/*/action.yml .github/actions/*/action.yaml)
if [ ${#files[@]} -eq 0 ]; then
  echo "check-actions-pinned: no workflow files found under $root/.github" >&2
  exit 1
fi

for f in "${files[@]}"; do
  # Every `uses:` value, with its line number. Strips quotes and trailing comments.
  while IFS= read -r hit; do
    line="${hit%%:*}"
    ref="$(printf '%s' "${hit#*:}" | sed -E 's/^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*//; s/[[:space:]]+#.*$//; s/^["'\'']//; s/["'\'']$//; s/[[:space:]]+$//')"
    case "$ref" in
      ./*) continue ;;   # local action or reusable workflow in this repo
      docker://*@sha256:*) continue ;;
    esac
    if ! printf '%s' "$ref" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40}$'; then
      echo "$f:$line: not pinned to a full commit SHA: $ref" >&2
      fail=1
    fi
  done < <(grep -nE '^[[:space:]]*(-[[:space:]]+)?uses:' "$f" || true)

  case "$f" in
    .github/workflows/*)
      if ! grep -qE '^permissions:' "$f"; then
        echo "$f: no top-level permissions: block" >&2
        fail=1
      fi
      if grep -vE '^[[:space:]]*#' "$f" | grep -qE '(^|[^A-Za-z0-9_])pull_request_target([^A-Za-z0-9_]|$)'; then
        echo "$f: uses pull_request_target" >&2
        fail=1
      fi
      ;;
  esac
done

if [ "$fail" -ne 0 ]; then
  echo "check-actions-pinned: FAILED" >&2
  exit 1
fi
echo "check-actions-pinned: ${#files[@]} files OK"
