#!/usr/bin/env bash
# Regenerate android/gradle/verification-metadata.xml (SHA-256 of every dependency and plugin
# artifact Gradle resolves). Run this after ANY dependency, plugin or Gradle-version bump, review the
# diff (each changed hash should be a version you meant to change), and commit it with the bump:
#
#     Scripts/android-refresh-verification.sh
#
# Normal builds (local and CI) enforce the file: an artifact whose hash is missing or different fails
# the build ("Dependency verification failed"), so a tampered or swapped download cannot slip in.
# Needs network (it downloads whatever is not cached). Wrap with `buildq --gradle --` on a shared Mac.
set -euo pipefail
cd "$(dirname "$0")/../android"

# Start from scratch so artifacts we no longer use drop out of the file.
rm -f gradle/verification-metadata.xml

# Every task CI, the QA suites and the local scripts run, so all their configurations resolve.
./gradlew --console=plain --no-configuration-cache --write-verification-metadata sha256 \
  assembleDebug assembleRelease assembleMinified bundleRelease \
  assembleDebugAndroidTest testDebugUnitTest createDebugUnitTestCoverageReport
# The R8 smoke build points instrumented tests at the minified type (Scripts/android-minified-smoke.mjs).
./gradlew --console=plain --no-configuration-cache --write-verification-metadata sha256 \
  -PhavenTestBuildType=minified assembleMinifiedAndroidTest

echo "verification-metadata.xml regenerated; review with: git diff --stat android/gradle/verification-metadata.xml"
