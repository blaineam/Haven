#!/usr/bin/env node
// Run the cross-device e2e fleet in the Tart QA guest instead of on this Mac.
//
// On the host the fleet shares the Mac with everything else: the stub and desktop windows, the audio
// device the calls use, ports 8674/8675 (which a real Haven can hold), and the load from other builds.
// Here the harness, the iOS simulator, the macOS stub, the desktop app and the relays all run in the
// guest. Only two things stay on the host:
//   * the builds (the guest has no cargo or Gradle) — copied in, run with E2E_PREBUILT=1;
//   * the Android emulator (a VM cannot nest one). The guest reaches it through an SSH reverse tunnel
//     bound to loopback on both ends, so adb is never exposed on a network. `adb reverse` then lands
//     in the guest, where the stub is.
//
//   node Scripts/qa-e2e-vm.mjs                 build, copy, run
//   E2E_VM_SKIP_BUILD=1 node Scripts/...       reuse the last host builds
//   E2E_ANDROID=0 node Scripts/...             no emulator
// Any other E2E_* variable (E2E_STEPS, E2E_REQUIRE_PERF, …) is passed to the harness.
//
// The same run on a throwaway machine that is itself the clean guest (a GitHub runner): E2E_WHERE=here, the default when
// soren says there is no guest (SOREN_VM=0). There the builds may come from another machine:
//   node Scripts/qa-e2e-vm.mjs --stage DIR     build and stage only (what the fleet needs from a Mac)
//   E2E_STAGE=DIR E2E_WHERE=here node …        run a fleet staged that way
// and the emulator is one that adb on this machine already reaches at E2E_EMU_PORT. docs/QA.md, "e2e on GitHub".
//
// One-time guest setup is in docs/QA.md ("e2e in the QA guest").

import { spawn, spawnSync } from 'node:child_process';
import { appendFileSync, cpSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
// The shared tooling checkout sits next to the app folders; a worktree elsewhere names it with SOREN_SHARED.
const SHARED = process.env.SOREN_SHARED || join(ROOT, '../_shared');
import { connect } from 'node:net';
import { forwardOverSsh } from './lib/tcp-over-ssh.mjs';
import { mintTurnCredentials } from './lib/turn-creds.mjs';
const HERE = (process.env.E2E_WHERE || (process.env.SOREN_VM === '0' ? 'here' : 'guest')) === 'here';
const STAGE_ONLY = process.argv[2] === '--stage' ? process.argv[3] : '';
const ADHOC = process.env.SOREN_ADHOC_SIGN === '1';
const { acquireLock, ensureHostStartingVm, resolveVmConfig, sshBaseArgs, target } =
  HERE || STAGE_ONLY ? {} : await import(join(SHARED, 'soren/lib/vm.mjs'));
const log = (m) => console.log(`[e2e-vm] ${m}`);
const ANDROID = process.env.E2E_ANDROID !== '0';
// Where the emulator runs. A Docker host with KVM (E2E_EMU_DOCKER=ssh://host, or "emulatorDocker" in
// ~/.soren/vm.json) keeps it off this Mac entirely; without one it is cold-booted here, headless.
function remoteEmulatorHost() {
  if (process.env.E2E_EMU_DOCKER) return process.env.E2E_EMU_DOCKER;
  try { return JSON.parse(readFileSync(join(homedir(), '.soren/vm.json'), 'utf8')).emulatorDocker || ''; } catch { return ''; }
}
const EMU_DOCKER = process.env.E2E_ANDROID === '0' || HERE ? '' : remoteEmulatorHost();
// Console port N, adb N+1. Remote: 5584 (adb only scans 5555-5585; 5580 was taken on the NAS and adb
// then reports "offline"). Local: 5580, clear of other sessions' emulators.
// A TURN server both the emulator (on the Docker host) and the guest can reach: WebRTC media is UDP and the
// only other path between them is the TCP tunnel. `turnUrl` in ~/.soren/vm.json (or E2E_TURN_URL) names it and
// ~/.soren/turn-qa-secret holds its secret. The credentials are minted here, time-limited, so the secret itself
// never enters the guest; the screenshare step hands them to both clients (docs/QA.md, "TURN for calls").
function turnEnv() {
  let url = process.env.E2E_TURN_URL || '';
  if (!url) { try { url = JSON.parse(readFileSync(join(homedir(), '.soren/vm.json'), 'utf8')).turnUrl || ''; } catch { /* none */ } }
  if (!url || process.env.E2E_TURN === '0') return {};
  let secret = '';
  try { secret = readFileSync(process.env.E2E_TURN_SECRET_FILE || join(homedir(), '.soren/turn-qa-secret'), 'utf8').trim(); } catch { /* none */ }
  if (!secret) { log(`TURN ${url} named but no secret file — screenshare will run without it`); return {}; }
  const c = mintTurnCredentials(secret, { ttlSecs: 24 * 3600 });
  return { E2E_TURN_URL: url, E2E_TURN_USER: c.user, E2E_TURN_PASS: c.pass };
}
const EMU_PORT = Number(process.env.E2E_EMU_PORT) || (EMU_DOCKER || HERE ? 5584 : 5580);
const EMU_SCRIPT = join(SHARED, 'hank/docker/android-emulator/emulator.sh');
const SERIAL = `emulator-${EMU_PORT}`;
const ANDROID_HOME = process.env.ANDROID_HOME || '/opt/homebrew/share/android-commandlinetools';

const IOS_DD = '/tmp/haven-signed-ios-dd';
const STUB_DD = process.env.MATRIX_DD || '/tmp/matrix-haven-mac-stub';
const IOS_APP = join(IOS_DD, 'Build/Products/Debug-iphonesimulator/Haven.app');
const STUB_APP = join(STUB_DD, 'Build/Products/Debug/HavenStub.app');
const DESK = join(ROOT, 'desktop/src-tauri/target/qa/haven-desktop');
const RELAY = join(ROOT, 'core/target/debug/haven-relay');
// Gradle output goes outside the checkout: in an iCloud folder the sync daemon makes a build crawl and
// drops "name 2.xml" copies into the intermediates, which fails resource parsing.
const GRADLE_OUT = join(homedir(), 'Library/Caches/haven-e2e-vm/android');
const APK = join(GRADLE_OUT, '_app/outputs/apk/debug/app-universal-debug.apk');
const STAGE = process.env.E2E_STAGE || STAGE_ONLY || join(tmpdir(), 'haven-e2e-vm-stage');
// Its own run history: guest timings are not comparable with host timings.
const HISTORY = join(ROOT, 'build/e2e-history-vm.jsonl');

function run(cmd, args, opts = {}) {
  const r = spawnSync(cmd, args, { stdio: 'inherit', ...opts });
  if (r.status !== 0) throw new Error(`${cmd} ${args.slice(0, 4).join(' ')} … failed (${r.status ?? r.error?.message})`);
}
const quiet = (cmd, args, opts = {}) => spawnSync(cmd, args, { encoding: 'utf8', ...opts });

// `from | to` without a shell: each side is an argv array, so no path is ever parsed as shell text.
// Resolves to the first non-zero exit status (0 when both succeed) and the stderr of both sides.
function pipe([fromCmd, fromArgs, fromOpts = {}], [toCmd, toArgs, toOpts = {}]) {
  return new Promise((resolve) => {
    const a = spawn(fromCmd, fromArgs, { stdio: ['ignore', 'pipe', 'pipe'], ...fromOpts });
    const b = spawn(toCmd, toArgs, { stdio: ['pipe', 'inherit', 'pipe'], ...toOpts });
    let stderr = '';
    a.stderr.on('data', (d) => { stderr += d; process.stderr.write(d); });
    b.stderr.on('data', (d) => { stderr += d; process.stderr.write(d); });
    a.stdout.pipe(b.stdin);
    b.stdin.on('error', () => { /* reported through the exit status */ });
    const codes = [];
    const done = (code) => {
      codes.push(code ?? 1);
      if (codes.length === 2) resolve({ status: codes.find((c) => c !== 0) ?? 0, stderr });
    };
    a.on('error', () => { b.stdin.end(); done(127); });
    b.on('error', () => done(127));
    a.on('close', done);
    b.on('close', done);
  });
}

// ── host builds ──────────────────────────────────────────────────────────────

function javaHome() {
  for (const c of [process.env.JAVA_HOME, '/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home',
    '/Applications/Android Studio.app/Contents/jbr/Contents/Home', '/opt/homebrew/opt/openjdk/libexec/openjdk.jdk/Contents/Home']) {
    if (c && existsSync(join(c, 'bin/java'))) return c;
  }
  throw new Error('no JDK found for the Android build');
}

// Heavy host builds go through the machine-wide queue (~/.local/bin/buildq) when it exists, so they wait
// their turn behind other sessions' builds instead of piling on.
const BUILDQ = join(homedir(), '.local/bin/buildq');
function buildRun(cmd, args, opts = {}) {
  if (!existsSync(BUILDQ)) return run(cmd, args, opts);
  const gradle = cmd.endsWith('gradlew') ? ['--gradle'] : [];
  return run(BUILDQ, [...gradle, '--', cmd, ...args], opts);
}

function build() {
  if (process.env.E2E_STAGE) { log(`using the fleet staged at ${STAGE}`); return; }
  if (process.env.E2E_VM_SKIP_BUILD === '1') { log('E2E_VM_SKIP_BUILD=1 — reusing the last builds'); return; }
  // Gitignored, and nothing downstream rebuilds it: a stale one puts yesterday's core (and in-app
  // relay) in the stub and the iOS app while every other leg runs today's.
  // E2E_SKIP_RUST=1: the core, desktop and relay binaries are already in place (CI restores them when their sources are unchanged).
  const rust = process.env.E2E_SKIP_RUST !== '1';
  if (rust) log('building the Apple core'), buildRun('bash', [join(ROOT, 'apple/build-rust-xcframework.sh')]);
  log('building the stub'); buildRun('bash', [join(ROOT, 'Scripts/qa-e2e-build-stub.sh')]);
  log('building the iOS simulator app');
  // Paths travel as environment values, never inside the script text.
  run('bash', ['-c', 'source "$HAVEN_DD_LIB" && haven_dd_prune "$HAVEN_DD_DIR"'], {
    env: { ...process.env, HAVEN_DD_LIB: join(ROOT, 'Scripts/lib/haven-dd.sh'), HAVEN_DD_DIR: IOS_DD },
  });
  run('xcodegen', ['generate'], { cwd: join(ROOT, 'apple'), stdio: 'ignore' });
  buildRun('xcodebuild', ['-quiet', '-project', 'Haven.xcodeproj', '-scheme', 'Haven', '-configuration', 'Debug',
    '-destination', 'generic/platform=iOS Simulator', '-derivedDataPath', IOS_DD,
    'ARCHS=arm64', ...(ADHOC ? ['CODE_SIGN_IDENTITY=-', 'CODE_SIGNING_REQUIRED=NO', 'CODE_SIGNING_ALLOWED=YES'] : ['DEVELOPMENT_TEAM=8ZVSPZYSVF']), 'build'], { cwd: join(ROOT, 'apple') });
  if (rust) log('building the desktop app'), buildRun('cargo', ['build', '-q', '--profile', 'qa', '--bin', 'haven-desktop'], { cwd: join(ROOT, 'desktop/src-tauri') });
  if (rust) log('building the relay'), buildRun('cargo', ['build', '-q', '-p', 'haven-relay'], { cwd: join(ROOT, 'core') });
  if (ANDROID && !STAGE_ONLY) {
    // The native libraries and Kotlin bindings are gitignored build products: stale ones start an app that
    // dies on the first missing symbol. This also sweeps iCloud's "name 2.ext" copies out of both.
    log('building the Android core and bindings'); buildRun('bash', [join(ROOT, 'android/build-rust.sh')]);
    log('building the Android debug apk');
    mkdirSync(GRADLE_OUT, { recursive: true });
    const init = join(GRADLE_OUT, 'out-of-tree.gradle');
    writeFileSync(init, `allprojects { p -> p.layout.buildDirectory.set(new File(${JSON.stringify(GRADLE_OUT)}, p.path.replace(':', '_'))) }\n`);
    buildRun('./gradlew', ['-I', init, 'assembleDebug', '-q'], { cwd: join(ROOT, 'android'), env: { ...process.env, JAVA_HOME: javaHome() } });
  }
}

// ── staging ──────────────────────────────────────────────────────────────────

// The stub is signed for THIS Mac's provisioning profile, and amfid kills it anywhere else. Re-sign a
// copy ad hoc without the entitlements that need a profile. The sandbox and its QA-folder exception
// stay; without the keychain group the seed lives in UserDefaults, which a QA identity can.
const PROFILE_ONLY = ['com.apple.application-identifier', 'com.apple.developer.team-identifier',
  'com.apple.developer.aps-environment', 'com.apple.developer.associated-domains', 'keychain-access-groups',
  'com.apple.security.application-groups'];

function adhocSign(app) {
  const plist = join(STAGE, '..', 'haven-e2e-stub.entitlements');
  // An unsigned build (SOREN_ADHOC_SIGN) carries none yet: take them from the source, whose only variables sit in PROFILE_ONLY keys.
  const ents = ADHOC ? readFileSync(join(ROOT, 'apple/HavenApp/Haven.macOS.stub.entitlements'), 'utf8')
    : quiet('codesign', ['-d', '--entitlements', '-', '--xml', app]).stdout;
  if (!ents?.includes('<plist')) throw new Error(`could not read the entitlements of ${app}`);
  writeFileSync(plist, ents);
  for (const key of PROFILE_ONLY) quiet('/usr/libexec/PlistBuddy', ['-c', `Delete :${key}`, plist]);
  rmSync(join(app, 'Contents/embedded.provisionprofile'), { force: true });
  // No keychain without a profile: tell this (debug) copy to keep its seed in its settings.
  run('plutil', ['-replace', 'HavenQASeedInDefaults', '-bool', 'YES', join(app, 'Contents/Info.plist')]);
  const sign = (path, extra = []) => run('codesign', ['-f', '-s', '-', ...extra, path], { stdio: 'ignore' });
  for (const sub of ['Contents/MacOS', 'Contents/Frameworks', 'Contents/Helpers', 'Contents/PlugIns']) {
    const dir = join(app, sub);
    if (!existsSync(dir)) continue;
    for (const f of readdirSync(dir)) if (f !== 'Haven') sign(join(dir, f));
  }
  sign(app, ['--entitlements', plist]);
}

function stage() {
  if (process.env.E2E_STAGE) return;
  const items = [
    [join(ROOT, 'Scripts'), 'repo/Scripts'],
    [join(ROOT, 'android/app/src/main/AndroidManifest.xml'), 'repo/android/app/src/main/AndroidManifest.xml'],
    [join(ROOT, 'android/app/src/main/java/com/blaineam/haven/core/TermsPolicy.kt'), 'repo/android/app/src/main/java/com/blaineam/haven/core/TermsPolicy.kt'],   // the terms step reads the current version
    [DESK, 'repo/desktop/src-tauri/target/qa/haven-desktop'],
    [RELAY, 'repo/core/target/debug/haven-relay'],
    [IOS_APP, 'ios/Haven.app'],
    [STUB_APP, 'stub/Build/Products/Debug/HavenStub.app'],
  ];
  if (ANDROID && !STAGE_ONLY) items.push([APK, 'repo/android/app/build/outputs/apk/debug/app-universal-debug.apk']);
  if (existsSync(HISTORY)) items.push([HISTORY, 'repo/build/e2e-history.jsonl']);
  rmSync(STAGE, { recursive: true, force: true });
  for (const [from, to] of items) {
    if (!existsSync(from)) throw new Error(`missing ${from} — build it first (drop E2E_VM_SKIP_BUILD)`);
    mkdirSync(dirname(join(STAGE, to)), { recursive: true });
    cpSync(from, join(STAGE, to), { recursive: true, verbatimSymlinks: true });
  }
  adhocSign(join(STAGE, 'stub/Build/Products/Debug/HavenStub.app'));
}

// ── guest ────────────────────────────────────────────────────────────────────

const GUEST_SETUP = `
set -euo pipefail
missing=()
[[ -x $HOME/e2e-tools/bin/node ]] || missing+=(node)
[[ -x $HOME/e2e-tools/platform-tools/adb ]] || missing+=(adb)
[[ -x /opt/homebrew/opt/ffmpeg/bin/ffmpeg ]] || missing+=(ffmpeg)
xcrun simctl list runtimes | grep -q '^iOS ' || missing+=("iOS simulator runtime")
if (( \${#missing[@]} )); then
  echo "guest is missing: \${missing[*]} (docs/QA.md, e2e in the QA guest)"
  echo "seen as $(id -un) in $HOME on $(hostname), up: $(uptime)"
  ls -l $HOME/e2e-tools/bin/node $HOME/e2e-tools/platform-tools/adb /opt/homebrew/opt/ffmpeg/bin/ffmpeg
  exit 75
fi
if ! xcrun simctl list devices available | grep -qE '^ +iPhone 17 Pro \\('; then
  rt=$(xcrun simctl list runtimes | awk '/^iOS / {print $NF}' | head -1)
  xcrun simctl create 'iPhone 17 Pro' com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro "$rt" >/dev/null
fi
pkill -x adb 2>/dev/null || true
# The stub is re-signed ad hoc every run, so it is a NEW identity to the keychain items its predecessors
# made; reading one raises an "allow access" dialog that nobody answers, and the app waits on it forever
# (the in-app relay never listens). Start every run without them.
for svc in com.blaineam.haven com.blaineam.kith com.blaineam.kith.qa.stub; do
  for _ in $(seq 1 40); do security delete-generic-password -s "$svc" >/dev/null 2>&1 || break; done
done
pkill -x SecurityAgent 2>/dev/null || true
rm -rf $HOME/haven-e2e && mkdir -p $HOME/haven-e2e
`;

// The same preparation on a throwaway machine that is the guest: its tools are its own.
const HERE_SETUP = `
set -euo pipefail
for t in node adb ffmpeg xcrun; do command -v $t >/dev/null || { echo "this machine is missing $t (docs/QA.md, e2e on GitHub)"; exit 75; }; done
rm -rf $HOME/haven-e2e && mkdir -p $HOME/haven-e2e
`;

const shq = (s) => `'${String(s).replace(/'/g, `'\\''`)}'`;

// macOS charges a permission to the app that started the process. Started over SSH that is sshd, which
// is refused the microphone without ever being asked, so every desktop call failed. Terminal can be
// asked (once, and the answer outlives rebuilds), so it runs the harness and SSH follows its output.
const RUN_IN_TERMINAL = `cd "$HOME/haven-e2e" || exit 70
rm -f run.rc run.started; : > term.log
printf '%s\\n' '#!/bin/bash' 'cd "$HOME/haven-e2e"; touch run.started' './run.sh > term.log 2>&1; echo $? > run.rc' > run.command
chmod +x run.command
sudo -n launchctl asuser "$(id -u)" sudo -u "$(id -un)" -H /usr/bin/open -a Terminal "$PWD/run.command" || exit 70
for i in $(seq 1 60); do [ -f run.started ] && break; sleep 1; done
[ -f run.started ] || { echo "Terminal never started the run in the guest"; exit 75; }
tail -n +1 -f term.log & t=$!
while [ ! -f run.rc ] || [ ! -s run.rc ]; do sleep 5; done
sleep 2; kill $t 2>/dev/null
exit "$(cat run.rc)"`;

// Runs inside the guest's GUI session (windows, the simulator and the sandboxed stub need one). The
// guest's adb server holds the tunnel open, so it is stopped at the end or ssh would never return.
function guestRunner(env) {
  return `#!/bin/bash
${HERE ? '' : 'export PATH="$HOME/e2e-tools/bin:$HOME/e2e-tools/platform-tools:/opt/homebrew/opt/ffmpeg/bin:/usr/bin:/bin:/usr/sbin:/sbin"'}
${Object.entries(env).map(([k, v]) => `export ${k}=${v.startsWith('$HOME') ? `"${v}"` : shq(v)}`).join('\n')}
cd "$HOME/haven-e2e/repo" || exit 70
# The first play after a guest boot can outlast the harness's 5s audio preflight; give it one slow go.
afplay -v 0 /System/Library/Sounds/Tink.aiff >/dev/null 2>&1 & ap=$!
for i in $(seq 1 30); do kill -0 $ap 2>/dev/null || break; sleep 1; done
kill $ap 2>/dev/null
${ANDROID ? 'adb start-server >/dev/null 2>&1; for i in $(seq 1 30); do adb devices | grep -q "^$ANDROID_SERIAL[[:space:]]*device" && break; sleep 1; done' : ''}
# Reinstalling the app is not a clean start here: old relays came back from state that outlived it.
# The fleet's own simulator. The generic "iPhone 17 Pro" is shared with every other lane that uses this
# guest by name: on 2026-12-10 another lane's xcodebuild shut it down mid-sweep, the iOS leg exited and
# the audience, call and ring steps read as product failures. A device only Haven uses cannot be taken.
dev="Haven E2E iPhone 17 Pro"
udid="$(xcrun simctl list devices available | grep -F "$dev (" | grep -oE '[A-F0-9-]{36}' | head -1)"
if [ -z "$udid" ]; then
  rt="$(xcrun simctl list runtimes available | grep -oE 'com.apple.CoreSimulator.SimRuntime.iOS-[0-9-]+' | tail -1)"
  udid="$(xcrun simctl create "$dev" com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro "$rt")"
fi
[ -n "$udid" ] && export HAVEN_E2E_SIM_UDID="$udid"
source Scripts/lib/haven-sim.sh
sim="$(haven_sim_udid)" && [ -n "$sim" ] && { xcrun simctl shutdown "$sim" 2>/dev/null; xcrun simctl erase "$sim"; }
# Calls need a microphone. macOS asks Terminal for it once, on the guest's screen.
rm -f "$HOME/haven-e2e/mic.ok"
ffmpeg -nostdin -loglevel error -f avfoundation -i ":0" -t 1 -f null - >/dev/null 2>&1 && touch "$HOME/haven-e2e/mic.ok" & mp=$!
for i in $(seq 1 60); do kill -0 $mp 2>/dev/null || break; sleep 1; done
pkill -9 -f 'avfoundation -i :0' 2>/dev/null
if [ ! -f "$HOME/haven-e2e/mic.ok" ] && [[ ",\${E2E_STEPS:-call}," == *call* ]]; then
  echo "Terminal has no microphone access in the guest (docs/QA.md, e2e in the QA guest)"
  exit 75
fi
node Scripts/qa-e2e-full.mjs </dev/null
rc=$?
pkill -f HavenStub.app 2>/dev/null; pkill -f target/qa/haven-desktop 2>/dev/null
xcrun simctl shutdown all 2>/dev/null
adb kill-server 2>/dev/null
exit $rc
`;
}

// A fresh boot for every run. One run with the simulator can leave the guest's virtual sound device
// stuck (every later play hangs, and a call then crashes the simulator); a reboot clears it, along
// with anything else the last run left behind.
async function rebootGuest(ssh) {
  log('rebooting the guest');
  quiet('ssh', [...ssh, 'sudo -n shutdown -r now'], { timeout: 60_000 });
  await sleep(30_000);
  for (let i = 0; i < 60; i++) {
    // Back means the desktop is logged in again, not just that SSH answers.
    if (quiet('ssh', [...ssh, 'stat -f %Su /dev/console'], { timeout: 30_000 }).stdout?.trim() === cfgUser(ssh)) {
      await sleep(30_000);
      return;
    }
    await sleep(5000);
  }
  throw Object.assign(new Error('the QA guest did not come back from its reboot'), { code: 75 });
}
const cfgUser = (ssh) => ssh.at(-1).split('@')[0];

// ── host emulator ────────────────────────────────────────────────────────────

const adb = (...a) => (quiet('adb', ['-s', SERIAL, ...a], { timeout: 30_000 }).stdout || '').trim();

// The emulator lives in a container on a KVM host; this Mac only relays loopback bytes to the guest.
async function bootRemoteEmulator(cleanups, sshArgs) {
  if (!existsSync(EMU_SCRIPT)) throw new Error(`missing ${EMU_SCRIPT} (the Hank checkout)`);
  // The emulator pre-authorizes the one adb key it is started with: hand it the guest's, so the guest's adb
  // is trusted (otherwise it lists the device as offline and the android leg is silently skipped).
  const adbKey = quiet('ssh', [...sshArgs, 'export PATH=$HOME/e2e-tools/platform-tools:$PATH; [ -f ~/.android/adbkey ] || adb keygen ~/.android/adbkey; base64 < ~/.android/adbkey; base64 < ~/.android/adbkey.pub']).stdout.trim().split('\n');
  if (adbKey.length < 2 || !adbKey[0] || !adbKey[1]) throw new Error('could not read the guest adb key');
  const dockerEnv = { ...process.env, DOCKER_HOST: EMU_DOCKER, EMU_PORT: String(EMU_PORT), EMU_ADB_KEY_B64: adbKey[0], EMU_ADB_PUB_B64: adbKey[1] };
  log(`booting the Android emulator on ${EMU_DOCKER} (cold, headless)`);
  cleanups.push(() => quiet('bash', [EMU_SCRIPT, 'stop'], { env: dockerEnv }));
  run('bash', [EMU_SCRIPT, 'start'], { env: dockerEnv });
  const host = EMU_DOCKER.replace(/^ssh:\/\//, '');
  // The NAS's sshd refuses port forwarding, so the loopback relay rides ssh commands (lib/tcp-over-ssh.mjs).
  const fwd = forwardOverSsh(host, [EMU_PORT, EMU_PORT + 1], { log });
  cleanups.push(() => fwd.close());
  // Preflight in seconds, before the long builds: an adb handshake through the relay must answer CNXN, or the
  // android leg would silently drop out of the fleet hours later.
  await new Promise((resolve, reject) => {
    const sock = connect(EMU_PORT + 1, '127.0.0.1');
    const t = setTimeout(() => { sock.destroy(); reject(new Error('android leg missing: no adb answer through the emulator relay')); }, 15000);
    sock.on('connect', () => {
      const payload = Buffer.from('host::features=shell_v2\0');
      const h = Buffer.alloc(24);
      h.writeUInt32LE(0x4e584e43, 0); h.writeUInt32LE(0x01000001, 4); h.writeUInt32LE(262144, 8);
      h.writeUInt32LE(payload.length, 12); h.writeUInt32LE(payload.reduce((a, b) => a + b, 0), 16); h.writeUInt32LE(~0x4e584e43 >>> 0, 20);
      sock.write(Buffer.concat([h, payload]));
    });
    sock.once('data', (d) => { clearTimeout(t); sock.destroy(); d.subarray(0, 4).toString() === 'CNXN' ? resolve() : reject(new Error('android leg missing: bad adb reply')); });
    sock.on('error', (e) => { clearTimeout(t); reject(new Error(`android leg missing: ${e.message}`)); });
  });
  log('android emulator reachable through the relay (adb CNXN ok)');
}

async function bootEmulator(outDir) {
  if (adb('get-state') === 'device') { log(`stopping the old ${SERIAL}`); adb('emu', 'kill'); await sleep(8000); }
  log(`booting ${SERIAL} (haven_phone, headless, cold)`);
  const child = spawn(join(ANDROID_HOME, 'emulator/emulator'), ['-avd', process.env.HAVEN_AVD || 'haven_phone', '-port', String(EMU_PORT),
    '-no-window', '-no-audio', '-no-snapshot-load', '-no-snapshot-save', '-no-boot-anim', '-dns-server', '1.1.1.1,8.8.8.8',
    '-crash-report-mode', 'never'], { detached: true, stdio: 'ignore' });
  child.on('error', (e) => log(`emulator failed to start: ${e.message}`));
  child.unref();
  for (let i = 0; i < 160; i++) {
    if (adb('shell', 'getprop', 'sys.boot_completed') === '1') return;
    await sleep(3000);
  }
  throw new Error('the Android emulator never finished booting');
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ── run ──────────────────────────────────────────────────────────────────────

// The same lock the harness takes, so a native run and a guest run never share the emulator.
function takeHostLock() {
  const lock = join(ROOT, 'build/.e2e-run.lock');
  mkdirSync(dirname(lock), { recursive: true });
  try {
    const holder = JSON.parse(readFileSync(lock, 'utf8'));
    process.kill(holder.pid, 0);
    throw new Error(`another e2e run owns the fleet (pid ${holder.pid}, ${holder.startedAt})`);
  } catch (e) {
    if (e.message.startsWith('another e2e run')) throw e;
  }
  writeFileSync(lock, JSON.stringify({ pid: process.pid, out: 'QA guest', startedAt: new Date().toISOString() }));
  return () => rmSync(lock, { force: true });
}

function fleetEnv() {
  return {
    ...Object.fromEntries(Object.entries(process.env).filter(([k]) => k.startsWith('E2E_') && !k.startsWith('E2E_VM_') && !['E2E_STAGE', 'E2E_WHERE'].includes(k))),
    // The Android launch budget (8 s) was calibrated on a hardware-accelerated emulator on this Mac. The
    // headless x86_64 container on the Docker host draws every frame in software and measures 10.6-17.6 s
    // across runs, so that topology gets its own bound (~1.25x the worst measurement). A value given
    // in E2E_BUDGET_LAUNCH_ANDROID still wins, and a native emulator keeps the 8 s. The emulator beside a
    // GitHub Mac is drawn in software too.
    ...((EMU_DOCKER || HERE) && !process.env.E2E_BUDGET_LAUNCH_ANDROID ? { E2E_BUDGET_LAUNCH_ANDROID: '22000' } : {}),
    ...(EMU_DOCKER || HERE ? turnEnv() : {}),
    E2E_PREBUILT: '1',
    E2E_ANDROID_HOST_ALIAS: '0',
    E2E_EMU_MAX_UPTIME_S: '0',        // the guest cannot reboot the host's emulator; it is cold-booted here
    E2E_KILL: '1',
    QA_OUT: '$HOME/haven-e2e/out',
    HAVEN_IOS_APP: '$HOME/haven-e2e/ios/Haven.app',
    MATRIX_DD: '$HOME/haven-e2e/stub',
    HAVEN_STUB_APP: '$HOME/haven-e2e/stub/Build/Products/Debug/HavenStub.app',
    ...(ANDROID ? { ANDROID_SERIAL: SERIAL } : {}),
  };
}

// This machine is the guest: the same setup, files and runner script, without the copying and the SSH.
function runHere(outDir) {
  const home = join(homedir(), 'haven-e2e');
  run('bash', ['-s'], { input: HERE_SETUP, stdio: ['pipe', 'inherit', 'inherit'] });
  run('ditto', [STAGE, home]);
  writeFileSync(join(home, 'run.sh'), guestRunner(fleetEnv()), { mode: 0o755 });
  log('running the harness on this machine');
  const r = spawnSync(join(home, 'run.sh'), [], { stdio: ['ignore', 'inherit', 'inherit'] });
  if (existsSync(join(home, 'out'))) cpSync(join(home, 'out'), outDir, { recursive: true });
  log(`results: ${outDir}`);
  process.exit(r.status ?? 1);
}

async function main() {
  const stamp = new Date().toISOString().replace(/[:.]/g, '-').slice(0, 19);
  const outDir = process.env.QA_OUT || join(ROOT, 'build', `e2e-vm-${stamp}`);
  const cleanups = [];
  const cleanup = () => { while (cleanups.length) { try { cleanups.pop()(); } catch { /* best effort */ } } };
  process.on('exit', cleanup);
  for (const s of ['SIGINT', 'SIGTERM']) process.on(s, () => process.exit(130));

  if (STAGE_ONLY) { build(); stage(); log(`staged in ${STAGE}`); return; }
  cleanups.push(takeHostLock());
  build();
  stage();
  if (HERE) return runHere(outDir);
  const vmCfg = resolveVmConfig(true);
  if (vmCfg.provider !== 'tart') throw new Error('this needs the Tart guest (~/.soren/vm.json: {"provider":"tart",…})');
  const vmLock = await acquireLock('haven e2e', { timeoutMs: vmCfg.lockTimeoutMs, log });
  if (!vmLock.ok) throw Object.assign(new Error('the QA guest stayed busy'), { code: 75 });
  cleanups.push(vmLock.release);
  const { cfg, error } = await ensureHostStartingVm(vmCfg, { log });
  if (error) throw Object.assign(new Error(error), { code: 75 });
  const ssh = (extra = []) => [...sshBaseArgs(cfg), ...extra, target(cfg)];
  const guest = (cmd, opts = {}) => run('ssh', [...ssh(), cmd], opts);

  await rebootGuest(ssh());
  guest('bash -s', { input: GUEST_SETUP, stdio: ['pipe', 'inherit', 'inherit'] });

  log('copying the fleet into the guest');
  const copyIn = await pipe(
    ['tar', ['-C', STAGE, '-cf', '-', '.'], { env: { ...process.env, COPYFILE_DISABLE: '1' } }],
    ['ssh', [...ssh(), 'tar -C "$HOME/haven-e2e" -xf -']],
  );
  if (copyIn.status !== 0) throw new Error(`copying the fleet into the guest failed (${copyIn.status})`);

  const env = fleetEnv();
  guest('cat > haven-e2e/run.sh && chmod +x haven-e2e/run.sh', { input: guestRunner(env), stdio: ['pipe', 'inherit', 'inherit'] });

  const forwards = [];
  if (ANDROID) {
    if (EMU_DOCKER) await bootRemoteEmulator(cleanups, ssh());
    else { await bootEmulator(outDir); cleanups.push(() => adb('emu', 'kill')); }
    for (const p of [EMU_PORT, EMU_PORT + 1]) forwards.push('-R', `127.0.0.1:${p}:127.0.0.1:${p}`);
    forwards.push('-o', 'ExitOnForwardFailure=yes');
  }

  log(`running the harness in the guest (${target(cfg)})`);
  // Async, not spawnSync: the emulator relay (lib/tcp-over-ssh.mjs) lives in this process's event loop and
  // must keep serving adb for the whole run.
  const r = await new Promise((resolve) => {
    const c = spawn('ssh', [...ssh(forwards), RUN_IN_TERMINAL], { stdio: ['ignore', 'inherit', 'inherit'] });
    c.on('close', (status) => resolve({ status }));
    c.on('error', () => resolve({ status: 1 }));
  });

  mkdirSync(outDir, { recursive: true });
  const back = await pipe(
    ['ssh', [...ssh(), 'tar -C "$HOME/haven-e2e/out" -cf - .']],
    ['tar', ['-C', outDir, '-xf', '-']],
  );
  if (back.status !== 0) log(`WARN could not copy the results back: ${back.stderr?.trim()}`);
  const guestHistory = quiet('ssh', [...ssh(), 'cat haven-e2e/repo/build/e2e-history.jsonl 2>/dev/null | tail -1']).stdout?.trim();
  if (guestHistory) {
    const have = existsSync(HISTORY) ? readFileSync(HISTORY, 'utf8') : '';
    if (!have.includes(guestHistory)) appendFileSync(HISTORY, `${guestHistory}\n`);
  }
  log(`results: ${outDir}`);
  process.exit(r.status ?? 1);
}

main().catch((e) => { console.error(`[e2e-vm] ${e.message}`); process.exit(e.code === 75 ? 75 : 1); });
