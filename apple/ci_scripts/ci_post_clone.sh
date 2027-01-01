#!/bin/bash
# Xcode Cloud post-clone. Runs after the clone, BEFORE dependency resolution and xcodebuild.
#
# Releases: the workflow starts only for a push to main that changes apple/, core/ or ci_scripts/.
# If every such commit since the last build was `[ci skip]` and the release's own commits touch only
# notes, no build exists for the tag, and asking the API to start one has answered 500 (2.2.4).
# Then push a real change under one of those folders and run apple-store.yml for that commit.
#
# Why this file has to exist at all: three build inputs are deliberately gitignored, so a fresh
# clone cannot build without regenerating them —
#   apple/*.xcodeproj    (.gitignore:14) — XcodeGen's output; committing it re-invites the
#                                          duplicate-project mess ("Haven 2.xcodeproj" …)
#   apple/Generated/     (.gitignore:13) — UniFFI's Swift bindings
#   *.xcframework        (.gitignore:25) — HavenFFI.xcframework, the compiled Rust core
# Without this script Xcode Cloud fails at "Resolve package dependencies" with
# "'…/apple/Haven.xcodeproj' does not exist". Fixing only the project would just move the
# failure down to the missing bindings, then the missing xcframework.
#
# Why it caches: the xcframework is a full Rust core compile across every Apple arch. Xcode Cloud
# bills compute minutes, so rebuilding it per run burns the free monthly allowance on bytes that
# are identical whenever core/ hasn't changed. Same approach as Enter Space's ci_post_clone.sh:
# key a GitHub Release off the source, restore on hit, build+publish on miss.
#
# Set GITHUB_TOKEN (repo scope) as a secret env var on the Xcode Cloud workflow to enable the
# cache. WITHOUT it this still works — it just builds every time.
#
# An entry is restored only when its name carries the mark this workflow gave it (an HMAC under a key
# derived from that token: Scripts/xcframework-cache-mac.py). Anything else is passed over and the
# core is built from source.

set -euo pipefail

# Stop at once when this version is already on sale (shared guard, pinned). Goes on if it can't be fetched.
if guard=$(curl -fsSL --max-time 20 https://raw.githubusercontent.com/blaineam/ark/269cfb610acf7041a0ebe5f9124fed78f88bf99e/ci/xcc-version-guard.sh); then
  bash -c "$guard" xcc-version-guard "${CI_PRIMARY_REPOSITORY_PATH:-.}" || exit 1
fi

# ---- docs-only guard ------------------------------------------------------
# Mirrors the workflow's Files-and-Folders start condition in App Store Connect
# (that filter is the real gate; this is belt-and-braces for what it misses).
# If EVERY file changed in this commit is docs / screenshots / store metadata,
# there is nothing to build.
#
# NOTE: exiting non-zero is the ONLY way to stop an Xcode Cloud run early. A run
# that ends with the banner below is a DELIBERATE SKIP, not a broken build.
__REPO="${CI_PRIMARY_REPOSITORY_PATH:-$(pwd)}"
if ( cd "$__REPO" && git rev-parse HEAD~1 >/dev/null 2>&1 ); then
    __CHANGED="$(cd "$__REPO" && git diff --name-only HEAD~1 HEAD || true)"
    __RELEVANT="$(printf '%s\n' "$__CHANGED" | grep -vE '(^|/)(docs|screenshots|appstore|AppStore|Documentation|\.claude)/|\.(md|monkr)$|(^|/)(\.local-ci\.conf|\.local-screenshots\.conf|knox\.config\.mjs|soren\.config\.mjs|changelog\.txt|build\.log)$' || true)"
    if [ -n "$__CHANGED" ] && [ -z "$__RELEVANT" ]; then
        echo "=============================================================="
        echo "  BUILD SKIPPED — this is NOT a failure."
        echo "  Every file in this commit is docs/screenshots/metadata:"
        printf '%s\n' "$__CHANGED" | sed 's/^/    /'
        echo "  Nothing here affects the app binary, so the run stops now"
        echo "  instead of burning compute minutes and uploading a build."
        echo "=============================================================="
        exit 1
    fi
fi
# ---- end docs-only guard --------------------------------------------------

echo "=== Haven ci_post_clone: start ==="

REPO_DIR="${CI_PRIMARY_REPOSITORY_PATH:-/Volumes/workspace/repository}"
APPLE_DIR="$REPO_DIR/apple"
CACHE_REPO="blaineam/haven"
XCFW="$APPLE_DIR/HavenFFI.xcframework"

export HOMEBREW_NO_AUTO_UPDATE=1
export HOMEBREW_NO_INSTALL_CLEANUP=1

# ---------------------------------------------------------------------------
# Cache key: what the xcframework's CONTENT actually depends on.
# core/ is the Rust source; the build script decides targets/flags. Nothing else can change the
# binary, so anything else changing must NOT invalidate the cache.
# `git rev-parse HEAD:core` is the tree hash — it moves only when core/ moves, unlike the commit
# SHA which changes on every unrelated push.
# ---------------------------------------------------------------------------
# Fail SOFT: a cache key we can't compute must degrade to "build it", never kill the build.
# `set -e` would otherwise abort the whole script on a git hiccup (no .git, shallow clone oddity,
# git missing) — turning a cache miss into a red build. Caught by running this against a
# non-git working copy, where `rev-parse` failed and took the script down with it.
CORE_TREE=$(git -C "$REPO_DIR" rev-parse HEAD:core 2>/dev/null || true)
if [ -z "$CORE_TREE" ]; then
  # No git tree hash available — hash the core sources directly. Same property (changes iff core
  # changes), just slower. `find | sort` keeps it stable across filesystems.
  CORE_TREE=$(find "$REPO_DIR/core" -type f \( -name '*.rs' -o -name 'Cargo.toml' -o -name 'Cargo.lock' -o -name '*.udl' \) \
    2>/dev/null | sort | xargs shasum 2>/dev/null | shasum | awk '{print $1}' || echo "")
  [ -n "$CORE_TREE" ] && echo "note: no git tree hash — keyed on hashed core/ sources instead"
fi
BUILD_HASH=$(shasum "$APPLE_DIR/build-rust-xcframework.sh" 2>/dev/null | awk '{print $1}' | cut -c1-8 || echo "")

if [ -n "$CORE_TREE" ] && [ -n "$BUILD_HASH" ]; then
  CACHE_TAG="xcfw-${CORE_TREE}-${BUILD_HASH}"
  echo "Cache key: $CACHE_TAG (core@${CORE_TREE:0:8}, script@${BUILD_HASH})"
else
  CACHE_TAG=""
  echo "⚠️  could not compute a cache key — building without cache (not fatal)"
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/haven-cache.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
TARBALL="$TMP/havenffi.tar.gz"
CACHE_HIT=0

# ---------------------------------------------------------------------------
# 1. Restore
# ---------------------------------------------------------------------------
if [ -n "${GITHUB_TOKEN:-}" ] && [ -n "$CACHE_TAG" ]; then
  echo "--- checking cache ($CACHE_TAG) ---"
  RELEASE_JSON=$(curl -fsL \
    -H "Authorization: Bearer $GITHUB_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$CACHE_REPO/releases/tags/$CACHE_TAG" 2>/dev/null || echo "")

  if [ -n "$RELEASE_JSON" ]; then
    # The API asset URL + Accept: application/octet-stream — NOT browser_download_url, which
    # 404s for a private repo under Bearer auth. "url" precedes "name" in each asset block.
    # One line per entry: "<mark> <url>".
    ASSETS=$(echo "$RELEASE_JSON" | awk '
      /"url": "https:\/\/api\.github\.com\/repos\/[^"]*\/releases\/assets\/[0-9]*"/ {
        match($0, /https:\/\/api\.github\.com[^"]*/); url = substr($0, RSTART, RLENGTH)
      }
      /"name": "havenffi\.[0-9a-f]+\.tar\.gz"/ {
        match($0, /havenffi\.[0-9a-f]+/); print substr($0, RSTART + 9, RLENGTH - 9), url
      }' | head -3)

    while read -r MARK ASSET_URL; do
      [ -n "$ASSET_URL" ] || continue
      echo "✅ cache hit — downloading"
      curl -fL -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/octet-stream" \
        "$ASSET_URL" -o "$TARBALL" || continue
      if ! python3 -I "$REPO_DIR/Scripts/xcframework-cache-mac.py" "$TARBALL" "$CACHE_TAG" "$MARK"; then
        echo "⚠️  the entry does not carry this workflow's mark — not used"
        rm -f "$TARBALL"
        continue
      fi
      # Tarred from apple/, so it restores HavenFFI.xcframework AND Generated/ together — the
      # bindings and the binary are one unit; a mismatched pair would fail to link, confusingly.
      tar -xzf "$TARBALL" -C "$APPLE_DIR"
      CACHE_HIT=1
      echo "✅ restored from cache"
      break
    done <<< "$ASSETS"
    [ "$CACHE_HIT" -eq 1 ] || echo "no usable entry in the cache release — rebuilding"
  else
    echo "no cache entry — building"
  fi
else
  echo "⚠️  no GITHUB_TOKEN — cache disabled, building every run"
fi

# ---------------------------------------------------------------------------
# 2. Build on miss
# ---------------------------------------------------------------------------
if [ "$CACHE_HIT" -eq 0 ]; then
  echo "--- building HavenFFI.xcframework (Rust) ---"
  if ! command -v rustup >/dev/null 2>&1; then
    echo "installing rustup..."
    # Retry: the runner's egress is flaky and a single reset kills the whole build under
    # `set -e` — build 24 died on exactly this, 5s in, with
    #   curl: (35) Recv failure: Connection reset by peer
    # Nothing was wrong with the toolchain or the script; the connection just dropped.
    # --retry alone doesn't cover it (curl won't retry a mid-transfer reset without
    # --retry-all-errors), and the download is piped straight to sh, so a truncated body
    # would otherwise be handed to the shell as a "script".
    rustup_ok=0
    for attempt in 1 2 3; do
      if curl --proto '=https' --tlsv1.2 -sSf --retry 3 --retry-all-errors --retry-delay 5 \
           --connect-timeout 20 --max-time 180 https://sh.rustup.rs -o /tmp/rustup-init.sh; then
        sh /tmp/rustup-init.sh -y --default-toolchain stable && { rustup_ok=1; break; }
      fi
      echo "rustup install attempt $attempt failed; retrying in 10s..."
      sleep 10
    done
    [ "$rustup_ok" -eq 1 ] || { echo "rustup install FAILED after 3 attempts ❌"; exit 1; }
  fi
  export PATH="$HOME/.cargo/bin:$PATH"
  # build-rust-xcframework.sh adds the Apple targets itself and drives cargo via $CARGO, so it
  # doesn't depend on the runner's default toolchain.
  bash "$APPLE_DIR/build-rust-xcframework.sh"

  # Publishing the cache is a PURE OPTIMISATION — the xcframework is already built and on disk by
  # this point. Nothing in here may fail the build. It lives in a function called with `|| true`
  # because `set -euo pipefail` makes that easy to get wrong: a `grep -o` that simply finds no
  # match exits 1, pipefail propagates it, and `set -e` then kills the whole script — throwing
  # away a successful 9-minute build over a missed cache upload. That is exactly what happened.
  publish_cache() {
    set +e            # local to this function; the rest of the script keeps strict mode
    echo "--- publishing cache ($CACHE_TAG) ---"
    local create upload_base http mark
    create=$(curl -sS -X POST \
      -H "Authorization: Bearer $GITHUB_TOKEN" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/$CACHE_REPO/releases" \
      -d "{\"tag_name\":\"$CACHE_TAG\",\"name\":\"$CACHE_TAG\",\"body\":\"Cached HavenFFI.xcframework + Swift bindings for core@${CORE_TREE:0:8}. Build artifact — safe to delete.\",\"draft\":false,\"prerelease\":true}" 2>/dev/null)
    upload_base=$(printf '%s' "$create" | grep -o '"upload_url":[[:space:]]*"https://[^{]*' | grep -o 'https://[^"]*' | head -1)

    # A release for this tag may already exist (a concurrent or retried run) — reuse it.
    if [ -z "$upload_base" ]; then
      create=$(curl -sS -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/$CACHE_REPO/releases/tags/$CACHE_TAG" 2>/dev/null)
      upload_base=$(printf '%s' "$create" | grep -o '"upload_url":[[:space:]]*"https://[^{]*' | grep -o 'https://[^"]*' | head -1)
    fi

    if [ -z "$upload_base" ]; then
      echo "⚠️  no upload URL — cache not published (non-fatal)"
      return 0
    fi
    tar -czf "$TARBALL" -C "$APPLE_DIR" HavenFFI.xcframework Generated 2>/dev/null || {
      echo "⚠️  tar failed — cache not published (non-fatal)"; return 0; }
    mark=$(python3 -I "$REPO_DIR/Scripts/xcframework-cache-mac.py" "$TARBALL" "$CACHE_TAG") || {
      echo "⚠️  could not mark the entry — cache not published (non-fatal)"; return 0; }
    http=$(curl -sS -o /dev/null -w '%{http_code}' -X POST \
      -H "Authorization: Bearer $GITHUB_TOKEN" \
      -H "Content-Type: application/gzip" \
      --data-binary @"$TARBALL" \
      "${upload_base}?name=havenffi.${mark}.tar.gz" 2>/dev/null)
    case "$http" in
      2*) echo "✅ cache published (HTTP $http) — later runs restore instead of rebuilding" ;;
      *)  echo "⚠️  cache upload returned HTTP $http — not published (non-fatal)" ;;
    esac
    return 0
  }

  if [ -n "${GITHUB_TOKEN:-}" ] && [ -n "$CACHE_TAG" ] && [ -d "$XCFW" ]; then
    publish_cache || true
  fi
fi

# ---------------------------------------------------------------------------
# 2b. Miller Suite registry. HavenApp/Suite/MillerSuiteRegistry.json is git-ignored (private: it lists the owner's other apps),
#     and XcodeGen bundles it only when it exists, so it must be written BEFORE `xcodegen generate`. Xcode Cloud takes it from the
#     secret environment variable MILLER_SUITE_REGISTRY_B64 (base64 of the file). Without the secret the build still succeeds and
#     Haven's own Plus works, but a Suite / Ultimate / Ultimate Lifetime holder is NOT recognised: such a build must not be submitted.
# ---------------------------------------------------------------------------
SUITE_REGISTRY="$APPLE_DIR/HavenApp/Suite/MillerSuiteRegistry.json"
if [ -n "${MILLER_SUITE_REGISTRY_B64:-}" ]; then
  printf '%s' "$MILLER_SUITE_REGISTRY_B64" | base64 -D > "$SUITE_REGISTRY"
  plutil -convert json -o /dev/null "$SUITE_REGISTRY" || { echo "❌ MILLER_SUITE_REGISTRY_B64 does not decode to JSON"; exit 1; }
  echo "  Miller Suite registry provided from the environment ✅"
elif [ ! -f "$SUITE_REGISTRY" ]; then
  echo "⚠️  MILLER_SUITE_REGISTRY_B64 is not set: this build recognises NO Miller Suite purchase. Do NOT submit it."
fi

# ---------------------------------------------------------------------------
# 3. Generate the Xcode project — MUST come after the xcframework exists, since project.yml
#    references it as a target dependency.
# ---------------------------------------------------------------------------
echo "--- xcodegen ---"
# Pinned release (checksum-verified), not whatever Homebrew serves today.
XCODEGEN_BIN="$("$REPO_DIR/Scripts/install-xcodegen.sh" | tail -1)"
export PATH="$XCODEGEN_BIN:$PATH"
cd "$APPLE_DIR"
xcodegen generate

# ---------------------------------------------------------------------------
# 4. Package.resolved — Xcode Cloud disables automatic dependency resolution and demands a
#    committed resolved file at:
#      apple/Haven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
#    …which lives INSIDE the gitignored .xcodeproj, so it can never be committed there — git
#    cannot un-ignore a file inside an ignored directory. (The build error's advice, "check that
#    Package.resolved is committed", is impossible as written for a generated project.)
#    So the pinned versions are committed at apple/Package.resolved and copied into the freshly
#    generated project here. Update that file whenever an SPM dependency changes:
#      cp apple/Haven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved apple/Package.resolved
# ---------------------------------------------------------------------------
SPM_DIR="$APPLE_DIR/Haven.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
if [ -f "$APPLE_DIR/Package.resolved" ]; then
  mkdir -p "$SPM_DIR"
  cp "$APPLE_DIR/Package.resolved" "$SPM_DIR/Package.resolved"
  echo "  Package.resolved → $(basename "$SPM_DIR")/ ✅"
else
  echo "⚠️  apple/Package.resolved missing — Xcode Cloud will fail to resolve packages"
fi

# ---------------------------------------------------------------------------
# 5. cloudflared helper for HavenMac (Contents/Helpers/)
#    Fetched here so the post-build "Embed and sign cloudflared" phase has a binary
#    to copy + codesign with EXPANDED_CODE_SIGN_IDENTITY (Xcode Cloud automatic
#    signing — no manual cert). iOS never ships it.
# ---------------------------------------------------------------------------
echo "--- cloudflared helper (HavenMac) ---"
HELPERS_DIR="$APPLE_DIR/Helpers"
mkdir -p "$HELPERS_DIR"
# ALWAYS re-fetch (force): a CLOUDFLARED_VERSION bump must never reuse a stale binary.
# Signing is automatic later — HavenMac post-build codesigns with EXPANDED_CODE_SIGN_IDENTITY.
# You never hand-sign after a version update.
# Retried here too, on top of the per-download retries inside the script: this one file is the
# difference between a green run and a macOS archive that fails at the embed phase with a message
# that names the missing FILE rather than the failed DOWNLOAD (Xcode Cloud #407).
cfd_ok=0
for attempt in 1 2 3; do
  if bash "$REPO_DIR/tools/fetch-cloudflared.sh" --apple-helpers --force; then cfd_ok=1; break; fi
  echo "⚠️  fetch-cloudflared --apple-helpers failed (attempt $attempt)"
  sleep $((attempt * 10))
done
[ "$cfd_ok" = 1 ] || echo "❌ fetch-cloudflared --apple-helpers failed after 3 attempts"
if [ -x "$HELPERS_DIR/cloudflared" ]; then
  xattr -d com.apple.quarantine "$HELPERS_DIR/cloudflared" 2>/dev/null || true
  echo "  Helpers/cloudflared ✅ ($(du -h "$HELPERS_DIR/cloudflared" | awk '{print $1}')) — unsigned download; post-build will codesign"
else
  echo "  ⚠️  Helpers/cloudflared MISSING — HavenMac Release archive will fail the embed script"
fi

echo "=== ci_post_clone: done ==="
ls -d "$XCFW" >/dev/null 2>&1 && echo "  HavenFFI.xcframework ✅" || { echo "  HavenFFI.xcframework MISSING ❌"; exit 1; }
ls -d "$APPLE_DIR/Generated" >/dev/null 2>&1 && echo "  Generated/ ✅" || { echo "  Generated/ MISSING ❌"; exit 1; }
ls -d "$APPLE_DIR/Haven.xcodeproj" >/dev/null 2>&1 && echo "  Haven.xcodeproj ✅" || { echo "  Haven.xcodeproj MISSING ❌"; exit 1; }
# NOT "optional": the iOS archive doesn't need it, the macOS one cannot finish without it. Say so
# here, where the cause is, instead of leaving the reader to connect this to a later embed failure.
[ -x "$HELPERS_DIR/cloudflared" ] && echo "  Helpers/cloudflared ✅" \
  || echo "  ❌ Helpers/cloudflared MISSING — the macOS archive WILL fail at 'Embed and sign cloudflared' (iOS is unaffected)"

# ---------------------------------------------------------------------------
# 6. The web client for HavenMac's relay (Contents/Resources/web-client) — OPT-IN.
#    A Mac that hosts a relay can offer Haven in a browser (Settings ▸ Relays ▸ Web access) only if
#    the app carries the web client; `Scripts/embed-web-client.sh` copies web-client/dist when it
#    exists and the app simply has no such switch when it does not. Building it here costs several
#    Xcode Cloud minutes (a second Rust target, Homebrew llvm, wasm-bindgen-cli), so it runs only
#    when the workflow sets HAVEN_BUILD_WEB_CLIENT=1, only for the Mac app, and NEVER fails the
#    build: every step below is allowed to fail and the archive goes on without it.
# ---------------------------------------------------------------------------
if [ "${HAVEN_BUILD_WEB_CLIENT:-0}" = "1" ] && [ "${CI_PRODUCT_PLATFORM:-}" = "macOS" ]; then
  echo "--- web client (HavenMac) ---"
  (
    set -e
    export PATH="$HOME/.cargo/bin:$PATH"
    command -v rustup >/dev/null 2>&1 || { echo "  rustup not installed on this run (xcframework came from cache)"; exit 1; }
    rustup target add wasm32-unknown-unknown >/dev/null
    # ring's C needs a clang that can target wasm32; Apple's cannot.
    # floating-ok: Homebrew has no version pin; opt-in web client (HAVEN_BUILD_WEB_CLIENT), see the owner notes
    [ -x "$(brew --prefix llvm 2>/dev/null)/bin/clang" ] || brew install llvm
    WANT=$(awk '/^name = "wasm-bindgen"$/ { getline; gsub(/version = |"/, ""); print; exit }' "$REPO_DIR/core/Cargo.lock")
    [ "$(wasm-bindgen --version 2>/dev/null | awk '{print $2}')" = "$WANT" ] \
      || cargo install wasm-bindgen-cli --version "$WANT" --locked
    sh "$REPO_DIR/web-client/build.sh"
  ) && echo "  web-client/dist ✅ — HavenMac will embed it" \
    || { echo "  ⚠️  web client not built — HavenMac ships without the Web access switch"; rm -rf "$REPO_DIR/web-client/dist"; }
fi
