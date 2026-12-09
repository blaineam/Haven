#!/usr/bin/env bash
# Install fastlane in CI exactly as android/Gemfile.lock records it: every gem pinned, every gem's
# SHA-256 checked, nothing resolved at run time. (`gem install fastlane -v X` pins only the top gem and
# lets its ~100 dependencies float, in jobs that hold the Play service account.)
#
# Afterwards call `BUNDLE_GEMFILE=android/Gemfile bundle exec fastlane ...` (later steps also get
# BUNDLE_GEMFILE through $GITHUB_ENV).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
lock="$root/android/Gemfile.lock"
BUNDLER=4.1.0   # keep equal to "BUNDLED WITH" in the lockfile (checked below)

[ "$(awk '/^BUNDLED WITH/{getline; gsub(/ /,""); print}' "$lock")" = "$BUNDLER" ] \
  || { echo "::error::android/Gemfile.lock was bundled with a different Bundler than $BUNDLER; update Scripts/install-fastlane.sh" >&2; exit 1; }
grep -q '^CHECKSUMS$' "$lock" \
  || { echo "::error::android/Gemfile.lock has no CHECKSUMS section; regenerate with: bundle lock --add-checksums" >&2; exit 1; }

if ! gem list -i bundler -v "$BUNDLER" >/dev/null 2>&1; then
  if [ -w "$(gem env gemdir)" ]; then gem install bundler -v 4.1.0 --no-document   # floating-ok: pinned; the literal must match $BUNDLER above
  else sudo gem install bundler -v 4.1.0 --no-document; fi                        # floating-ok: pinned; the literal must match $BUNDLER above
fi

export BUNDLE_GEMFILE="$root/android/Gemfile"
# Written to android/.bundle/config (untracked) so every later `bundle exec` in this job, in this step or
# a later one, finds the same locked, frozen install with no further environment.
bundle "_${BUNDLER}_" config set --local path "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fastlane-bundle"
bundle "_${BUNDLER}_" config set --local frozen true     # refuse to change the lockfile
bundle "_${BUNDLER}_" install --jobs 4
if [ -n "${GITHUB_ENV:-}" ]; then echo "BUNDLE_GEMFILE=$BUNDLE_GEMFILE" >> "$GITHUB_ENV"; fi
