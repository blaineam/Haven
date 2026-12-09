#!/usr/bin/env bash
# Start (or restart) the isolated HavenStub relay host for QA fleets.
# Extracted from qa-linked-device-matrix.sh so every suite shares one bootstrap.
set -euo pipefail
OUT="${1:-/tmp/haven-e2e-stub-out}"; mkdir -p "$OUT"
APP="${HAVEN_STUB_APP:-/tmp/matrix-haven-mac-stub/Build/Products/Debug/HavenStub.app}"

log() { echo "[stub] $*"; }

free_ports() {
  for port in 8674 8675; do
    for pid in $(lsof -nP -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null || true); do
      name=$(ps -p "$pid" -o comm= 2>/dev/null || true)
      # Never kill the user's real Haven by accident unless it squats the QA ports:
      # matrix clients would otherwise hit the wrong host and get REFUSED forever.
      if [[ "$name" == *"HavenStub"* || "$name" == *"cloudflared"* || "$name" == *"Haven"* ]]; then
        log "freeing :$port (pid=$pid name=$name)"; kill "$pid" 2>/dev/null || true
      fi
    done
  done
  for pid in $(pgrep -f 'matrix-haven-mac-stub.*cloudflared' 2>/dev/null || true); do
    kill "$pid" 2>/dev/null || true
  done
  sleep 1
}

[[ -d "$APP" ]] || { echo "error: missing $APP — build HavenStub first (see docs/QA.md)"; exit 1; }
# Match by PATH, not process name: the stub's executable is `Haven` (the bundle directory is
# renamed but the signed payload is left alone — see qa-e2e-build-stub.sh), and a bare
# `pkill -x Haven` would take the real app down with it.
pkill -f "HavenStub.app" 2>/dev/null || true
sleep 1
free_ports
mkdir -p /tmp/haven-mac-stub-home/Library/Application\ Support /tmp/haven-mac-stub-tmp
# The stub is SANDBOXED and macOS App Data protection forbids every other process from touching
# its container — no `defaults write`/`rm` into ~/Library/Containers/com.blaineam.kith.qa.stub, ever.
#  * Its QA files + hosted relay store live in the shared dir below (stub-only HAVEN_QA_STUB build +
#    temporary-exception entitlement; apple/HavenApp/QaFiles.swift). The harness creates it.
#  * Its prefs come in as launch ARGUMENTS (NSArgumentDomain): relay host on, and the fixed token
#    every client default expects (RelayHost mints a random one only when the key is empty).
#  * A hermetic run (E2E_STUB_RESET=1, set by the bootstrap's wipe) passes HAVEN_QA_STUB_RESET=1 so
#    the stub wipes its OWN container state before any store reads it.
STUB_QA_DIR="$HOME/Library/Application Support/HavenQA/stub"
mkdir -p "$STUB_QA_DIR"
STUB_RESET_ENV=()
[[ "${E2E_STUB_RESET:-0}" == "1" ]] && STUB_RESET_ENV=(HAVEN_QA_STUB_RESET=1) && log "hermetic launch — stub wipes its own container state"
# `-ApplePersistenceIgnoreState YES`: never let AppKit window restoration decide whether the stub
# gets a window. The account (`AccountStore`, which the `invite_link` op and every UI-owned path
# read) is created by RootView, i.e. only when the main window is. Once ONE run ended with the
# window closed (or was killed windowless), the saved state said "no windows", every later launch
# restored exactly that, and the stub ran headless forever: relay up, dumps answering, but
# `invite_link` silently produced no link — the rc.4 gate's "inviter minted a ticketed invite link"
# RED and the whole newfriend → circle-membership cascade behind it (2026-10-03). The state lives
# in AppKit's restoration store, not the container, so wiping QA state never cleared it.
STUB_ARGS=(-ApplePersistenceIgnoreState YES
  -haven.relay.host.enabled YES
  -haven.relay.httpToken "${HAVEN_STUB_TOKEN:-8e17157a4fd8f6eeef1c3accdd9fc1de}")
nohup env HOME=/tmp/haven-mac-stub-home HAVEN_SKIP_ONBOARDING=1 TMPDIR=/tmp/haven-mac-stub-tmp ${STUB_RESET_ENV[@]+"${STUB_RESET_ENV[@]}"} \
  "$APP/Contents/MacOS/Haven" "${STUB_ARGS[@]}" >"$OUT/stub-stdout.log" 2>&1 &
echo $! >"$OUT/stub.pid"
sleep 6
# Match by PATH, not by process name. The stub's executable is `Haven` — the .app DIRECTORY is
# renamed but the signed payload is left untouched (see qa-e2e-build-stub.sh), because renaming the
# executable invalidates the code seal and every attempt to re-sign it ends in `Killed: 9`. A
# `pgrep -f "HavenStub.app"` therefore never matches, and a `pgrep -x Haven` would match the REAL app.
stub_pid() { pgrep -f "HavenStub.app" 2>/dev/null | head -1; }
if [[ -z "$(stub_pid)" ]]; then
  log "isolated HOME launch failed — trying open(1)"
  open "$APP" --args "${STUB_ARGS[@]}" 2>/dev/null || true
  sleep 5
fi
[[ -n "$(stub_pid)" ]] || { echo "error: HavenStub not running"; tail -40 "$OUT/stub-stdout.log" 2>/dev/null; exit 1; }
# A cold guest boot can hold the stub's main thread in keychain reads for tens of seconds before the
# in-app relay listens; the bound is generous and tunable.
for i in $(seq 1 "${E2E_STUB_RELAY_WAIT_S:-90}"); do
  lsof -nP -iTCP:8674 -sTCP:LISTEN >/dev/null 2>&1 && break
  sleep 1
done
lsof -nP -iTCP:8674 -sTCP:LISTEN >/dev/null 2>&1 || { echo "error: :8674 not listening"; exit 1; }
log "stub up pid=$(stub_pid)"
