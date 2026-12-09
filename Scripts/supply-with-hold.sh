#!/usr/bin/env bash
# `fastlane supply "$@"` that survives Play refusing to send an edit for review by itself.
#
# After a rejected review or an open policy issue, Play answers the commit with 400 "Changes cannot
# be sent for review automatically. Please set the query parameter changesNotSentForReview to true".
# The first attempt committed NOTHING, so retrying with --changes_not_sent_for_review true is still
# one commit. The edit then sits HELD ("Changes not yet sent for review") until someone presses
# Send in the Console, so this says so loudly: ::warning::, a job-summary line and `held=true` in
# GITHUB_OUTPUT (the workflow turns that into a red step). Never a silent success.
set -uo pipefail
log="$(mktemp)"
# The Play key is read from SUPPLY_JSON_KEY_DATA (environment), never passed on the command line.
# fastlane comes from android/Gemfile.lock (Scripts/install-fastlane.sh).
export BUNDLE_GEMFILE="${BUNDLE_GEMFILE:-$(cd "$(dirname "$0")/.." && pwd)/android/Gemfile}"
bundle exec fastlane supply "$@" 2>&1 | tee "$log"
rc=${PIPESTATUS[0]}
[ "$rc" -eq 0 ] && exit 0
if grep -q 'changesNotSentForReview\|changes_not_sent_for_review' "$log" && grep -qi 'cannot be sent for review automatically' "$log"; then
  echo "::warning title=Play will not auto-send this edit::The last review was rejected or a policy issue is open; committing the edit HELD."
  args=()
  skip=0
  for a in "$@"; do
    if [ "$skip" = 1 ]; then skip=0; continue; fi
    if [ "$a" = "--changes_not_sent_for_review" ]; then skip=1; continue; fi
    args+=("$a")
  done
  bundle exec fastlane supply "${args[@]}" --changes_not_sent_for_review true || exit $?
  msg='Edit committed but NOT sent for review - open Play Console > Publishing overview and press "Send changes for review" (resolve the policy issue first if one is open).'
  echo "::warning title=Play review not started::$msg"
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "- Play: $msg" >> "$GITHUB_STEP_SUMMARY"
  [ -n "${GITHUB_OUTPUT:-}" ] && echo "held=true" >> "$GITHUB_OUTPUT"
  exit 0
fi
exit "$rc"
