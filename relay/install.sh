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
# Want an S3-style store instead of the default local-disk mailbox? Run the same binary with
# `haven-relay run --link <code> --s3` (rclone serve s3 on loopback, reached over Haven Net), or
# `--rclone-remote <remote:path>` for another backend. Prefer a managed bucket (R2/B2/S3)? You
# don't need this script -- see README.md.
#
# Usage:
#   sh install.sh                       # install the haven-relay binary
set -eu

PREFIX="${PREFIX:-$HOME/.local/bin}"
REPO="${HAVEN_RELAY_REPO:-blaineam/haven}"   # GitHub releases host the prebuilt binaries
RELAY_DATA="${HAVEN_RELAY_DATA:-}"   # custom storage path for the relay (identity + sealed-blob store)
WANT_SERVICE=1                       # auto-set up start-on-restart (platform-detected)

while [ $# -gt 0 ]; do
  case "$1" in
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

# Which tool can check an Ed25519 signature on THIS machine? Tried in order, first that works wins:
#   openssl     the system openssl (OpenSSL 1.1.1+ and 3.x; Apple's LibreSSL cannot),
#   openssl@3   Homebrew's openssl@3, if installed (Apple silicon or Intel prefix),
#   python3     RFC 8032 verification in plain Python (standard library only; no packages needed).
# If none can, the install STOPS with instructions. A signature that cannot be checked is not skipped.
ED_OPENSSL=openssl
ED_BACKEND=""

# Can the openssl named by $1 check an Ed25519 signature?
openssl_has_ed25519() {
  command -v "$1" >/dev/null 2>&1 || [ -x "$1" ] || return 1
  _t="$(mktemp -d)"
  "$1" genpkey -algorithm ED25519 -out "$_t/k.pem" >/dev/null 2>&1 \
    && printf x > "$_t/m" \
    && "$1" pkeyutl -sign -inkey "$_t/k.pem" -rawin -in "$_t/m" -out "$_t/s" >/dev/null 2>&1 \
    && "$1" pkeyutl -verify -inkey "$_t/k.pem" -rawin -in "$_t/m" -sigfile "$_t/s" >/dev/null 2>&1
  _rc=$?
  rm -rf "$_t"
  return $_rc
}

# Is a working python3 here (3.6+, for hashlib and int.from_bytes)?
python_ok() {
  command -v python3 >/dev/null 2>&1 && python3 -I -c 'import sys, hashlib; assert sys.version_info >= (3, 6)' >/dev/null 2>&1
}

# HAVEN_ED25519_BACKEND (openssl | python3 | anything else = none) restricts the choice; the tests use it to
# exercise each path. It can only remove options, never skip the check.
pick_ed25519_backend() {
  [ -n "$ED_BACKEND" ] && return 0
  _only="${HAVEN_ED25519_BACKEND:-}"
  if [ -z "$_only" ] || [ "$_only" = openssl ]; then
    if openssl_has_ed25519 openssl; then ED_OPENSSL=openssl; ED_BACKEND=openssl
    else
      for _o in /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
        if openssl_has_ed25519 "$_o"; then ED_OPENSSL="$_o"; ED_BACKEND=openssl; break; fi
      done
    fi
  fi
  if [ -z "$ED_BACKEND" ] && { [ -z "$_only" ] || [ "$_only" = python3 ]; } && python_ok; then ED_BACKEND=python3; fi
  [ -n "$ED_BACKEND" ] && return 0
  fail "this machine has nothing that can check the release signature (its openssl lacks Ed25519 and there is no python3). Nothing was installed.
  Install one and run this again:   OpenSSL 3 from Homebrew (the openssl@3 package; macOS)   |   install python3 or OpenSSL 1.1.1+ (Linux)"
}

# ed25519_verify <public key hex> <message file> <signature file (raw 64 bytes)>; returns 0 when valid.
ed25519_verify() {
  _pk="$1"; _msg="$2"; _sgf="$3"
  case "$ED_BACKEND" in
    openssl)
      _kd="$(mktemp -d)"
      hex2bin "302a300506032b6570032100$_pk" > "$_kd/key.der"
      "$ED_OPENSSL" pkeyutl -verify -pubin -inkey "$_kd/key.der" -keyform DER -rawin -in "$_msg" -sigfile "$_sgf" >/dev/null 2>&1
      _vr=$?
      rm -rf "$_kd"
      return $_vr ;;
    python3)
      python3 -I - "$_pk" "$_msg" "$_sgf" <<'PY'
# RFC 8032 section 6 verification (Ed25519, cofactorless check [S]B == R + [k]A), standard library only.
import sys, hashlib
p = 2**255 - 19
q = 2**252 + 27742317777372353535851937790883648493
d = -121665 * pow(121666, p - 2, p) % p
I = pow(2, (p - 1) // 4, p)
def inv(x): return pow(x, p - 2, p)
def add(P, Q):
    A = (P[1] - P[0]) * (Q[1] - Q[0]) % p; B = (P[1] + P[0]) * (Q[1] + Q[0]) % p
    C = 2 * P[3] * Q[3] * d % p; D = 2 * P[2] * Q[2] % p
    E, F, G, H = B - A, D - C, D + C, B + A
    return (E * F % p, G * H % p, F * G % p, E * H % p)
def mul(s, P):
    Q = (0, 1, 1, 0)
    while s > 0:
        if s & 1: Q = add(Q, P)
        P = add(P, P); s >>= 1
    return Q
def same(P, Q):
    return (P[0] * Q[2] - Q[0] * P[2]) % p == 0 and (P[1] * Q[2] - Q[1] * P[2]) % p == 0
def recover_x(y, sign):
    if y >= p: return None
    x2 = (y * y - 1) * inv(d * y * y + 1) % p
    if x2 == 0: return None if sign else 0
    x = pow(x2, (p + 3) // 8, p)
    if (x * x - x2) % p != 0: x = x * I % p
    if (x * x - x2) % p != 0: return None
    if (x & 1) != sign: x = p - x
    return x
def decompress(s):
    if len(s) != 32: return None
    y = int.from_bytes(s, "little"); sign = y >> 255; y &= (1 << 255) - 1
    x = recover_x(y, sign)
    return None if x is None else (x, y, 1, x * y % p)
gy = 4 * inv(5) % p; gx = recover_x(gy, 0); G = (gx, gy, 1, gx * gy % p)
try:
    pub = bytes.fromhex(sys.argv[1]); msg = open(sys.argv[2], "rb").read(); sig = open(sys.argv[3], "rb").read()
    A = decompress(pub); R = decompress(sig[:32])
    ok = len(sig) == 64 and A is not None and R is not None and int.from_bytes(sig[32:], "little") < q
    if ok:
        h = int.from_bytes(hashlib.sha512(sig[:32] + pub + msg).digest(), "little") % q
        ok = same(mul(int.from_bytes(sig[32:], "little"), G), add(R, mul(h, A)))
except Exception:
    ok = False
sys.exit(0 if ok else 1)
PY
      ;;
    *) return 1 ;;
  esac
}

# verify_release <file> <asset-name> <dir holding SHA256SUMS and <asset>.sig>
# 1. the file's SHA-256 must be the one SHA256SUMS lists for that asset name;
# 2. the .sig must name the same asset and hash, and carry a valid Ed25519 signature by a trusted
#    release key over (version, asset, hash): the message the relay's own updater verifies.
# Fails closed: if no tool here can check an Ed25519 signature (see pick_ed25519_backend) the install
# aborts with instructions; it never falls back to the same-origin checksum alone.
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

  pick_ed25519_backend
  _w="$(mktemp -d)"
  { printf 'haven-relay/release-signature/v1\000%s\000%s\000' "$_sv" "$_asset"; hex2bin "$_got"; } > "$_w/msg"
  hex2bin "$_sg" > "$_w/sig"
  _ok=1
  for _k in $TRUSTED_KEYS; do
    if ed25519_verify "$_k" "$_w/msg" "$_w/sig"; then _ok=0; break; fi
  done
  rm -rf "$_w"
  [ "$_ok" = 0 ] || fail "the release signature does not verify against Haven's release key. Nothing was installed."
  echo "✓ Checksum and release signature verified ($ED_BACKEND)."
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

# Lets relay/install.test.mjs load the functions above without installing anything.
[ "${HAVEN_INSTALL_SOURCE_ONLY:-}" = 1 ] && return 0

install_relay
