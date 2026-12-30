# QA — Soren 🦉

Haven's automated QA runs through **Soren**, a pluggable test-suite runner (the
QA counterpart to Rocket — Rocket ships, Soren guards). Soren lives in the shared
tools repo at `_shared/soren/`, not in Haven; Haven plugs in via
[`soren.config.mjs`](../soren.config.mjs) at the repo root.

> *"Nothing gets past the night watch."*

## Run it locally

From the Haven repo root:

```sh
node ../_shared/soren/soren.mjs doctor Haven         # probe toolchain + per-suite readiness
node ../_shared/soren/soren.mjs run    Haven         # run every suite
node ../_shared/soren/soren.mjs run    Haven core    # just the core Rust suite
node ../_shared/soren/soren.mjs run    Haven android # unit + (on-demand emulator) connected
node ../_shared/soren/soren.mjs run    Haven vm-linux  # launch the Linux desktop VM (UTM)
node ../_shared/soren/soren.mjs migrate Haven        # the migration/regression harness only
```

### Local toolchain — what Soren resolves for you

Soren no longer relies on your shell having the Android/VM tools on `PATH`; it
resolves them itself (and `soren doctor Haven` will show each as ✓):

- **JDK 17** — pinned to `/opt/homebrew/opt/openjdk@17` (macOS's `/usr/bin/java`
  is a stub that reports *"Unable to locate a Java Runtime"* — Soren ignores it).
- **Android SDK** — `ANDROID_HOME` defaults to
  `/opt/homebrew/share/android-commandlinetools`; `adb` and `emulator` are taken
  from there and put on the gradle run's `PATH`. Works even when `ANDROID_HOME`
  is unset in your shell.
- **Emulator** — the `android` suite reuses a running emulator if there is one,
  otherwise boots the `haven_phone` AVD headless, waits for `sys.boot_completed`,
  then runs `connectedDebugAndroidTest`. It **leaves the emulator running** for
  faster reruns (set `stopEmulator: true` in the suite to shut it down).
- **UTM** — `utmctl` at `/Applications/UTM.app/Contents/MacOS/utmctl`; the
  `vm-*` suites drive VMs by UUID.
- **iCloud conflict copies** — before every cargo / gradle / xcodebuild run,
  Soren sweeps *every* `"<name> <N>.<ext>"` conflict copy (not just `" 2.*"`),
  including `.rlib` in `target/` and `.dex` in `build/`, aside to `*.soren-dup`
  (reversible — never a delete). This is the #1 build-reliability fix on this
  iCloud-synced tree.

`run`/`ci` exit non-zero on any failure. `ci` also writes `soren-junit.xml` +
`soren-results.json`. If you've linked Soren onto your PATH (`cd _shared/soren &&
npm link`), it's just `soren run Haven`.

## The suites

| suite | type | covers | needs |
|---|---|---|---|
| `core` | cargo | the whole Rust workspace — `haven-p2p`, `haven-ffi` (**incl. the FFI migration harness**), `haven-net`, `haven-relay`, `haven-s3`, `demo` (`cargo test --workspace`) | Rust toolchain (the runner bakes in the Homebrew-rustup PATH fix) |
| `migrate` | cargo | the `haven_ffi` package alone — the upgrade/migration regression harness | Rust toolchain |
| `ios` | xcodebuild-test | the `Haven` scheme's tests (HavenUITests) on an iOS simulator | macOS + Xcode + a simulator |
| `ui-ipad` | xcodebuild-test | the same HavenUITests on a dedicated iOS 26.5 iPad simulator (shut down after) | macOS + Xcode + that simulator |
| `ui-mac` | xcodebuild-test | `HavenMacUITests` against **HavenMacUITestHost** (`com.blaineam.kith.uitesthost` — never the personal `com.blaineam.kith`, never the fleet's `qa.stub`) | macOS + Xcode; the runner's one-time Accessibility approval |
| `apple-unit` | cmd (`Scripts/apple-unit-cov.mjs`) | `HavenMacUnitTests` — **hosted** unit tests of the FFI-backed Apple stores (FeedStore, SharedStore, MediaStore, RelayMailboxStore, SelfSync, HistoryHandoff, CallManager signalling, the qa-cmd driver) running *inside* HavenMacUITestHost against the real HavenFFI macOS slice. No simulator, no UI automation, no network. Prints hosted line coverage of `apple/HavenApp` + `apple/Shared` | macOS + Xcode |
| `ui-watch` | xcodebuild-test | `HavenWatchUITests` against HavenWatch's DEBUG demo, on a dedicated watchOS 26.5 simulator (shut down after) | macOS + Xcode + that simulator |
| `macos` | xcodebuild-test | the native `HavenMac` scheme, macOS destination | macOS + Xcode |
| `android` | gradle | `testDebugUnitTest` always; `connectedDebugAndroidTest` after reusing/booting the `haven_phone` AVD (skipped, never hung, if it can't boot) | JDK 17, Android SDK/NDK, the Rust `.so` from `android/build-rust.sh` |
| `desktop` | cargo | the Tauri Rust side (`desktop/src-tauri`) | Rust + (Linux) the WebKitGTK build deps |
| `desktop-ui` | node-check | `desktop/ui/app.js` syntax gate | node |
| `desktop-ui-test` | cmd | desktop web-UI logic: the i18n tables and pure helpers (`desktop/ui/ui.test.mjs`) **and the whole of `app.js` run against a stub DOM + a fake Tauri backend** (`desktop/ui-test/`: boot, tabs, feed, DMs, stories, circles, every settings sheet, onboarding/terms, deep links, calls over a fake WebRTC stack). No browser, no network | node |
| `desktop-cov` | cmd | own-code line coverage of the desktop client as `soren-coverage:` lines — Rust `src-tauri/src` (instrumented `cargo test --lib`, Xcode llvm-cov; test modules and `#[cfg(test)]` items excluded) and `ui/app.js` (node coverage, code lines only). Heavy: a full instrumented build, so run it through `buildq` | Rust + Xcode command-line tools + node |
| `web-push-sw` | cmd | the web client's service worker, offline (`web-client/sw.test.mjs`) | node |
| `web-client-browser` | cmd | **the web client in a real headless browser** against a native engine hosting a real relay (`Scripts/web-smoke.mjs` → `web-client/smoke/engine.mjs` + `media.mjs`): linking, posts and media both ways, storage at rest, video and voice playback under the page's security policy, carousels, the media viewer, story swipes, songs. CI runs the same in Chromium and WebKit (`web-client.yml`). Run through `buildq` | Rust, wasm-bindgen (the lockfile's version), a wasm clang, Playwright with its browser |
| `fabric` | cargo | Path proxy + WebSocket hairpin + Haven-first DERP policy (`haven-net` integration) | Rust |
| `vm-linux` | utm | **launches** the `haven-linux` UTM VM and confirms it reaches `started` (reuses an already-running VM) | UTM + the VM present |
| `vm-windows` | utm | **launches** the `Windows` UTM VM and confirms `started` | UTM + the VM present |
| `e2e` | cmd | **full cross-device E2E with perf gates** — see below | DEBUG builds of all four clients |
| `qa-harness` | cmd | the e2e harness's own unit tests — the dump-channel freshness decision (`Scripts/lib/dump-freshness.mjs`), the one part of the harness that can *invent* a failure, plus the step decisions (`e2e-steps.mjs`, `multirelay.mjs`) | node (no fleet) |

### UI-test mode (`-UITestMode`, `-UITestReset`)

The screen-by-screen UI tests launch with `-UITestMode -UITestReset` (see
`apple/Shared/UITestMode.swift`). Both are compiled out of Release builds. `-UITestMode` implies
`HAVEN_DEMO` + `HAVEN_NO_NET` + `HAVEN_SKIP_ONBOARDING` and turns animations off;
`-UITestReset` wipes the app's own container, preferences and data-protection keychain items before
any store reads them — only on a simulator or in the `.uitesthost` Mac bundle, never anywhere else —
so every launch starts from the same seeded demo cast. `-UITestOnboarding` keeps the mode but leaves
onboarding in (the first-run test). On the Watch, `-UITestMode` turns on the DEBUG demo, where a
reply or reaction echoes locally instead of going to WCSession.

### The `ios` suite is hermetic (`HAVEN_NO_NET`)

`HavenUITests` launches the app with `HAVEN_NO_NET=1`, which means **this process talks to nothing**
— no iroh node, no relay HTTP, no Multipeer, no push, no S3. The flag is read once in
`apple/Shared/OfflineGate.swift` (`HavenNet.offline`) and enforced at the transports, not only at
startup, because the timers that drive the contact fan-out are re-armed on every foreground
transition and never pass a launch-time guard.

This matters because the simulator carries a **real keychain-backed identity** (the suite signs with
a team on purpose — see the note at the top of `HavenUITests.swift`), and relay records persist in
its container. Before the transports were gated, a run greeted whatever was on the network and could
take an inbound connection request from a stranger mid-test, which surfaced as a flaky Activity
ordering assertion. If you are adding an outbound transport to the Apple app, gate it on
`HavenNet.offline` at its own entry point.

To confirm a run is silent, stream the app's diagnostic channel while the suite runs:

```
xcrun simctl spawn <udid> log stream --predicate 'subsystem == "com.blaineam.haven.diag"'
```

`http-put`, `fan-out` and `hello claim` lines mean something is not gated.

### The `apple-unit` suite (hosted macOS unit tests)

`apple/HavenMacUnitTests` is an XCTest bundle **hosted by `HavenMacUITestHost`**: the stores
(`FeedStore.shared`, `SharedStore`, `MediaStore.shared`, …) are process singletons over the real
HavenFFI engine, so they can only be tested inside the app process. The scheme launches the host
with `HAVEN_NO_NET=1`, `HAVEN_SKIP_ONBOARDING=1` and `HAVEN_UI_TEST_RESET=1` (a wiped container,
no demo cast), and the host refuses to run under any bundle id that does not end in `.uitesthost`.

* **Friends are real engines.** `Peer` (in `Harness.swift`) is a second `HavenSocial` identity that
  befriends the store through the real approval path, authors sealed posts and replays them in —
  the way core's net tests do — so the receive path is exercised with real crypto.
* **Frames go in through a DEBUG seam.** `FeedStore.deliverFrameForTesting` hands the inbound
  dispatcher a `[type][payload]` frame exactly as a transport would.
* **The wire is faked, not skipped.** `FakeWire` is an in-memory relay and S3 bucket behind
  `HavenHTTP`'s DEBUG test transport. A test that wants the relay/bucket lanes calls
  `FakeWire.shared.install()`, which opens ONLY the HTTP lane (`HavenNet.testHTTPLane`; the
  relay/S3 primitives consult `HavenNet.httpOffline`). iroh, Multipeer, push and tunnels keep
  refusing on `HavenNet.offline`, and the test transport answers any other host with 503.
* **The machine's mood is pinned.** `ThermalPolicy.testPinned` makes a hot or Low-Power-Mode Mac
  look nominal, so the handoff/self-sync/serve gates behave the same everywhere.
* **Coverage** needs the host to write its `.profraw` outside the container, which the host's
  entitlements allow for build-output roots only (`/private/tmp/`, `~/Library/Developer/Xcode/DerivedData/`).
  Xcode's own coverage archive is unreadable to `xccov` for a sandboxed host, so the suite is a `cmd`
  suite: `Scripts/apple-unit-cov.mjs` runs the tests, then takes the profile the test bundle flushed
  (`CoverageHook.c` via `CoverageFlusher`), trims the buffer's trailing padding to the length its header
  describes (`llvm-profdata` rejects the padding as a second, bad-magic profile), merges it with
  Xcode.app's `llvm-profdata`, and reads per-file lines with `llvm-cov export` against the built host.
  `HAVEN_COV_SKIP_RUN=1` re-reads the last profile; `HAVEN_COV_FILES=1` / `HAVEN_COV_AREA=FeedStore,SharedStore`
  list files. **Peers need distinct seed bytes across the whole bundle** (`Peer(byte:)` — `grep` before
  picking one): two tests that share a byte share a contact, and "a stranger's hello" stops being strange.

Run it with `node _shared/soren/soren.mjs run Haven apple-unit` (through `buildq`).

### The other two clients

Same contract, same reason, one flag each — and the same rule for a new transport: gate it at its
own entry point, not at whatever starts it.

| client | flag | read by | honoured in release? |
|---|---|---|---|
| Apple | `HAVEN_NO_NET=1` (process env) | `apple/Shared/OfflineGate.swift` → `HavenNet.offline` | yes |
| Android | `haven_no_net` (launch-intent extra, or the test runner) | `core/OfflineGate.kt` → `HavenOffline.enabled` | **no** |
| desktop | `HAVEN_NO_NET=1` (process env; `HAVEN_DEMO=1` implies it) | `core/haven-client/src/netgate.rs` → `netgate::offline()` | **no** |

Android and desktop stay debug-only on purpose. iOS reads a process environment variable nothing
outside the harness can set; Android reads an Intent extra on an **exported** activity, which any
app on the device can put there, and a desktop inherits its environment from a shell or session
manager. A shipping build that a third party (or a stray export) could leave permanently silent is a
worse bug than the one the flag closes.

`connectedDebugAndroidTest` is hermetic **by default**: `HavenTestRunner` arms the gate in
`onCreate`, before `HavenApplication` can schedule its periodic `SyncWorker` mailbox poll. Pass
`-e haven_no_net false` for a run that genuinely wants the wire.

To confirm an Android run is silent, watch logcat across a launch:

```
adb logcat -v time | grep -E "HavenNet|HavenOffline|NearbyTransport|Presign|Moderation"
```

`node started`, `discovery published`, `uploadEvent`, `hello mailbox-put`, `hello claim` and
`mailbox http-list` all mean something is not gated. A gated run prints one line:
`HavenOffline: offline: this process talks to nothing`.

## Full cross-device E2E (`soren run Haven e2e`)

`Scripts/qa-e2e-full.mjs` assembles the whole fleet — iOS Simulator + Android
emulator + the isolated **HavenStub** (relay host *and* the "friend" account B)
+ Tauri desktop, the last three linked to the iOS identity (account A) — then
exercises every in-app action and asserts convergence on **every** device:

profile edit · circle create + invite · membership · text/photo/video posts ·
story + caption · file post · music card · DMs both directions (+ own-device
echo) · reactions from two devices · comments — plus the **media-blob gate**:
the post's media must actually be present (not just the event) on every device.

The **call matrix** runs every caller × answerer pair (each platform dials the
stub *and* answers a stub-originated call). Per pair: the callee rings, the ring
**survives early media** — asserted as `ringing == true` *and* `in_call != true`,
both halves, so a callee that never rang cannot pass it for free — accept clears
the ring, the caller goes live on the **ACCEPT** (never on transport), and the
hangup ends the call on every device.

Every step records propagation latency (author → each device) against budgets
(`E2E_BUDGET_TEXT` 30s, `E2E_BUDGET_MEDIA_EVENT` 45s, `E2E_BUDGET_MEDIA_BLOB`
120s), and each run appends to `build/e2e-history.jsonl` — a step that gets
**>2× slower** than the previous run fails the suite even inside budget, so
performance regressions are caught the same day they land.

Safety: the mac leg is **always** `com.blaineam.kith.qa.stub` under
`HOME=/tmp/haven-mac-stub-home`; the desktop leg always uses the `qa-matrix`
data dir. The personal account, container, and daily-driver desktop data root
are never touched, and the script refuses to run otherwise.

**No harness process touches the stub's sandbox container.** macOS App Data protection forbids any
other app (Terminal, node, an agent) from reading or writing `~/Library/Containers/<other app>`
without "access data from other apps" / Full Disk Access, and the fleet must never need those
grants. So the stub is built with `-D HAVEN_QA_STUB` (`Scripts/qa-e2e-build-stub.sh` only — no
scheme, configuration or `project.yml` carries it) and its entitlements add one
`com.apple.security.temporary-exception.files.home-relative-path.read-write` entry for
`/Library/Application Support/HavenQA/`. In that build — and only there:

| What | Where |
|---|---|
| `qa-cmd.json`, `qa-dump.json`, `qa-account-{hex,seed}.txt`, `qa-device-hex.txt`, `qa-my-bundle.bin`, `qa-peer-bundle.bin`, `qa-authorize-members.txt`, staged media | `~/Library/Application Support/HavenQA/stub/` (`QaFiles.dir`, `apple/HavenApp/QaFiles.swift`) |
| hosted relay store (`haven-relay-store/`, read by `multirelay`/`relayhistory`) | `~/Library/Application Support/HavenQA/stub/haven-relay-store` |
| relay host on + fixed relay token | launch arguments (`-haven.relay.host.enabled YES -haven.relay.httpToken …`, NSArgumentDomain) — no `defaults write` |
| hermetic wipe of feed / media / seen-set / self-sync blob / **preferences** | the stub wipes its OWN container at launch when started with `HAVEN_QA_STUB_RESET=1` (the bootstrap sets it on a fresh run); it refuses under any bundle id but `*.qa.stub` |

The bootstrap wipes `HavenQA/stub/` itself, then stages A's bundle there before the stub's launch.
`QaFiles` and every call site are inside `#if DEBUG`, and the stub paths inside `#if HAVEN_QA_STUB`,
so Release HavenMac / iOS / TestFlight binaries and `Haven.macOS*.entitlements` are unchanged. The
other legs never needed another app's container: the iOS sim's data is under `~/Library/Developer`,
the desktop leg's `qa-matrix` dir and `HAVEN_QA_SEED_FILE` are plain files, Android goes over adb.

Every read is also checked for **dump-channel freshness** — a leg whose dump file has stopped being
rewritten is named as a dead channel instead of being scored as a delivery failure. See
[Dump-channel freshness](#dump-channel-freshness--the-harness-will-not-believe-a-stale-dump) below;
it is the fix for a class of false result that has twice been misread as a product regression.

Subsets + reuse: `E2E_STEPS=post,dm node Scripts/qa-e2e-full.mjs`,
`E2E_BOOTSTRAP=skip` to reuse a hot fleet, `E2E_KILL=1` to tear down after. `E2E_ANDROID=0` leaves
the emulator untouched and runs without the android leg (for a wedged shared emulator whose adbd
no longer answers — the bootstrap's adb calls have no timeout; the harness's own are capped at
`E2E_ADB_TIMEOUT_MS`, 60 s).

Default step order: `newfriend,profile,circle,post,story,file,music,dm,relayfirst,progress,audience,call,
screenshare,callgate,react,comment,media,satellite,launch,responsive,invite_offline,multirelay`. Steps that need
the circle shared with B create it themselves, so `E2E_STEPS=relayfirst` works on its own.

### e2e in the QA guest

`node Scripts/qa-e2e-vm.mjs` runs the same fleet in the Tart macOS guest named in `~/.soren/vm.json`,
so the stub and desktop windows, the call audio, ports 8674/8675 and the test load stay off the Mac
you are working on. It takes the same `E2E_*` variables, plus `E2E_VM_SKIP_BUILD=1` to reuse the
last builds. Results are copied back to `build/e2e-vm-<time>/`; its latency history is kept apart in
`build/e2e-history-vm.jsonl`, because guest and host timings are not comparable.

| Runs in the guest | Runs elsewhere | Stays on the Mac |
|---|---|---|
| harness, iOS Simulator, macOS HavenStub (relay + friend), Tauri desktop, `haven-relay` | the Android emulator: a headless x86_64 container on a Docker host with KVM (Hank's `docker/android-emulator`) | the builds (the guest has no cargo, Gradle or Xcode project tooling) and an SSH relay that carries loopback bytes |

The emulator (`emulator-5600`, cold-booted per run) is reached through an SSH tunnel to the Docker
host, then an SSH reverse tunnel into the guest, loopback on every hop, so adb is never exposed on a
network. Name the Docker host with `E2E_EMU_DOCKER=ssh://host` or `"emulatorDocker"` in
`~/.soren/vm.json`; without one the emulator is cold-booted on this Mac as before (`E2E_ANDROID=0` skips
it). Pick emulator ports nothing else holds on that host (if the console port is taken adb reports the
device `offline`). Running from a worktree: set `SOREN_SHARED` to the shared-tooling checkout. The stub
copy is re-signed ad hoc without the entitlements that need a provisioning profile. The guest is
rebooted at the start of every run: a run with the simulator can leave its virtual sound device stuck.
The guest's QA simulator is erased too, because reinstalling the app there did not remove its old relays.

**Android launch budget.** `E2E_BUDGET_LAUNCH_ANDROID` is 8 s for an emulator drawn by hardware on this Mac. With a Docker-host emulator (`emulatorDocker`) the guest runner defaults it to 22 s: that container draws every frame in software and measured 10.6-17.6 s across runs. An explicit value wins.

**Android satellite lane on an x86_64 emulator.** The bundled AV1 encoder exists only for arm64 and armv7, so an x86_64 emulator cannot mint a preview and the three `satellite … (android→)` preview checks are scored SKIPPED, with the encoder's own log line as the reason. Only that evidence skips them: any other reason for a missing preview stays RED, and `satellite post event` and `full photo completes on return` still run (the photo must still arrive in full when the link returns).

**TURN for calls with the Docker-host emulator.** WebRTC media is UDP, and the only path from that emulator to the guest is the TCP tunnel, so without help ICE between the emulator and the guest stub cannot connect and the Android-to-stub `screenshare` steps cannot pass (the Android sender captures frames, the stub decodes none). The route is a TURN server on the Docker host that both sides can reach: a second, isolated `haven-relay` container (`haven-turn-qa` on `fort`: its own throwaway circle and identity, loopback-only HTTP, no tunnel, DERP or proxy, auto-update off) that publishes only UDP 3479 and advertises `turn:10.0.0.10:3479`. The production relay on 3478 is untouched. Setup, once per Docker host: put a random 32-hex secret in the container's `/data/turn_token`, start it with `--turn --turn-bind 0.0.0.0:3479 --turn-public-ip <host LAN ip> --turn-url turn:<host LAN ip>:3479 --no-derp --no-proxy --auto-update off`, and record the URL as `"turnUrl"` in `~/.soren/vm.json` and the secret in `~/.soren/turn-qa-secret` (mode 0600). `qa-e2e-vm.mjs` then mints 24 h credentials on the host (`Scripts/lib/turn-creds.mjs`, same format as `haven_net::mint_credentials`; a vector is pinned in both languages), so the secret never enters the guest, and passes `E2E_TURN_URL/USER/PASS`. The `screenshare` step sends the DEBUG qa op `ice_override` to Android and the stub (it sets the same fabric TURN prefs a relay announce would) and clears it afterwards, so no other step sees it. `E2E_TURN=0` turns it off.

**Silent guest.** Start it as `tart run --no-graphics --no-audio soren27`: no audio is passed to the
Mac's speakers or microphone. Calls need an input device, so the guest carries a loopback driver
(BlackHole 2ch, built from source at tag v0.7.1 and installed in `/Library/Audio/Plug-Ins/HAL`; the
guest accepts it ad hoc signed).

One-time guest setup:

- `~/e2e-tools/bin/node` and `~/e2e-tools/platform-tools/` (copy them from the Mac)
- ffmpeg at `/opt/homebrew/opt/ffmpeg` (copy it and its Homebrew dependencies)
- an iOS Simulator runtime: `xcodebuild -downloadPlatform iOS`
- microphone access for Terminal, which calls need. The harness is started from Terminal because a
  process started over SSH is refused the microphone without being asked. Boot the guest with a window
  (`tart stop soren27`, then `tart run soren27`), start a run, and click Allow once. Until then a run
  that includes calls stops with exit 75

### e2e on GitHub

The same suite, by the same command, on GitHub's free runners (`.github/workflows/fleet.yml`). A throwaway machine is its own clean
guest, so `qa-e2e-vm.mjs` runs the harness right there (`E2E_WHERE=here`, the default when `SOREN_VM=0`) instead of copying the
fleet into the Tart guest. Harness, steps, budgets and verdicts are the ones used on the Mac.

| Job | Machine | What it does |
|---|---|---|
| `apk` | Linux | the Android debug app |
| `apple` | macOS | `qa-e2e-vm.mjs --stage DIR`: the iPhone simulator app, the Mac stub, the desktop app and the relay, signed ad hoc. The Rust programs are kept between runs while `core/` and `desktop/` don't change |
| `phone` | Linux with KVM | the Android emulator (port 5584) and a TURN server for calls |
| `fleet` | macOS | the iPhone simulator, the stub, the desktop app and the harness |

`phone` and `fleet` are joined by Ark's `peer` action for the length of the run (its `soren/docs/devices.md` says how, and why that is
safe in a public repository). adb and TURN are loopback ports on the Mac, as they are with the Docker host at home: the emulator reaches
the relay and the TURN server through `adb reverse`.

**Shares.** `soren ci Haven e2e --shard K/N` runs one of N even shares, each with a fleet of its own. The pieces are in
`soren.config.mjs` (`e2e.split`): steps that build on each other stay together, and `Scripts/lib/e2e-split.test.mjs` fails when a step
of the harness is in no piece.

Every account, key and credential is made inside the run. Nothing there is signed with a real identity, and no secret is used.

### Relay-first, new friends, screen share, call gate, audience, launch, responsiveness

Pure decisions for these steps live in `Scripts/lib/e2e-steps.mjs` (unit-tested, soren `qa-harness`).
Every budget below is env-tunable and every timing lands in `build/e2e-history.jsonl`.
With the Android leg on, the run dir also gets `android-logcat-final.txt` (rewritten with every report;
the logcat ring is enlarged to 16 MB at boot) and `android-logcat-before-screenshare.txt` (the
screenshare step clears logcat).

| Step | What it proves |
|---|---|
| `relayfirst` | iOS posts a distinct photo + video to the shared circle. Media present on every leg (blob budget); B's `received_via_relay` grew and `received_via_direct` did not; no account-A device streamed to a friend (`served_direct_friend(_bytes)` Δ 0); `broadcast_before_enqueue == 0` over ≥2 checked posts; `pending_media_uploads` went up (or `authored_refs_enqueued` grew) and drains to 0. A red serve line prints `served_direct_friend_by_role` / `_by_why` / `_recent` — which blobs (content, thumb, preview, poster, original, unresolved) streamed and why no hint answered them. **Gate sub-check:** `heavy_work_override` on iOS+Android → B's `media_ask` is declined (`last_decline` contains `forced=qa`), nothing streamed or hinted; lifted → the next ask gets a relay hint, still no stream. |
| `newfriend` | Runs first; the bootstrap is told `E2E_PREFRIEND=0` (no bundle exchange, no relay pre-authorization, iOS not pre-wired to B's relay). B (relay host) mints a ticketed link, iOS accepts and posts text + photo BEFORE approval, B's approval is held `E2E_NF_HOLD_MS` (20s). From approval: friends on both sides (`E2E_BUDGET_NF_FRIEND` 20s), the pre-approval text (`_NF_TEXT` 20s) and photo (blob) reach B, B's first text (`_NF_INVITER_TEXT` 30s) and photo reach iOS, iOS's DM reaches B (`_NF_DM` 30s). The 403s must have been absorbed as `pendingEnrollment` (`relay_backoff.pending_enrollment_refusals > 0`) with `peak_backoff_ms ≤ E2E_NF_MAX_BACKOFF` (30s). Afterwards the harness authorizes `members.txt` on the stub, restoring the baseline. |
| `screenshare` | Android calls the stub (the only cross-account pair the emulator has; the stub runs the same Apple WebRTC routing as iOS). REAL MediaProjection consent, driven with `uiautomator dump` + `input tap` (`PROJECT_MEDIA` appop reset to default first). Sub-cases: **deny** (no screen track on the peer, call + camera intact, no `mediaProjection` FGS type in `dumpsys activity services`, app alive); **entire screen** (Android FGS-ready before capture, sender params applied, frames captured, capture ≤1280; peer `call.remote_tracks[*].screen` routed by stream id `screen`, frames decoded > 0 and flowing — over a 10s window with the DEBUG `screen_perturb` op repainting a counter every 200ms (capture only emits frames when pixels change, so a still call screen used to fail with nothing wrong), android `screen_share.frames_captured` must grow by ≥5 (else RED *capture stalled*) and the peer's `frames_decoded` by ≥50% of that (else RED *not delivered*), and a sender pid change in the window is RED *sender died* (a crash, not a stall); no SKIP path, decision in `Scripts/lib/screenshare-flow.mjs` (`node --test`), ≤1280, camera slot a distinct track; stop removes it); **again** (a fresh consent is prompted — tokens are single-use — and works); **single app** — picks Haven itself in the chooser, which only works because consent runs in its own task (`ScreenShareConsentActivity`; from MainActivity's `singleTask` task the relaunch destroyed the chooser → `denied(0)`) (SKIPPED with the reason if the chooser has no such option). Logcat `HavenScreenShare`: FGS-ready before every capture, no `start failed`/SecurityException. The Android pid must be the same at the start and end of the step (a mid-share crash restarts the app and otherwise surfaces only as cascading stop/consent REDs); on a change the `crash` log buffer is quoted. Budget `E2E_BUDGET_SHARE_FRAME` (20s). |
| `callgate` | A real iOS↔stub call closes iOS's heavy-work gate (`heavy_work.reason` contains `haven-call`, `_GATE_CLOSE` 10s). Mid-call iOS posts a photo: B still gets it via the relay, iOS's relay uploads still land, a direct `media_ask` from B is declined for the call, nothing streams, `missing_media_fetches` does not move (`E2E_CALLGATE_WINDOW` 15s). Hangup lifts the gate within `_GATE_LIFT` (5s) — asserted as "reason no longer contains `haven-call`", because the simulator's thermal state mirrors the host — and `pending_media_uploads` drains. |
| `progress` | Uses the "Progress fields" below. iOS posts a video into its active (shared) circle: its `sync_badge_history` (the pill's own transition log, not harness samples — an upload can start and finish between two dumps) must show, since the post, an entry `syncing`/`retrying` with `pending ≥ 1` followed by a last entry `synced`/0. On the stub and Android: every `media_transfers` `got` series for the post's refs is non-decreasing, the media lands (blob budget) and leaves `media_transfers`, `media_received_count` moves by at least 1 and at most the post's blobs and never again 18 s later, `media_wanted_count` returns to its pre-step value, and no ref ever appears in `media_gave_up` while its bytes were still arriving. |
| `audience` | iOS DMs B and posts to the circle: the DM lands only in B's thread keyed by A and never in any circle feed on any leg; the circle post reaches every member device. |
| `launch` | iOS terminated; B + desktop post 3 texts + 1 photo across the active and default circles; relaunch. `launch.first_feed_rendered_ms` (since process start) ≤ `E2E_BUDGET_LAUNCH_IOS` 5s, all 3 texts within `_CATCHUP` 15s of relaunch, the active circle's first ingest precedes the others (Apple remembers the active circle per account across launches — Android always has — and the first mailbox pass pulls it alone first), the feed paint does not wait on the DM warm (`dm_warmup_done_ms` is null when there were no DM threads to warm), first mailbox pass ≤ `_MAILBOX_PASS`. Android force-stop/start: first feed ≤ `_LAUNCH_ANDROID` 8s. |
| `responsive` | Needs the `perf` fields and `react_latency` (below). Absent → FAIL (`E2E_REQUIRE_PERF=0` downgrades that to SKIPPED for an older build; the soren `e2e` suite pins it to 1). Each react's latency is `react_latency.publishedMs` (`-1` = never published = fail). `perf_reset`, then a burst from B + desktop (2 videos, 20 texts, 1 photo) while iOS reacts 5× at 2s spacing: no MediaStore work on main, stall max < 250 ms and ≤ 3 stalls, engine user-wait p95 < 300 ms, each react < 500 ms, persist exports ≤ burst/2.5s + 2, and none during 60s idle (a red prints `perf.persistReasons` and `perf.engineDirtiedBy`). |

Dump fields behind them (DEBUG builds only, like the rest of the driver): `relay_first`
(served_direct_friend/_bytes/_own, relay_hints_sent/_deferred, serve_declined + last_decline,
received_via_relay/_direct, media_requests_from_friends, relay_uploads_landed, missing_media_fetches,
authored_refs_enqueued, authored_media_posts_checked, broadcast_before_enqueue — Apple, Android,
desktop; plus served_direct_friend_by_role {content|thumb|preview|poster|original|unresolved|cached: n},
served_direct_friend_by_why {circle-unresolved|circle-has-no-relay|hints-exhausted|
not-on-relay-nor-queued|other: n} and served_direct_friend_recent [{ref, role, why, at_ms}] ≤ 20 —
Apple, Android; probe_full_gets + holder_marked_on_fetch — desktop, asserted by `relayhistory`:
recovered media is ledgered at download and the next backfill tick re-downloads none of it; Apple and
Android count the same in `relay_stats` per relay as `probeGet` next to `headOk`/`headMiss`/`headRefused`/
`headUnsupported`/`headFail`), `heavy_work` {suspended, friend_serving, reason, forced} (Apple, Android),
`pending_media_uploads`, `contacts`, `pending_connections`, `circle_relays`, `relay_backoff`
{relays[{relay, fails, backoff_until_ms, reason}], peak_backoff_ms, pending_enrollment,
pending_enrollment_refusals} (Apple; Android has the pending-enrollment half), `launch`
{process_start_ms, first_feed_rendered_ms, dm_warmup_done_ms, first_mailbox_pass_ms,
circle_first_ingest_ms} (Apple; Android first_feed_rendered_ms), `call.remote_tracks`
{peer: {camera, screen: {track_id, stream_ids, frames_decoded, width, height}}} (Apple), and
`screen_share` {state, consent_result, consent_attempts, attempts, fgs_ready, fgs_ready_ms,
fgs_ready_before_capture, capture_w/h, frames_captured, sender_params_ok, encoders, start_error}
(Android), and `media_gave_up` (refs shown "No longer available", Apple + Android, next to the
progress fields). The relayfirst media-pending counter is `pending_media_uploads` (blobs) —
distinct from `sync_badge.pending_user_uploads` (events).

### multirelay — friends who each run their own relay

The fleet above has ONE relay. `multirelay` (default-on, LAST in the step order because it re-points
A's default relay and takes relays down on purpose) adds two headless `haven-relay` CLI instances
built from the worktree (`cargo build -p haven-relay`) and proves that friends who each operate
their own relay interoperate without colliding:

| relay | operator | how it gets there |
|---|---|---|
| **R_A** | account A (iOS) | `haven-relay run --link <A's relay_link>` → iOS `add_relay` with the printed interface JSON for C_A + C_S + C_R, **as A's default** |
| **R_B** | account B | the stub's in-app relay, unchanged (toggled off/on with `host_relay`) |
| **R_C** | account B (a second relay) | `haven-relay run --link <B's relay_link>` → stub `add_relay` for C_S only |

Circles: C_S (A+B, shared), C_A (A only), C_B (B only), C_R (A+B, used only for the removal check).
Each CLI relay gets its own data dir under `OUT/relays/`, its own `HAVEN_RELAY_SEED` (random per
run), its own token and `--no-tunnel --no-derp --no-turn --no-proxy`. There is deliberately **no
`--peer`** between them — friends don't hand-configure each other's relay ids; siblings are taught
by the members (B's in-app host teaches every relay of a shared circle about the others) and that
path is what the mesh checks exercise. Each binds **loopback only** on an internal port (`E2E_MR_PORT_BASE`+10000; default 18684/18685/18686)
behind the **counting proxy** `Scripts/qa-relay-proxy.mjs`, whose public ports (8684 R_A, 8685
R_C, 8686 R_A after its move, control 8689) are what clients are told via `--http-url`. The step
refuses to start if any of those ports is already listening, never uses 8674/8675/3340/3478 (the
stub's — and the user's own relay's — defaults), logs `pgrep -fl haven-relay` first and only ever
kills the pids it spawned (`OUT/relay-*.pid`; teardown runs from `finish()`, FAIL-FAST and the
process `exit` hook). The proxy exits by itself when the harness does.

Why a proxy: **a relay writes no logs — there is no opt-in** (see the relay README), and a relay
that is down cannot count anything. The proxy counts requests per public port (timestamps + status
codes only), can throttle a door so a reader is caught mid-download, and keeps answering the TCP
connect after the relay behind it dies, then drops the socket — which is exactly what a client sees
from a relay dying mid-flight.

What it asserts (every timing lands in `build/e2e-history.jsonl`):

1. **Separation** — every relay has its own node id, token and port; A's C_A posts land on R_A,
   B's C_B posts on R_B, C_S on R_A + R_C + R_B (dual-write or mesh); no MAILBOX of C_B on R_A/R_C
   and none of C_A on R_C (store dirs are read directly). **Media scope:** no blob, window or scope
   marker of B's private photo on R_A and none of A's private photo on R_B/R_C — scored once the shared
   circle has meshed everywhere and again after the mesh checks (docs/RELAY-AND-DEPLOY.md ▸ Media
   scope). B's private photo may sit on R_C: B's relay link authorizes all of B's circles, so R_C
   serves C_B; every client's `relay_stats` rows are **correctly
   attributed** (each relay's token fingerprint and ports, nothing crossed) and A's list still holds
   R_B after R_A's announce. **Collision sub-check:** a second relay pointed at R_A's internal port —
   on `0.0.0.0` and on `127.0.0.1` — must exit non-zero naming the port. (Darwin lets a
   specific-address listener and a wildcard listener share a port; `httprelay::serve` now probes for
   that overlap and refuses — before, both relays came up and split the traffic silently.)
2. **Cross-relay reading** — B reads A's C_S photo, A reads B's; B's `getOk` on R_A/R_C and A's on
   R_B/R_C grow; B receives relay-first (`received_via_direct` Δ 0) and nobody streams directly.
3. **Enrollment isolation** — per relay: unsigned → 401, wrong token → 401, a validly signed
   stranger (real token, random node key — `strangerAuth` in `Scripts/lib/multirelay.mjs`) → 403 for
   LIST/GET/PUT, and nothing it PUT reaches a store. A may PUT its own `haven/self/<A>/…` on R_A
   (control) but gets 403 writing or listing `haven/self/<B>/…` on R_B (`relay_probe`, signed by the
   app's own signer). Removing B from C_R must turn B's LIST of C_R on R_A into 403 within
   `E2E_MR_BUDGET_REVOKE`.
4. **Mesh** — a fresh sentinel key planted in C_S on R_C crosses to R_A once a member has taught
   them to each other (`E2E_MR_BUDGET_MESH_HOST`, the host teaches on its ≥5-min mesh tick); one
   back-dated past the TTL never does; R_A and R_C converge on the same C_S event set; over a quiet
   window (`E2E_MR_QUIET_MS`) no relay gains a C_S envelope that existed on NO relay when the window
   opened (a late mesh arrival is convergence, a new key is a re-seal mint); no client shows a
   duplicate post. Finally R_C restarts
   with the **QA GC clock** (below) and a real sweep deletes its idle keys; for two mesh cycles no
   swept key may sit on R_C older than the TTL (a sibling handing back an expired key).
5. **Reliability** — R_B off (stub `host_relay` false) while A posts: B still gets it, R_B backfills
   when it is back, no duplicate. R_A's door is throttled (`E2E_MR_THROTTLE_BPS`), A posts a noisy
   8 s 720p video, R_A is SIGKILLed while a reader has a GET in flight (reported SKIPPED if no reader
   fetched from R_A); every reader completes with a never-decreasing progress series. R_A restarts on
   a NEW port (same seed + data dir): iOS and B learn the new URL (`E2E_MR_BUDGET_REANNOUNCE`), A
   writes there with no backoff left, and the old door goes quiet. R_C restarts with a rotated
   `http_token`: iOS and B converge on the new token fingerprint (`E2E_MR_BUDGET_TOKEN`) and B's next
   C_S post lands on R_C and reaches A.
6. **No thundering herd** — while R_A is down (`E2E_MR_DOWN_MS`, 120 s), the whole fleet's requests
   against it, after a 15 s settle, stay ≤ `E2E_MR_DOWN_MAX_PER_MIN` (60/min) and do not climb from
   the first half of the window to the second (a climb counts once the second half runs at ≥ half
   the cap — readers failing over one by one at a few requests a minute is not a stampede).

**QA GC clock (DEBUG `haven-relay` only).** `HAVEN_RELAY_QA_MAILBOX_TTL_SECS`,
`HAVEN_RELAY_QA_GC_GRACE_SECS` and `HAVEN_RELAY_QA_GC_INTERVAL_SECS` shorten the mailbox TTL, the
first-enable grace (48 h) and the sweep interval (1 h) so a real sweep can be watched inside one
run. A release build compiles them out; a shortened clock prints a warning at start.

Driver ops added for it (DEBUG, Apple unless noted): `relay_link` (→ dump `relay_link`; Android
too, per circle), `add_relay` `{"relay": <node hex | interface JSON>, "circle_ids": [...],
"default": bool}` (the Storage → Connect a relay paste; Android too, all circles), `forget_relay`
`{"hex"}`, `host_relay` `{"on"}` (the host toggle), `remove_member` `{"circle_id","dm_to"}`,
`relay_probe` `{"relay","method":"GET|PUT|HEAD|LIST","key","body"}` (→ dump `relay_probe`
`{relay,method,key,status,url}`). Dump fields: `hosted_relay` `{node, serving, enabled, httpPort}`
(Apple) and `relay_stats` (Apple + Android) — one row per known relay:

```json
{"relay":"<hex>","name":"…","active":true,"urls":["http://127.0.0.1:8684"],"urlsBad":[],
 "tokenFp":"<first 12 hex of sha256(token)>","addedAtMs":0,"isDefault":true,"circles":["…"],
 "reachable":true,"backoffUntilMs":0,"backoffRemainingMs":0,"fails":0,"lastSuccessMs":0,
 "reason":"|failure|pendingEnrollment",
 "putOk":0,"putRefused":0,"putFail":0,"getOk":0,"getMiss":0,"getRefused":0,"getFail":0,
 "listOk":0,"listRefused":0,"listFail":0}
```

The counters are the client's HTTP outcomes per base URL, summed over the relay's CURRENT urls (so
after a move they count the new door only); `reachable` = a successful op within 2 min. The token
itself is never in the dump.

Product bugs this step found (fixed with regression tests unless noted):

- **Silent port collision** — Darwin let a loopback-bound and a wildcard-bound relay share a port;
  `httprelay::serve` now refuses the overlap (`overlapping_port_is_refused_not_split`).
- **Siblings were global** — a relay that shared ONE circle with us replicated every circle and DM
  mailbox we host. Siblings are now per circle, listings are filtered per circle, the mesh pull
  skips mailboxes it doesn't serve, and member-taught siblings are honoured on the serving side
  (before, two headless relays never meshed without `--peer`) — `blobstore` unit test +
  `tests/relay_enroll.rs::a_taught_sibling_replicates_that_circle_and_only_that_circle`.
- **"Stop hosting" didn't stop** — the path proxy outlived its handle and old keep-alive
  connections kept being served (`tests/relay_host_stop.rs`; fixed). Then, on the Mac host, :8674
  kept answering after the toggle until the next fabric rebind: the node's accept loop cloned the
  whole relay config — HTTP listener included — into every inbound iroh blob connection, so each
  member's warm connection kept the "stopped" interface alive (and kept reading the store). Fixed:
  the loop reads root+auth per request and closes the connection once the relay is disabled
  (`an_open_iroh_blob_connection_does_not_keep_a_stopped_relay_serving`). Two concurrent HTTP
  starts (host start + fabric reattach) also no longer put the relay on an ephemeral port
  (`concurrent_http_starts_share_the_fixed_port`). The step requires a REFUSED connect within
  2.5 s (a 401 or a hang both fail it) and logs the stub's listeners when it fails.
- **A rotated relay token was never re-learned** — a 401 was folded into "not a member", the roster
  re-publish can't fix it, and the interface self-heal only ran for BAD urls. Apple + Android now
  fetch the relay's self-published interface over iroh on a 401 (desktop too: forced refreshes
  once a minute, speculative ones every five).
- **Removing a member did not revoke them on a relay** — learned grants only ever unioned (and
  a CLI relay re-applies its link roster on every restart), so a removed member kept LIST/GET on
  the circle's mailbox. The circle's CREATOR now states the whole set after a removal (ENROLL with
  a `!replace` first line, `RelayClient.enrollMembersReplace`; Apple + Android call it from
  `removeFromCircle`); the relay accepts it only from a peer speaking for the account the owned
  (`c1…`) circle id binds, records the dropped ids as revoked (persisted, re-applied after every
  roster re-authorize), and refuses to let an ordinary member's stale ENROLL re-add them. A revoked
  id also stops being a SIBLING for the circle — an in-app host's relay id is its owner's device
  id, so the first fix left the removed member in through the sibling door
  (`tests/relay_enroll.rs::the_creator_removing_a_member_revokes_them_on_the_relay`). Desktop
  sends the replace from `remove_from_circle` too.
- **Desktop reached a relay adopted on the phone ~10 min late** — my own devices get no frame-19
  announce (that goes to circle MEMBERS), so the desktop learns a sibling's new relay through
  self-sync, and its self-sync ran in series after the mailbox poll: passes landed 5–11 min apart,
  and A's private post reached the Tauri leg in 584 s or never (Android: 2.6 s). Self-sync now has
  its own loop, and learning a relay's HTTP interface queues a devroster publish to it (before, a
  publish that had failed over an unreachable iroh dial was retried only on a refusal or the
  2-minute tick). Before the sibling fix all of this was masked: the desktop read C_A off B's
  relay, which had been mirroring it.

`E2E_STEPS=multirelay` runs it alone (it creates the shared circle itself).

### qa-cmd v2 — the cross-platform QA driver contract

DEBUG builds of all four clients accept a one-shot JSON drop file and answer
with a dump. Paths: iOS/macStub `Application Support/qa-cmd.json` (+
`haven://qa` deep link to poke iOS); Android `files/qa/qa-cmd.json` in the
app's INTERNAL data dir (+ `am start -d haven://qa`); desktop
`<data-dir>/qa-cmd.json` (file watcher).

Android channel = the app's internal `filesDir/qa/` (`/data/user/0/<pkg>/files/qa/`),
reached through `run-as` (the DEBUG build is debuggable) — **never shared
storage**. It used to be `/sdcard/Download`, where MediaProvider owns a row per
file; after reinstalls (owner UID change) or over long runs those rows rotted,
every dump rename failed (`MediaProvider: Database update failed while renaming
…qa-dump….json.tmp`) and the harness read frozen dumps while the app was healthy.
Now:

* **read**: `adb exec-out run-as <pkg> cat files/qa/qa-dump-<pkg>.json`
* **write**: `adb push <file> /data/local/tmp/<unique>` then
  `adb shell "run-as <pkg> sh -c 'mkdir -p files/qa && cat /data/local/tmp/<unique> > files/qa/<name>.tmp && mv files/qa/<name>.tmp files/qa/<name>'"`
  (run-as can read /data/local/tmp on the fleet AVD even though the app process
  cannot; the `mv` makes the drop atomic). Fixture media is staged the same way
  and handed to ops as `/data/user/0/<pkg>/files/qa/<name>`.
* **pending**: `run-as <pkg> test -f files/qa/qa-cmd.json` — the driver deletes
  the drop on consume, so the harness waits for that before the next command.
* The driver writes everything (dump, device hex) as tmp + rename in the same dir.

The driver also adopts `files/qa/qa-seed.txt` at startup when the install has no
identity yet (never over an onboarded/seedless one), and dumps its account +
device hexes to `files/qa/qa-device-hex.txt` for the stub-authorization step.
`filesDir/<name>` and `/data/local/tmp/<name>` stay accepted as fallbacks for
staged inputs (older matrix scripts). The bootstrap empties `files/qa/` on every
install (`run-as <pkg> rm -rf files/qa`) and sweeps any `/sdcard/Download/qa-*`
leftovers of the old channel.

```json
{"op":"post|story|dm|react|comment|profile|circle_create|circle_invite|file|music_post|dump|mark_read|link_constraint
      |call|call_accept|call_end|call_speaker|call_route_legacy|perf_reset|heavy_work_override|media_ask
      |relay_backoff_reset|screen_share|screen_perturb|relay_link|add_relay|forget_relay|host_relay|remove_member|relay_probe
      |pair_answer|enroll_confirm|web_access",
 "body":"…","media":"photo|video","photo_path":"…","video_path":"…","file_path":"…",
 "target_id":"<event id>","emoji":"❤️","dm_to":"<64hex>","name":"…","circle_id":"…",
 "music":{"title":"…","artist":"…"},"caption":"…","level":"normal|low|ultra|auto","on":true}
```

**`link_constraint`** forces the low-data tier (`"level"`), because the satellite path is otherwise
untestable anywhere but a real satellite bearer: `ultra` comes only from
`NWPath.isUltraConstrained` / `TRANSPORT_SATELLITE`, which a simulator and an emulator never report,
and the user preference deliberately cannot escalate to it. Without this the preview tier would ship
unverified on the exact path it exists for. `"auto"` hands control back to the real path monitor.
DEBUG-only on every client, so no release build can be pushed into a state the network is not in.
Desktop accepts it too, and there it is the *only* way in — desktop has no path monitor at all.

**`heavy_work_override`** (`{"suspend":true,"reason":"qa"}`, Apple + Android) forces
`HeavyWorkPolicy`'s `suspendHeavyIO` exactly as a call / Low Power Mode / serious heat would —
the only way to reach the thermal and power branches on a simulator. `{"suspend":false}` lifts it.
**`media_ask`** (`{"ref":"…"}`, Apple) sends a DIRECT frame-3/33 ask that bypasses the requester's
relay-first path, so a friend's serve gate can be made to decide on demand. **`relay_backoff_reset`**
(Apple) starts a fresh `relay_backoff.peak_backoff_ms` window. **`screen_share`** (`{"on":true}`,
Android) opens the SAME MediaProjection consent prompt the call UI's button does (the harness then
drives the system dialog); `{"on":false}` is the stop button. **`screen_perturb`** (`{"on":true|false}`,
Android) shows an in-call counter that repaints every 200ms so a screen share always has changing
pixels to capture. All DEBUG-only.

**`call_speaker`** (`"on"`, or omit it to toggle) flips the in-call speaker, and **`call_route_legacy`**
(`"on"`) pins Android's routing to its pre-31 fallback. Both exist because in-call audio ROUTING is
the one call control whose effect lands outside the app — in the platform's audio router — so the
app's own `speaker_on` flag cannot see whether it worked: `AudioManager.setCommunicationDevice`
reports failure by *returning false*, not by throwing, and the flag flips either way. The dump
answers with both `call.speaker_on` (asked) and `call.audio_route` (granted, read back from
`getCommunicationDevice()` — `speaker`/`earpiece`/`wired`/`bluetooth`/`usb`/`none`), and they agree
until the routing is broken.

`call_route_legacy` is the `link_constraint` argument applied to an SDK gate. Android's minSdk is 29
so the deprecated-`isSpeakerphoneOn` path genuinely SHIPS, but every Android in the fleet is API 35
and would never take it — without the pin, that branch is covered by the compiler and nothing else.
The e2e call step sweeps speaker on/off through **both** routing paths on both android pairs; the
second pair runs after a full teardown, which is what proves hangup hands audio back to the system
instead of leaving a communication device pinned for the next call. DEBUG-only, like every op here.

> **The emulator has no earpiece.** `haven_phone` reports `audio_devices: "speaker"` and nothing
> else, so on the API 31+ path there is no `TYPE_BUILTIN_EARPIECE` to select and speaker-off
> correctly falls back to `clearCommunicationDevice()` — the route stays on the only device present.
> Asserting `OFF → earpiece` there can never pass, so the sweep reads `call.audio_devices` and
> asserts *the platform default* instead, saying so in the check name. The pre-31 sweep still
> exercises both directions on the same emulator, because `isSpeakerphoneOn` is a framework-tracked
> flag rather than a device selection. **Earpiece routing on API 31+ therefore needs real hardware
> to verify** — measured 2026-09-02, where the fallback went green both ways and the modern
> earpiece leg was the one thing the emulator could not prove.
>
> **The emulator must not be in airplane mode.** `airplane_mode_on` persists in the AVD's userdata,
> and an emulator left that way still passes every mailbox step (`127.0.0.1:8674` rides `adb
> reverse`) while iroh has no route and no DNS — so android→stub invites never ring (an idle Apple
> callee takes invites over iroh/push, never the `__live__` HTTP lane) and the call matrix looks
> like a WebRTC regression (measured 2026-09-28). `qa-e2e-bootstrap.sh` now disables airplane
> mode, enables wifi/data and WARNs when the emulator has no default network.


Every op (and `{"op":"dump"}`) refreshes `qa-dump.json` next to the drop file
(Android: `files/qa/qa-dump-<pkg>.json` in the app's internal data dir):

```json
{"device":"ios","account_hex":"…","ts_ms":0,
 "posts":[{"id":"…","body":"…","circle":"…","story":false,"caption":null,
           "media_refs":["…"],"media_present":[true],
           "reactions":{"❤️":1},"comments":[{"id":"…","body":"…"}]}],
 "dms":{"<peer-hex>":[{"id":"…","body":"…","media_present":[]}]},
 "profile":{"name":"…"},"circles":[{"id":"…","name":"…","members":["…"]}]}
```

#### `perf` — responsiveness counters (Apple + Android DEBUG)

Every dump carries a `perf` object so the e2e suite can hold responsiveness to account, not just
delivery. **These names are a contract with the orchestrator — do not rename them.** Counters run
from launch or from the last `{"op":"perf_reset"}`, which zeroes them.

```json
"perf":{"mainStallCount":0,"mainStallMaxMs":0,
        "engineUserWaitP95Ms":0.0,"engineUserWaitMaxMs":0.0,
        "persistExportCount":0,"lastPersistExportAtMs":0,
        "refreshCount":0,"mediaStoreOnMainCount":0,"heldRefSetSize":0,
        "persistReasons":{"persist(then:_:line:):6542":3},
        "engineDirtiedBy":{"pullMailbox(circleIds:):6262":12}},
"react_latency":{"engineAppliedMs":0.0,"publishedMs":0.0}
```

| key | meaning |
|---|---|
| `mainStallCount` / `mainStallMaxMs` | main-thread stalls ≥ 100 ms and the worst one. Apple: `MainThreadStallDetector` (100 ms main-queue ping). Android: a DEBUG main-`Looper` watchdog (same ping). |
| `engineUserWaitP95Ms` / `engineUserWaitMaxMs` | how long **user-initiated** engine calls (post, react, comment, DM, the visible feed rebuild) waited for the engine — the priority lane's queue wait, over the last 512 calls. Apple only; Android reports `0`. |
| `persistExportCount` / `lastPersistExportAtMs` | whole-state `exportState` runs that actually happened (a persist skipped because nothing changed does not count) and the wall-clock ms of the last one. |
| `persistReasons` | exports that ran, keyed by what asked for them (`<function>:<line>` of the persist call). Apple only. |
| `recentApplied` | the last 30 inbound envelopes that changed the engine (`live`/`mailbox`, circle, envelope tag, sender) — an export while idle names its cause here. DEBUG, Apple only. |
| `recentExports` | the last 40 exports, `"<startedAtMs> <reason>"` (stamped when the export started). Apple + Android. |
| `recentChanged` | the last 40 inbound changes that owe a save, `"<atMs> <source>"`: a receive whose outcome was `.changed` (never a roster repeat / duplicate / re-offer), a hello that added a member, a changed roster announce, a self-sync apply that moved the engine. The `responsive` idle check allows an export only when one of these precedes it (`judgeIdleExports`, Scripts/lib/e2e-steps.mjs). Apple + Android. |
| `engineDirtiedBy` | the 25 most frequent engine calls not marked `readOnly` (`<function>:<line>`) — any one of them makes the next persist export. DEBUG, Apple only. |
| `refreshCount` | feed rebuilds that completed and were applied. Apple only (Android reports `0`). |
| `mediaStoreOnMainCount` | inbound-media hash / write / reassembly work that ran on the main thread. **Must stay 0** (the DEBUG demo seed's bundled-asset import is excluded explicitly). Apple only. |
| `heldRefSetSize` | media files the in-memory held-media index knows are on disk. Apple only. |

`react_latency` is the last `react` op's local latency, measured on the reacting device: ms from the
op starting (the tap) to the engine having applied and sealed the reaction (`engineAppliedMs`), and
to the next feed rebuild publishing it (`publishedMs`, `-1` if none landed within 5 s). `{}` until a
`react` runs, and after `perf_reset`. Apple only.

#### Progress fields

The honest-progress UI (composer sync pill, media placeholders, sync detail counters, history
handoff banner) is in the dump too, with the same names on Apple and Android, so a cross-device run
can assert that progress actually moves rather than that a spinner existed:

```json
{"sync_badge":{"circle":"…","state":"synced|syncing|retrying|local",
               "pending_user_uploads":0,"pending_media":0,"flush_done":0,"flush_total":0},
 "sync_badge_history":[{"circle":"…","state":"syncing","detail":"queued 2","pending":2,"atMs":0}],
 "media_transfers":[{"ref":"…","got":12,"total":40,"lane":"relay|peer|waitingForUpload"}],
 "media_wanted_count":0,"media_received_count":0,
 "history_handoff":{"role":"none|target|source",
                    "state":"idle|waiting|receiving|received|noAnswer|sending",
                    "done":0,"total":0,"media_done":0,"media_total":0}}
```

- `sync_badge` is the pill for the **active** circle. `pending_user_uploads` counts authored events
  (posts, comments, reactions, messages) still headed for a mailbox — epoch-head upkeep is never
  counted, so a fresh launch reads `synced`/0. `flush_done`/`flush_total` are this upload pass
  (Apple) or this upload burst (Android) for that circle; `syncing` covers both "queued" and
  "Sending i of n". `pending_media` counts media blobs of posts you just authored still headed for a
  relay: the pill waits on them too (the envelope lands in under a second, the video is what takes
  time), so `state` is `syncing` while either count is non-zero.
- `sync_badge_history` is the pill's transition log, newest last, ≤ 20: one entry each time what it
  shows (circle, state, `detail` — `queued n` / `sending d/t` / `retrying n` — or `pending` =
  events + media) changes, stamped with the app's wall clock. DEBUG only; Apple + Android.
- `media_transfers` lists every ref a placeholder is showing progress or a wait for. `peer` = direct
  chunks (`got`/`total` in 32 KB chunks), `relay` = a relay restore (`got`/`total` in relay chunks,
  0/0 for a single-blob fetch), `waitingForUpload` = relays answered without it (the placeholder's
  "Waiting for sender…"). A transfer drops out when its bytes land or after 45 s with no new bytes.
- `media_wanted_count` is "media waiting" (a persistent set: joins on discovery, leaves on arrival
  or give-up). `media_received_count` counts blobs that landed this session by any lane, once each.
- `history_handoff`: `target` = this device is pulling its history (`media_done` = received),
  `source` = sending it (`media_done` = streamed directly or put on the relay, `media_total` = named
  by the pages so far). `noAnswer` = asked and nobody answered for 2 min (the banner offers Retry).
  Android is a source only: it never reports `target`. Its `history_cancel` op is the banner's
  "Cancel transfer" (`history_request` is Apple only).

Liveness and timing on the desktop leg: every dump carries `dump_seq` (strictly increasing per
successful write — the orchestrator warns when it sticks, which means the driver, not delivery),
and the driver logs any op or 5 s heartbeat dump slower than the orchestrator's poll to
`tauri.log` **with the phase it went into**:

```
qa-cmd: op 'post' took 812 ms + dump 4210 ms (feed=3900ms dms=110ms meta=40ms diag=120ms write=40ms) — slower than the orchestrator polls
qa-dump: heartbeat dump took 19004 ms (feed=18950ms …) — slower than the orchestrator polls
```

`feed`/`dms`/`diag` wait on the engine state (and prefs), `meta` on prefs, `write` is the file
swap — so a slow `feed` behind a `selfsync: N roster wire(s) took … ms` line is a lock hold to
shorten, not a slow disk. A heartbeat that parks also parks the next command behind it (one
driver thread), so a step that "took 30 s" on desktop should be read against these lines first.
The engine lock names its own long holds on every platform — `engine lock held 1840 ms by
…/haven-ffi/src/lib.rs:7091 (on-CPU 12 ms)` (call site of the `lock()`), threshold one second — so a slow `feed`
phase can be matched to the exact engine call that held it. The `on-CPU` figure (Unix) is the holder
thread's own CPU time across the hold: close to the wall figure means work under the lock worth
moving off it; far below it means the holder was descheduled — an overloaded host, not the code.

The desktop leg is a DEBUG build (the QA driver only exists there), but its Rust core and crypto
crates are compiled optimized (`[profile.dev.package.*]` overrides in `desktop/src-tauri/Cargo.toml`):
Android and the Apple apps link a release core, and an unoptimized core made one key-commit
`receive()` hold the engine lock 17–49 s — which is where the desktop's "materially longer
convergence cycle" (the 6× budget multiplier) came from. Keep those overrides when adding a
crypto dependency to the core.

### The browser against a real app (`web-client/smoke/phone.mjs`)

The web client's own smoke (`web-client/smoke/engine.mjs`, run by the `web-client` workflow)
uses the desktop engine as the primary. This one uses a REAL app — its Swift or Kotlin code — and
is run by hand, because it needs a simulator or emulator:

1. Build the app DEBUG **with signing** (`CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO` for a
   simulator). An unsigned build (`CODE_SIGNING_ALLOWED=NO`) cannot use the keychain, so it has no
   stored seed and every "primary only" action answers `notPrimary`.
2. In a fresh simulator: install, launch, get through onboarding once.
3. `{"op":"relay_link"}` → start `haven-relay run --link <relay_link> --data <dir>
   --http 127.0.0.1:18674 --proxy-bind 127.0.0.1:18675 --derp-bind 127.0.0.1:18340
   --http-url http://127.0.0.1:18675 --no-tunnel --web-app web-client/dist` → `{"op":"add_relay",
   "relay":<its interface.json>,"default":true}`. (A relay re-created at the same address leaves
   a stale entry with the old token in the app; use a fresh simulator instead.)
4. `PHONE_QA_DIR="<container>/Library/Application Support" ORIGIN=http://127.0.0.1:18675
   node web-client/smoke/phone.mjs`

**Served by a web site.** Add `PHONE_SITE=1` to step 4: the page then comes from a plain file
server (`web-client/dist-site`), not from the relay, with no rendezvous relay named. The page and
the app meet on the public rendezvous relays (so both need the internet), and the page learns the
relay from the account. `web-client/smoke/site.mjs <web_primary_engine binary>` is the same path
with the desktop engine as the primary, hermetic by default; CI runs it.

`SMOKE_BROWSER=webkit` runs the same smoke in Playwright's WebKit build, Safari's engine (it
refuses things Chromium lets through: 2.2.1's page never linked in Safari). CI runs the site smoke
in Chromium, in WebKit, and in WebKit with `SMOKE_RENDEZVOUS=public`. `SMOKE_PAIR_DELAY_MS` leaves
the code on screen that long before it is answered. A web-only release tag must not sit on a
commit whose message says `[ci skip]`: the tag's workflow is skipped with it.

**Android.** The same test drives the Android app over adb — its QA channel is `files/qa/`,
reached with `run-as` — when `PHONE_ADB_PKG=com.blaineam.haven` is set instead of `PHONE_QA_DIR`:

1. `ABIS=arm64-v8a android/build-rust.sh`, `./gradlew assembleDebug`, boot the emulator
   (`emulator -avd haven_phone -read-only -no-window` leaves the fleet's saved state untouched),
   `adb install -r -g` the debug APK. `-g` matters: a permission prompt in front of the app
   pauses it, and a paused app does not read commands.
2. A throwaway account: write `haven-seed:<base64 of 32 random bytes>` to `files/qa/qa-seed.txt`
   (via `/data/local/tmp` and `run-as`) before the first launch, then
   `adb shell am start -n com.blaineam.haven/.MainActivity`.
3. Relay as in step 3 above, then `adb reverse tcp:<port> tcp:<port>` for its three ports — inside
   the emulator `127.0.0.1` is the emulator, and the browser's code names the relay by that address.
4. `PHONE_ADB_PKG=com.blaineam.haven ORIGIN=http://127.0.0.1:18675 node web-client/smoke/phone.mjs`

**A call with the app** (`web-client/smoke/phone-call.mjs <web_primary_engine binary>`, same
setup): a second account becomes the app's contact by invite link (`connect_link`), links a
browser through the app's relay, and the two call each other, each way. The two accounts find
each other by public discovery, and the fleet's emulator is kept in airplane mode:
`adb shell cmd connectivity airplane-mode disable` first (harmless under `-read-only`).

It goes on to video each way and a three-way group call with a second browser
(`PHONE_CALL_ONLY=1` keeps it to the two-party call). `PHONE_INVITES=app|theirs` picks whose
invite is taken: Android runs with `theirs` (the app takes the other accounts' invites), the
iPhone app with `app` (they take the app's `invite_link` and the app approves) — see the open
item in docs/WEB-PARITY.md for why. For the iPhone app: a fresh simulator, the signed-ad-hoc
build, the relay as in step 3, then `PHONE_QA_DIR="<container>/Library/Application Support"`.

Driver ops it uses, on Apple and Android: `connect_link` (`uri`: take a `haven://` invite — new
on Android), `call` / `call_accept` / `call_end`, `call_video` (`on`: the camera button; new on
Android), and `web_access` without `allow`, which only re-reads the circle's standing (another
member's answer changes it after the switch was flipped). It reads the dump's `call.participants`,
`call.remote_video_tracks` and `call.peers` (new on Android, Apple's names).

**The Mac app as the web host.** Never launch a Mac build from a worktree under the real bundle
id — it would open the real account. Use the fleet's isolated build, from this branch:

1. `web-client/build.sh`, then `MATRIX_DD=<dir> Scripts/qa-e2e-build-stub.sh` (the build embeds
   `web-client/dist`). Check nothing else is using the stub, ports 8674/8675/3340 are free, and no
   `cloudflared` is running: starting a Mac host sweeps tunnel helpers.
2. Launch `<dir>/Build/Products/Debug/HavenStub.app/Contents/MacOS/Haven` with
   `HOME=<scratch> TMPDIR=<scratch> HAVEN_SKIP_ONBOARDING=1 HAVEN_QA_STUB_RESET=1` and the arguments
   `-ApplePersistenceIgnoreState YES -haven.relay.host.enabled YES -haven.relay.frontDoor manual
   -haven.relay.publicURL http://127.0.0.1:8675` (manual front door: no tunnel is started). Do not
   pass `-haven.relay.host.webAccess YES`: a launch argument overrides the stored setting, so the
   switch could then not be turned off.
3. `{"op":"host_web_access","on":true}` in `~/Library/Application Support/HavenQA/stub/`; the dump's
   `host_web` reads `{available, enabled, serving, hosting}`.
4. `PHONE_QA_DIR="$HOME/Library/Application Support/HavenQA/stub" ORIGIN=http://127.0.0.1:8675
   node web-client/smoke/phone.mjs`. Stop the app by its pid afterwards.

Three driver ops exist for the linking test, on Apple and Android: `pair_answer` (`code`: answer the
`haven-pair:` code a browser shows → dump `pair_answer`, then `enroll_pending`), `enroll_confirm`
(the confirmation's "Link this device"), and `web_access` (`circle_id`, `allow`: the circle's
"Allow in web browsers" switch → dump `web_access`). Shut the simulator down afterwards.

### Dump-channel freshness — the harness will not believe a stale dump

Every assertion in the suite is a statement about a JSON file a leg wrote. **If that file stops
being rewritten, every later assertion about the leg measures the harness and reports it as the
product.** That has cost two investigations:

* **August** — a reinstall orphaned MediaStore's row for
  `/sdcard/Download/qa-dump-com.blaineam.haven.json`, so every `renameTo` in the Android driver
  failed (`MediaProvider: Database update failed while renaming`) while the app itself stayed
  perfectly healthy. The harness read the same frozen file for the whole run: healthy Android legs
  scored as **7× perf regressions**, then as **"never"**, and a shipped codec bump was nearly
  convicted of a regression that did not exist.
* **2026-09-02** — the same signature again, while the real bug was somewhere else entirely.
* **2026-09-29** — it killed several release-QA runs in one day (`android dump channel is
  delivering` RED / `no qa-dump.json` mid-run). The Android channel was then moved OFF shared
  storage entirely, into the app's internal `files/qa/` via `run-as` (see "qa-cmd v2" above), so no
  MediaProvider row sits in the path any more. The check below stays as the guard for every leg.

So `Scripts/qa-e2e-full.mjs` now checks, on **every** read, that the dump it got back was
*regenerated after the command that asked for it*. The decision itself lives in
`Scripts/lib/dump-freshness.mjs` (pure, unit-tested — soren suite `qa-harness`).

**The rule.** A leg is condemned only when all three hold at once:

1. the dump's `ts_ms`, corrected for measured clock skew, predates the command by more than the
   **tolerance** (60 s, `E2E_DUMP_TOLERANCE`);
2. it has stayed that way continuously for the **grace window** (75 s, `E2E_DUMP_GRACE`) across at
   least five reads; **and**
3. `ts_ms` has not advanced by even a millisecond in that time — the file is *frozen*.

Condition 3 is what makes this safe to leave on. A leg that is merely **slow** rewrites its dump
constantly, so its timestamp climbs even while it lags; it is reported as slow (`dump is 90.0s
behind the command but STILL BEING REWRITTEN`) and never condemned. Only a channel that has
actually stopped delivering freezes. It also makes the check immune to the things that would
otherwise fake a lag — a mismeasured skew, an emulator resyncing NTP mid-run, a leg that went
unread for two minutes while another converged. All of those shift the lag by a constant; none can
make a live file's timestamp stand still.

**Clock skew is measured, not assumed.** The host legs (iOS Simulator, mac stub, Tauri desktop)
share this machine's clock. The Android emulator keeps its own and drifts — 782 ms behind when this
was written, and an AVD resumed from a snapshot can be minutes out — so the harness samples
`adb shell date +%s%3N` five times, takes the tightest round trip (NTP's estimator) and subtracts
the offset. It re-measures before condemning anything, in case the clock jumped rather than the
channel dying.

**Freshness is about REGENERATION, never content.** A dump whose posts are byte-identical to the
last one because nothing happened is perfectly fresh. Nothing in the check looks at the payload.

**Cadence differs per leg and the check does not care.** Apple and desktop also rewrite on a 5 s
heartbeat, so their `ts_ms` moves with no command outstanding; Android rewrites *only* in response
to a command, so between two commands its timestamp legitimately stands still. Nothing here is
measured against wall-clock age — it is measured against the command the harness itself issued.
The one place in the suite that stops a leg dumping on purpose (`invite_offline` terminates the iOS
app) clears that leg's tracker on relaunch.

**When it fires** you get this, not a converge timeout:

```
STALE DUMP CHANNEL — android
  the android leg is returning a dump from 4m12s ago; its dump channel is not delivering.
  Its ts_ms has not moved for 1m20s across 21 reads, each of which
  issued a fresh {"op":"dump"} — so this is the HARNESS's view of the leg, not the product's
  behaviour. Left alone it reads as "never converged" on content the device may already hold.
  process:    com.blaineam.haven is RUNNING (pid 22317)
  foreground: mResumedActivity: ActivityRecord{… com.blaineam.haven/.MainActivity …}
  dump file:  files/qa/qa-dump-com.blaineam.haven.json
              41231 B, owner u0_a191, mtime 4m14s ago
  logcat:     1 HavenQA failure line(s); last: … HavenQA: qa-dump write failed: …
  RECOVERY (one shot): wiping android's qa drop files …
```

The `process:` line is asked first because it is the answer most often, and it was the answer the
2026-09-02 run needed: `HavenStub.app is GONE — THIS IS THE CAUSE. The leg exited; nothing is
writing the dump.` The mac stub had exited during an iOS↔stub call, and without this the run would
have spent its remaining half hour scoring a dead process as delivery failures. On Android the
`foreground:` line answers the second-most-common cause — `QaDriver` polls the drop file only
between `onResume` and `onPause`, so a backgrounded activity is a dead channel.

**The one-shot recovery.** Because the cure is known and cheap, the harness tries it before
complaining: it wipes that leg's qa drop files — as `qa-e2e-bootstrap.sh` does around every
install — and asks for up to
eight re-dumps. If the channel comes back it logs `RECOVERED after N re-dump attempt(s)` and the run
continues (treat that leg's earlier latencies with suspicion). One attempt per leg per run: a
channel that goes stale *again* is not papered over.

**What to do when it aborts.**

0. Read the `process:` line first. `… is GONE` means the leg exited — the dump channel is a
   symptom, and the bug is whatever killed the app.
1. Re-run the bootstrap — it wipes the qa drop files on every install.
2. On Android, check the app is **foregrounded** (the `foreground:` line): `QaDriver` polls the
   drop file only while it is (`onResume`/`onPause`), so a backgrounded activity is a dead channel
   too.
3. On Android, read the `logcat:` line — the driver logs every failed dump write / op under the
   `HavenQA` tag. A wipe that *cannot* remove the file prints `WIPE PROBLEM:` and is itself the
   diagnosis.
4. On the host legs, `tauri.log` / the Apple diagnostic channel already name a failed dump write
   (`dump is now STALE`).

`E2E_STALE_ABORT=0` downgrades the abort to a log line and runs on — every later result for that
leg is then suspect, which is the state this check exists to end.

The v1 keys (`post`/`story`/`dm_to`+`dm`/`call_to` without `op`) stay accepted
on iOS for the older matrix scripts.

Two contract points every driver honors:

- **Content ops honor `circle_id`** — `post` / `story` / `file` / `music_post`
  author into the named circle (iOS/Android switch the active circle through the
  UI's own picker path; desktop passes the id to the engine author call). A
  missing or **unknown** id keeps current behavior — the active circle
  (desktop: `default`). `dm` is unaffected (its circle is the DM thread).
- **Active-cadence semantics** — a qa op models a user actively using the app.
  Every recognized op resets the adaptive idle multiplier exactly like the real
  user-activity/foreground hook; every **mutating** op additionally nudges one
  immediate mailbox poll so authored content uploads now. The non-mutating
  `dump` op never forces a poll — receivers converge at their real
  active-cadence poll, keeping measured convergence latency honest.

### Multi-device fabric (Mac + iOS Simulator + Android Emulator)

#### What Soren **does** prove (release gate)

| Suite | Actually exercises |
|---|---|
| `core` / `fabric` / `desktop` | Rust unit + path-proxy/hairpin **integration** (no UI) |
| `android` | JVM unit + **instrumented** tests on AVD (installs *test* APK; may not leave Haven as your launcher app) |
| `ios` | XCUITest on simulator (launches Haven for those tests only) |
| `macos` | **xcodebuild build only** — does **not** launch the Mac app |

The Apple legs of the fleet (the iOS simulator and the HavenStub Mac relay host) are DEBUG
builds, and a DEBUG build **crashes** on any engine call that reaches the main thread
(`EngineTripwire`, see `apple/HavenApp/Engine.swift`). A green e2e run is therefore also the
proof that the SwiftUI layer stayed on its read model — every `HavenSocial` call ran on the
engine actor. A leg that dies with `engine call on main: <function> (line N)` in its log is a
regression of that invariant, never an environmental failure.

**Soren green is not “three devices held a mesh call through a Haven relay.”** Treating it as that is a false positive.

#### Live multi-device smoke (required before claiming device QA)

```sh
# Installs + launches real Haven on emu + sim + Mac, starts path proxy, screenshots:
Scripts/live-multi-device-smoke.sh
# Artifacts under build/live-smoke-*/
```

This script **fails** if Haven is not running on a surface. It still **skips** full mesh call automation (`CALL_E2E` not wired).

Also:

```sh
cargo test -p haven-net --test path_proxy_hairpin
Scripts/fabric-multi-device-qa.sh
node ../_shared/soren/soren.mjs run Haven fabric
```

**Pointing clients at the Mac host’s path proxy:**

| Client | Path-proxy base |
|---|---|
| iOS Simulator | `http://127.0.0.1:8675` |
| Android Emulator | `http://10.0.2.2:8675` |
| Physical device | `http://<Mac-LAN-IP>:8675` |

Probe: `curl -s http://127.0.0.1:8675/_haven`. Hairpin: `wss://…/webrtc/hairpin`.

`soren migrate Haven` runs `migrate` + `core` (both carry the migration harness).
Locally verified: `soren run Haven core` → **182 passed, 0 failed**.

## CI — the release-candidate gate

[`.github/workflows/qa.yml`](../.github/workflows/qa.yml) runs Soren across a
matrix on every **`vX.Y.Z-rc.N`** tag (and manual dispatch): `apple` on a macOS
runner (ios + macos), `core` / `desktop` / `android` on Ubuntu. Each job uploads
its JUnit as an artifact.

### How Soren is obtained in CI (it's in a *separate* repo)

Haven's CI checks out only Haven. Soren lives in `github.com/blaineam/ark`
(the `_shared` working copy locally). So each qa.yml job does a **second checkout
alongside Haven** under the workspace:

```
$GITHUB_WORKSPACE/Haven      ← this repo        (checkout path: Haven)
$GITHUB_WORKSPACE/_shared    ← the tools repo   (checkout path: _shared)
```

then runs `node ../_shared/soren/soren.mjs ci Haven …` from inside `Haven/` — the
exact `Apps/Haven ↔ Apps/_shared` sibling path used locally. Soren is
zero-dependency pure Node, so there's nothing to install after checkout.

- **Public tools repo** → no token needed.
- **Private tools repo** → `github.token` can't read a second repo, so set a PAT
  as the repo secret **`SHARED_REPO_TOKEN`** (the checkout falls back to it).

*(Alternative considered: vendoring Soren into Haven. Rejected — checkout-alongside
keeps one source of truth. See `_shared/soren/docs/ci.md`.)*

## rc tags → the release flow

Haven ships one product version everywhere; a release is cut by tagging. The
**`-rc.N` suffix** turns a tag into a **release candidate**: full QA + build
verification, but **zero production publishing**. When the board is green, cut the
clean `vX.Y.Z` tag for the official release.

```
  bump MARKETING_VERSION to 1.0.7
        │
        ▼
  git tag v1.0.7-rc.1 && git push --tags     ← QA candidate
        │   qa.yml runs the full Soren matrix
        │   release.yml + android.yml BUILD everything, publish NOTHING to prod
        ▼
  board green?  ── no ──▶ fix, tag v1.0.7-rc.2, repeat
        │ yes
        ▼
  git tag v1.0.7 && git push --tags          ← official cut
            release.yml cuts the GitHub Release; android → Play; MS Store submit
```

### Tag → action matrix

| action | `vX.Y.Z-rc.N` (candidate) | `vX.Y.Z` (official) |
|---|---|---|
| **qa.yml** (Soren matrix) | ✅ runs | ➖ not triggered (rc-only) |
| release.yml **meta gate** | ✅ passes (core X.Y.Z must match MARKETING_VERSION) | ✅ passes |
| release.yml **relay / desktop / flatpak builds** | ✅ build (CI verify) | ✅ build |
| release.yml **MSIX packaging** | ✅ packaged (CI verify, artifact) | ✅ packaged |
| release.yml **Microsoft Store submit** | ❌ **skipped** | ✅ (when Store secrets set) |
| release.yml **GitHub Release** (`publish` job) | ✅ cut as a **pre-release**, under the rc tag | ✅ cut as the stable release |
| release.yml **AUR push** | ❌ skipped (stable only) | ✅ (when secret set) |
| android **APK/AAB build** | ✅ build (CI artifact) | ✅ build |
| android **Play upload** | ✅ **internal track only** (production is downgraded→internal) | track per `PLAY_TRACK`/dispatch |
| android **attach to GitHub Release** | ✅ attached to the rc pre-release | ✅ (until Play public) |
| **App Store submit** (`rocket submit`, manual) | — you don't submit an rc | ✅ when you choose |

The guards are literal `!contains(github.ref, '-rc')` conditions on the
production-publish steps (and a production→internal downgrade in android's track
resolver). Pre-release/internal tracks and all artifact/CI-verify builds stay
intact on rc, so a candidate is a real, installable build for testers — it just
never reaches a production store.

An rc **does** get a GitHub Release now, because a build that exists only as a CI
artifact is a build nobody can install. It is published under the rc's OWN tag
(`v1.1.4-rc.31`), with `prerelease: true` and `make_latest: false` — so it cannot
overwrite the stable release's assets, and `/releases/latest` (which the website's
download cards read) keeps pointing at the last stable version. AUR stays
stable-only: its PKGBUILDs build *from* the tag, so pointing them at a candidate
would make the package a moving target.

> The App Store has no submit step in these workflows — iOS/macOS submission is a
> deliberate manual `rocket submit` (see `_shared/rocket`). You simply don't run
> it for an rc.

## Windows / Linux desktop — the VM runbook (honest status)

CI covers what a hosted runner can: the desktop **Rust** tests (`desktop` suite)
and the **web-UI** syntax gate (`desktop-ui`) run on Ubuntu in qa.yml, and
release.yml compiles the Windows + Linux installers on every rc (build
verification). What a headless runner **cannot** do is exercise the actual GUI on
real Windows / a real Linux desktop. That is a **manual / semi-automated VM
harness**, not a one-command script — documented here honestly.

**Automatable today**
- `desktop` + `desktop-ui` Soren suites (in CI + locally).
- Installer **build** verification (release.yml: `.msi`/NSIS `.exe`/`.msix`,
  `.deb`/`.rpm`/AppImage, Flatpak) — proves the bundles compile and package.
- **VM launch** via the `vm-linux` / `vm-windows` Soren suites (UTM). `soren run
  Haven vm-linux` runs `utmctl start` on the VM (by UUID), waits until it reports
  `started`, and reports it up — reusing an already-running VM. If UTM or the VM
  is missing, the leg **skips with a clear message; it never hangs.**
- A local smoke suite: add a `cmd`-type Soren suite that runs
  `cargo tauri build` (or a headless launch) against `desktop/src-tauri` on the
  host OS, if you want a gate beyond `cargo test`.

> **Honest status — in-guest VM tests are NOT wired yet.** The `vm-*` legs today
> are **launch-only**: a green `vm-linux` means "the VM booted", *not* "Haven was
> installed and exercised inside it". No guest test agent is set up. The runner
> already supports it: add a `guest: { host, user, cmd }` block to the suite and
> the leg will `ssh` into the guest, run `cmd` (a build/smoke/test), and gate the
> leg's pass/fail on its exit code. Until that guest agent exists, the manual VM
> checklist below is still the real GUI acceptance pass.

**Manual VM steps (per rc, before promoting to `vX.Y.Z`)**
1. **Windows 11 VM** (VMware Fusion/Workstation): download the rc's `desktop-windows`
   CI artifact (the `.msi` or NSIS `-setup.exe`), install, launch Haven, and run
   the smoke checklist — onboarding, pair a device, send/receive a message + a
   media item, a call, quit/relaunch (session persistence).
2. **Linux desktop VM** (e.g. Ubuntu + GNOME, and a SteamOS/Steam Deck image for
   Flatpak): install the rc `.deb`/AppImage (and `haven.flatpak`), run the same
   smoke checklist. Confirm the tray/appindicator and `xdg` MIME handoff.
3. **Relay**: on a Linux VM (or a Pi), drop in the rc `haven-relay-<target>`
   binary and confirm a cross-NAT connection through it.
4. Record pass/fail in the rc's QA notes. Any fail → new `-rc.N`.

**Why it's not fully scripted:** driving a GUI installer + first-run flow across
VMware guests reliably needs per-OS UI automation (WinAppDriver / AutoHotkey on
Windows; `dogtail`/`ydotool` on Linux) plus snapshot management — worth building
incrementally, but today the honest boundary is: **Soren + CI automate the code
and the build; the GUI acceptance pass on Windows/Linux is a human running the
checklist in a VM.** As those UI-automation harnesses land, wrap each as a
`cmd`-type Soren suite so `soren run Haven` grows to cover them too.
