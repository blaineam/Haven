#!/bin/bash
# Xcode Cloud looks for ci_scripts in the same directory as the .xcodeproj — for Haven that's
# apple/. It is ambiguous whether the repo ROOT is also searched (Apple's docs say project dir;
# most examples have project==root so the two coincide and never disambiguate). A root-level run
# failed with "Post-Clone script not found at ci_scripts/ci_post_clone.sh" while the file WAS at
# the root — i.e. that path is project-relative. This shim covers the root location anyway so the
# build can't fail on that guess again. The real script is location-independent (it derives
# everything from CI_PRIMARY_REPOSITORY_PATH).
set -euo pipefail
# Stop at once when this version is already on sale (shared guard, pinned). Goes on if it can't be fetched.
if guard=$(curl -fsSL --max-time 20 https://raw.githubusercontent.com/blaineam/ark/269cfb610acf7041a0ebe5f9124fed78f88bf99e/ci/xcc-version-guard.sh); then
  bash -c "$guard" xcc-version-guard "${CI_PRIMARY_REPOSITORY_PATH:-.}" || exit 1
fi

exec "${CI_PRIMARY_REPOSITORY_PATH:-/Volumes/workspace/repository}/apple/ci_scripts/ci_post_clone.sh" "$@"
