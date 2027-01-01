// The compiled core that Xcode Cloud restores is one Xcode Cloud stored.
//   node --test Scripts/xcframework-cache-mac.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const PY = new URL('./xcframework-cache-mac.py', import.meta.url).pathname;
const CI = new URL('../apple/ci_scripts/ci_post_clone.sh', import.meta.url).pathname;
const file = join(mkdtempSync(join(tmpdir(), 'haven-xcfw-')), 'havenffi.tar.gz');
writeFileSync(file, 'the compiled core');
const mac = (args, token = 'a token') =>
  spawnSync('python3', ['-I', PY, ...args], { encoding: 'utf8', env: { PATH: process.env.PATH, GITHUB_TOKEN: token } });

test('a mark fits one file, one cache tag and one token', () => {
  const mark = mac([file, 'xcfw-1']).stdout.trim();
  assert.match(mark, /^[0-9a-f]{64}$/);
  assert.equal(mac([file, 'xcfw-1', mark]).status, 0);
  assert.equal(mac([file, 'xcfw-2', mark]).status, 1);
  assert.equal(mac([file, 'xcfw-1', mark], 'another token').status, 1);
  assert.equal(mac([file, 'xcfw-1', '']).status, 1);
  assert.notEqual(mac([file, 'xcfw-1', mark], '').status, 0);
  writeFileSync(file, 'something else');
  assert.equal(mac([file, 'xcfw-1', mark]).status, 1);
});

// The restore step itself, cut out of the script, with curl answering from this folder.
test('the build restores a marked entry, and builds when there is none', () => {
  const sh = readFileSync(CI, 'utf8');
  const step = sh.slice(sh.indexOf('CACHE_HIT=0'), sh.indexOf('# 2. Build on miss'));
  const run = (assets) => {
    const dir = mkdtempSync(join(tmpdir(), 'haven-restore-'));
    const r = spawnSync('bash', ['-c', `
      set -euo pipefail
      mkdir -p "$D/apple" "$D/in/HavenFFI.xcframework"; echo core > "$D/in/HavenFFI.xcframework/lib"
      tar -czf "$D/good.tar.gz" -C "$D/in" HavenFFI.xcframework
      echo changed > "$D/in/HavenFFI.xcframework/lib"; tar -czf "$D/other.tar.gz" -C "$D/in" HavenFFI.xcframework
      MARK=$(python3 -I "$REPO_DIR/Scripts/xcframework-cache-mac.py" "$D/good.tar.gz" xcfw-1)
      curl() {
        local out="" url=""
        while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac; shift; done
        case "$url" in
          */releases/tags/xcfw-1) eval "printf '%s' \\"$ASSETS\\"" ;;
          */assets/1) cp "$D/good.tar.gz" "$out" ;;
          */assets/2) cp "$D/other.tar.gz" "$out" ;;
          *) return 22 ;;
        esac
      }
      CACHE_REPO=x/y CACHE_TAG=xcfw-1 APPLE_DIR="$D/apple" TMP="$D" TARBALL="$D/havenffi.tar.gz"
      ${step}
      echo "HIT=$CACHE_HIT CORE=$(cat "$D/apple/HavenFFI.xcframework/lib" 2>/dev/null || echo none)"`],
    { encoding: 'utf8', env: { ...process.env, D: dir, REPO_DIR: new URL('..', import.meta.url).pathname, GITHUB_TOKEN: 'a token', ASSETS: assets } });
    assert.equal(r.status, 0, r.stderr);
    return r.stdout.trim().split('\n').at(-1);
  };
  const asset = (n, name) => String.raw`      \"url\": \"https://api.github.com/repos/x/y/releases/assets/${n}\",` + '\n' + String.raw`      \"name\": \"${name}\",` + '\n';
  assert.equal(run(asset(1, 'havenffi.$MARK.tar.gz')), 'HIT=1 CORE=core');
  assert.equal(run(asset(2, 'havenffi.$MARK.tar.gz')), 'HIT=0 CORE=none', 'other bytes under a good mark');
  assert.equal(run(asset(2, 'havenffi.tar.gz')), 'HIT=0 CORE=none', 'no mark');
  assert.equal(run(asset(2, `havenffi.${'0'.repeat(64)}.tar.gz`) + asset(1, 'havenffi.$MARK.tar.gz')), 'HIT=1 CORE=core', 'the marked one among several');
  assert.equal(run(''), 'HIT=0 CORE=none');
});
