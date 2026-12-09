#!/usr/bin/env sh
# Haven relay — one-command setup to be your circle's always-on mailbox.
#
# THE EASY WAY (default): install the `haven-relay` static binary and run it. It links to
# your circle and serves BOTH roles — live connection relay AND the sealed-media mailbox —
# straight off THIS machine's local disk, over Haven Net (iroh). No cloud, no S3, no ports,
# no domain, no config. Every blob it stores is end-to-end sealed to your circle, so the
# relay can never read anything.
#
#   curl -fsSL https://wemiller.com/apps/haven/relay/install.sh | sh
#   # then:
#   haven-relay run --link "haven-relay://circle#...."   # paste the link the app shows you
#   haven-relay run                                       # restart later: reuses the saved link
#
# THE CLASSIC WAY (--bucket): self-host a plain S3 bucket with `rclone serve s3` and point
# Haven at it (needs a public IP / port-forward / VPS). Prefer a managed bucket (R2/B2/S3)?
# You don't need this script — see README.md.
#
# Usage:
#   sh install.sh                       # install the haven-relay binary (recommended)
#   sh install.sh --bucket [--native]   # classic rclone-serve-s3 bucket instead
#   sh install.sh --bucket --port 8333 --dir ~/haven-bridge
set -eu

MODE=relay        # relay | bucket
BUCKET_MODE=docker
PORT=8333
DATADIR="${HAVEN_BRIDGE_DIR:-$HOME/haven-bridge}"
BUCKET=haven
PREFIX="${PREFIX:-$HOME/.local/bin}"
REPO="${HAVEN_RELAY_REPO:-blaineam/haven}"   # GitHub releases host the prebuilt binaries
RELAY_DATA="${HAVEN_RELAY_DATA:-}"   # custom storage path for the relay (identity + sealed-blob store)
WANT_SERVICE=1                       # auto-set up start-on-restart (platform-detected)

while [ $# -gt 0 ]; do
  case "$1" in
    --bucket) MODE=bucket ;;
    --native) BUCKET_MODE=native ;;
    --port)   PORT="$2"; shift ;;
    --dir)    DATADIR="$2"; shift ;;
    --store|--data) RELAY_DATA="$2"; shift ;;   # custom relay storage path (where sealed blobs live)
    --no-service)   WANT_SERVICE=0 ;;            # skip the auto-start setup
    --prefix) PREFIX="$2"; shift ;;
    *) echo "unknown option: $1"; exit 1 ;;
  esac
  shift
done

# Threaded into every relay command so the storage dir, auto-start, and the link all agree.
DATA_ARG=""
[ -n "$RELAY_DATA" ] && DATA_ARG="--data $RELAY_DATA"

OS="$(uname -s 2>/dev/null || echo unknown)"
ARCH="$(uname -m 2>/dev/null || echo unknown)"

# ─────────────────────────────────────────────────────────────────────────────────────
# Integrity: nothing downloaded here is run before it has been checked.
# ─────────────────────────────────────────────────────────────────────────────────────
# Public keys whose signature a release must carry (the same list the relay itself trusts for its
# self-updates: core/haven-relay/src/update/sig.rs; Scripts/check-relay-installer-keys.sh keeps
# the two equal). One 64-hex Ed25519 key per word.
TRUSTED_KEYS="d8bc33972be5ce11151f40b0ad50edcd967047b91faccbcd64faf9ffb738943d"

fail() { echo "✗ $*" >&2; exit 1; }

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1
  elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$1" | sed 's/^.*= //'
  else fail "no sha256sum, shasum or openssl found: cannot check the download"
  fi
}

# Hex text -> the raw bytes, in plain POSIX sh (no xxd, no perl).
hex2bin() {
  _h="$1"
  while [ -n "$_h" ]; do
    _b="${_h%"${_h#??}"}"; _h="${_h#??}"
    # shellcheck disable=SC2059
    printf "\\$(printf '%03o' "$((0x$_b))")"
  done
}

# Can this machine's openssl check an Ed25519 signature? (Apple's LibreSSL may not.)
openssl_has_ed25519() {
  command -v openssl >/dev/null 2>&1 || return 1
  _t="$(mktemp -d)"
  openssl genpkey -algorithm ED25519 -out "$_t/k.pem" >/dev/null 2>&1 \
    && printf x > "$_t/m" \
    && openssl pkeyutl -sign -inkey "$_t/k.pem" -rawin -in "$_t/m" -out "$_t/s" >/dev/null 2>&1 \
    && openssl pkeyutl -verify -inkey "$_t/k.pem" -rawin -in "$_t/m" -sigfile "$_t/s" >/dev/null 2>&1
  _rc=$?
  rm -rf "$_t"
  return $_rc
}

# verify_release <file> <asset-name> <dir holding SHA256SUMS and <asset>.sig>
# 1. the file's SHA-256 must be the one SHA256SUMS lists for that asset name;
# 2. the .sig must name the same asset and hash, and carry a valid Ed25519 signature by a trusted
#    release key over (version, asset, hash): the message the relay's own updater verifies.
# Fails closed. If the signature cannot be checked here (no Ed25519 in openssl) the checksum still
# must match, and the relay re-verifies every later update itself; say so rather than pretend.
verify_release() {
  _f="$1"; _asset="$2"; _d="$3"
  _got="$(sha256_of "$_f")"
  _want="$(awk -v a="$_asset" '$2 == a || $2 == "*" a { print $1; exit }' "$_d/SHA256SUMS")"
  [ -n "$_want" ] || fail "SHA256SUMS does not list $_asset"
  [ "$_got" = "$_want" ] || fail "checksum mismatch for $_asset (got $_got, release lists $_want). Nothing was installed."

  [ -s "$_d/$_asset.sig" ] || fail "the release has no signature file for $_asset. Nothing was installed."
  [ "$(head -n1 "$_d/$_asset.sig" | tr -d '\r')" = "haven-relay-sig v1" ] || fail "unrecognised signature file"
  _sv="$(awk '$1 == "version" { print $2 }' "$_d/$_asset.sig")"
  _sa="$(awk '$1 == "asset" { print $2 }' "$_d/$_asset.sig")"
  _ss="$(awk '$1 == "sha256" { print $2 }' "$_d/$_asset.sig")"
  _sg="$(awk '$1 == "sig" { print $2 }' "$_d/$_asset.sig")"
  [ "$_sa" = "$_asset" ] || fail "the signature is for $_sa, not $_asset"
  [ "$_ss" = "$_got" ] || fail "the signature is for different bytes than the ones downloaded"
  case "$_sv$_sg" in *[!A-Za-z0-9.+_-]*) fail "malformed signature file" ;; esac
  [ -n "$_sv" ] && [ "${#_sg}" = 128 ] || fail "malformed signature"

  if ! openssl_has_ed25519; then
    echo "  (this machine's openssl cannot check Ed25519 signatures: the checksum matched, and the relay"
    echo "   itself verifies the signature of every later update.)"
    return 0
  fi
  _w="$(mktemp -d)"
  { printf 'haven-relay/release-signature/v1\000%s\000%s\000' "$_sv" "$_asset"; hex2bin "$_got"; } > "$_w/msg"
  hex2bin "$_sg" > "$_w/sig"
  _ok=1
  for _k in $TRUSTED_KEYS; do
    hex2bin "302a300506032b6570032100$_k" > "$_w/key.der"
    if openssl pkeyutl -verify -pubin -inkey "$_w/key.der" -keyform DER -rawin -in "$_w/msg" -sigfile "$_w/sig" >/dev/null 2>&1; then _ok=0; break; fi
  done
  rm -rf "$_w"
  [ "$_ok" = 0 ] || fail "the release signature does not verify against Haven's release key. Nothing was installed."
  echo "✓ Checksum and release signature verified."
}

# ─────────────────────────────────────────────────────────────────────────────────────
# THE EASY WAY — install the haven-relay static binary.
# ─────────────────────────────────────────────────────────────────────────────────────
install_relay() {
  case "$OS-$ARCH" in
    Linux-x86_64)              TARGET="x86_64-unknown-linux-musl" ;;
    Linux-aarch64|Linux-arm64) TARGET="aarch64-unknown-linux-musl" ;;   # 64-bit Raspberry Pi OS / Arm servers
    Linux-armv7l)              TARGET="armv7-unknown-linux-musleabihf" ;; # 32-bit Raspbian, Pi 2/3/4
    Linux-armv6l)              TARGET="arm-unknown-linux-musleabihf" ;;   # Pi Zero / Pi 1
    Darwin-arm64)   TARGET="aarch64-apple-darwin" ;;
    Darwin-x86_64)  TARGET="x86_64-apple-darwin" ;;
    *) echo "✗ No prebuilt haven-relay for $OS-$ARCH."
       echo "  Build from source:  cd core && cargo build --release -p haven-relay"
       exit 1 ;;
  esac

  mkdir -p "$PREFIX"
  ASSET="haven-relay-${TARGET}"
  BASE="https://github.com/${REPO}/releases/latest/download"
  URL="$BASE/$ASSET"
  echo "▸ Downloading haven-relay ($TARGET)…"
  # Download beside the target and RENAME into place, rather than writing over it.
  #
  # This is also the upgrade path: re-running the installer on a box where the relay is already
  # running used to fail, because writing over a RUNNING executable returns ETXTBSY ("text file
  # busy") on Linux — and the error below then blamed a missing release asset, which sent people
  # looking in entirely the wrong place. rename(2) swaps the directory entry instead of touching
  # the running inode, so it succeeds while the old binary keeps serving until it is restarted.
  CHECK_DIR="$(mktemp -d)"
  trap 'rm -rf "$CHECK_DIR"' EXIT
  if curl -fsSL "$URL" -o "$PREFIX/haven-relay.new" \
     && curl -fsSL "$BASE/SHA256SUMS" -o "$CHECK_DIR/SHA256SUMS" \
     && curl -fsSL "$URL.sig" -o "$CHECK_DIR/$ASSET.sig"; then
    # Checked BEFORE it is made executable or moved into place: a failure leaves nothing behind.
    ( verify_release "$PREFIX/haven-relay.new" "$ASSET" "$CHECK_DIR" ) || { rm -f "$PREFIX/haven-relay.new"; exit 1; }
    chmod +x "$PREFIX/haven-relay.new"
    UPGRADE=0
    [ -e "$PREFIX/haven-relay" ] && UPGRADE=1
    mv -f "$PREFIX/haven-relay.new" "$PREFIX/haven-relay"
    if [ "$UPGRADE" = 1 ]; then
      echo "▸ Replaced an existing haven-relay — it keeps running the OLD binary until restarted."
      RESTART_HINT=1
    fi
  else
    rm -f "$PREFIX/haven-relay.new"
    echo "✗ Could not download a prebuilt binary (no release asset, checksum list or signature yet for $TARGET?)."
    echo "  Build from source instead:"
    echo "      git clone https://github.com/${REPO} && cd haven/core"
    echo "      cargo build --release -p haven-relay"
    echo "      cp target/release/haven-relay \"$PREFIX/\""
    exit 1
  fi

  echo
  echo "═══════════════════════════════════════════════════════════════"
  echo "✓ Installed: $PREFIX/haven-relay"
  case ":$PATH:" in
    *":$PREFIX:"*) : ;;
    *) echo "  (add $PREFIX to your PATH, or run it by full path)" ;;
  esac

  BIN="$PREFIX/haven-relay"
  STORE_DESC="${RELAY_DATA:-~/.haven-relay}"

  # Auto-set-up start-on-restart, platform-detected (systemd user unit / launchd agent / Task
  # Scheduler / @reboot cron). The binary picks the right mechanism; we just thread the storage
  # path through so the auto-started service uses the same data dir. It won't START until you've
  # linked a circle (below) — it just registers, then comes up on the next login.
  if [ "$WANT_SERVICE" = 1 ]; then
    echo "▸ Setting up auto-start on restart…"
    # shellcheck disable=SC2086
    "$BIN" service install $DATA_ARG || echo "  (couldn't auto-install the service; see 'haven-relay service install')"
  fi

  echo "═══════════════════════════════════════════════════════════════"
  echo
  echo "Now make it your circle's mailbox in two steps:"
  echo
  echo "  1. In the Haven app:  You → Advanced → Relay → \"Add a relay\""
  echo "     It shows a relay link (haven-relay://circle#...). Copy it."
  echo
  echo "  2. On this machine (one time, to attach + save the link):"
  echo "       haven-relay run --link \"haven-relay://circle#....\" $DATA_ARG"
  echo
  echo "It generates + SAVES its own identity, stores the circle's sealed blobs in"
  echo "  $STORE_DESC/store, and serves them over Haven Net. After that first link it"
  echo "auto-starts on every restart (set up above) — no need to keep a terminal open."
  echo
  echo "  • Restart manually any time:   haven-relay run $DATA_ARG"
  echo "  • Remove the auto-start:       haven-relay service uninstall"
  echo
  echo "Updates are automatic: the relay checks GitHub Releases every ~6h, verifies the"
  echo "release signature, replaces $PREFIX/haven-relay and restarts itself (rolled back if"
  echo "the new version isn't healthy). Opt out: add --auto-update off to the service's run"
  echo "command; follow release candidates with --auto-update rc; check now: haven-relay update"
  if [ "${RESTART_HINT:-0}" = 1 ]; then
    echo
    echo "  ⚠ UPGRADE: the new binary is installed but the OLD one is still running."
    echo "    Restart it to pick this up — your identity, link and store are untouched:"
    echo "      Linux (systemd user unit):  systemctl --user restart haven-relay"
    echo "      macOS (launchd agent):      launchctl kickstart -k gui/\$(id -u)/com.haven.relay"
    echo "      Docker:                     docker compose build --no-cache && docker compose up -d"
    echo "      Anything else:              stop it, then  haven-relay run $DATA_ARG"
  fi
  echo
  echo "The relay only ever moves ciphertext. It cannot read your circle's content."
  echo "═══════════════════════════════════════════════════════════════"
}

# ─────────────────────────────────────────────────────────────────────────────────────
# THE CLASSIC WAY — self-host an S3 bucket with rclone serve s3.
# ─────────────────────────────────────────────────────────────────────────────────────
start_bucket() {
  mkdir -p "$DATADIR/data/$BUCKET"   # the folder named '$BUCKET' IS the S3 bucket

  CREDFILE="$DATADIR/.haven-bridge-creds"
  if [ -f "$CREDFILE" ]; then
    . "$CREDFILE"
  else
    AKEY="haven$(head -c 9 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    SKEY="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
    printf 'AKEY=%s\nSKEY=%s\n' "$AKEY" "$SKEY" > "$CREDFILE"
    chmod 600 "$CREDFILE"
  fi

  echo "▸ Haven bucket (rclone serve s3 — MIT)  OS=$OS ARCH=$ARCH mode=$BUCKET_MODE"
  echo "▸ Data dir: $DATADIR"

  if [ "$BUCKET_MODE" = docker ]; then
    command -v docker >/dev/null 2>&1 || { echo "✗ Docker not found. Re-run with --native."; exit 1; }
    docker rm -f haven-bridge >/dev/null 2>&1 || true
    # Loopback only unless HAVEN_BRIDGE_BIND names a tailnet/LAN address; fixed image release
    # (override with HAVEN_RCLONE_IMAGE, ideally a digest); non-root, read-only, no capabilities.
    RCLONE_AUTH_KEY="$AKEY,$SKEY" docker run -d --name haven-bridge --restart unless-stopped \
      --log-driver none -e RCLONE_AUTH_KEY -e HOME=/tmp \
      --user "$(id -u):$(id -g)" --read-only --tmpfs /tmp:size=32m,mode=1777 \
      --cap-drop ALL --security-opt no-new-privileges:true \
      --memory 512m --cpus 1 --pids-limit 128 \
      -p "${HAVEN_BRIDGE_BIND:-127.0.0.1}:$PORT:8333" -v "$DATADIR/data:/data" \
      "${HAVEN_RCLONE_IMAGE:-rclone/rclone:1.69.1}" serve s3 /data --addr :8333 >/dev/null
    echo "✓ rclone serve s3 running in Docker (container: haven-bridge, auto-restarts)."
  else
    BIN="$DATADIR/rclone"
    if ! command -v rclone >/dev/null 2>&1 && [ ! -x "$BIN" ]; then
      case "$OS-$ARCH" in
        Linux-x86_64)  RC="linux-amd64"; RC_SHA="b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7" ;;
        Linux-aarch64) RC="linux-arm64"; RC_SHA="ee169016675e23a69d77240565133ff7dbc9b33d16fa8f7053d4af39f1eaeb78" ;;
        Darwin-arm64)  RC="osx-arm64";   RC_SHA="e72dc90b70f4947a7b72b61bde4a4fbba5777b2874fb448951ffdde67ebd0ab7" ;;
        Darwin-x86_64) RC="osx-amd64";   RC_SHA="4f5835733d52b818340f97b1fc0348a70461534d123363a183ca2b660219595a" ;;
        *) echo "✗ No native rclone build for $OS-$ARCH. Use Docker (drop --native)."; exit 1 ;;
      esac
      echo "▸ Downloading rclone ($RC)…"
      # A fixed release with its published SHA-256, not "current": what is run is what was checked.
      curl -fsSL "https://downloads.rclone.org/v1.76.0/rclone-v1.76.0-${RC}.zip" -o "$DATADIR/rclone.zip"
      [ "$(sha256_of "$DATADIR/rclone.zip")" = "$RC_SHA" ] || { rm -f "$DATADIR/rclone.zip"; fail "rclone download does not match its published checksum. Nothing was installed."; }
      unzip -oj "$DATADIR/rclone.zip" '*/rclone' -d "$DATADIR" >/dev/null
      rm -f "$DATADIR/rclone.zip"; chmod +x "$BIN"
    fi
    RCLONE="$(command -v rclone || echo "$BIN")"
    # Credentials in the environment (rclone reads RCLONE_AUTH_KEY), not on the command line;
    # output discarded (no log file).
    RCLONE_AUTH_KEY="$AKEY,$SKEY" nohup "$RCLONE" serve s3 "$DATADIR/data" --addr ":$PORT" \
      >/dev/null 2>&1 &
    echo "✓ rclone serve s3 running natively (pid $!)."
  fi

  LANIP="$(ipconfig getifaddr en0 2>/dev/null || hostname -I 2>/dev/null | awk '{print $1}' || echo 127.0.0.1)"
  cat <<EOF

═══════════════════════════════════════════════════════════════
✓ Your Haven bucket is live (rclone serve s3 — MIT, fully open source).

Paste these into Haven → You → Advanced → Storage → Custom S3 bucket,
then turn on "Volunteer as tribute":

   Endpoint:    $LANIP:$PORT
   Region:      us-east-1
   Bucket:      $BUCKET
   Access key:  $AKEY
   Secret key:  $SKEY

• For your circle to reach it from anywhere, expose the port (router
  port-forward, Tailscale, or a small VPS). Everything stored is sealed.
• Tip: the haven-relay binary needs NONE of this — no ports, no public host.
  Re-run without --bucket to use it instead.
═══════════════════════════════════════════════════════════════
EOF
}

# Lets relay/install.test.mjs load the functions above without installing anything.
[ "${HAVEN_INSTALL_SOURCE_ONLY:-}" = 1 ] && return 0

case "$MODE" in
  relay)  install_relay ;;
  bucket) start_bucket ;;
esac
