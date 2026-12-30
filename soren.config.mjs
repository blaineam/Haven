// soren.config.mjs — QA suites for Haven.
//
// Run locally:   node ../_shared/soren/soren.mjs run Haven
//                node ../_shared/soren/soren.mjs run Haven core
//                node ../_shared/soren/soren.mjs migrate Haven
//                node ../_shared/soren/soren.mjs doctor Haven
//
// Soren (🦉, the QA counterpart to Rocket) lives in _shared/soren and is pluggable
// per project via this file. See _shared/soren/docs/config.md for every field.
//
// `root` defaults to this file's directory (the Haven repo), so all `cwd` paths
// below are relative to the repo root.
export default {
  name: 'Haven',
  suites: {
    // ── The Rust core workspace: haven-p2p, haven-ffi (incl. the FFI migration
    //    harness), haven-net, haven-relay, haven-s3, demo. `--workspace` runs every
    //    member's tests. The cargo runner prepends ~/.cargo/bin (Homebrew-rustup fix)
    //    and sweeps iCloud conflict copies before building.
    core: {
      type: 'cargo',
      cwd: 'core',
      args: ['--workspace'],
      description: 'Rust core workspace (p2p + ffi migration harness + relay + s3)',
      tags: ['migration'],
    },

    // ── The migration/regression harness specifically: haven_ffi carries the
    //    upgrade/migration tests another agent is adding under core/haven-ffi/tests.
    //    `soren migrate Haven` runs this; it's also reachable as a named suite.
    migrate: {
      type: 'cargo',
      cwd: 'core',
      package: 'haven_ffi',
      description: 'haven_ffi migration/regression harness',
      tags: ['migration', 'regression'],
    },

    // ── Apple FFI: HavenFFI.xcframework + Generated/haven_ffi.swift are rebuilt from the current
    //    core. Both are gitignored build products, and NOTHING else in the gate refreshes them — the
    //    `ios`/`macos`/`watch-build` suites compile Swift against whatever bindings happen to be on
    //    disk. That went red for real on 2026-10-05: core gained RelayHistoryPlanner/RelayHistoryItem,
    //    HavenApp/RelayHistoryResync.swift uses them, and the checkout's bindings were six days old
    //    ("cannot find 'RelayHistoryPlanner' in scope"). Same lesson as `android-native` below.
    //    Must run before ios/macos (suites run in declaration order). The script syncs by content,
    //    so an unchanged core leaves the xcframework's mtimes — and Xcode's precompiled modules —
    //    alone.
    'apple-ffi': {
      type: 'cmd',
      cmd: 'bash',
      args: ['build-rust-xcframework.sh'],
      cwd: 'apple',
      description: 'HavenFFI.xcframework + Swift bindings are rebuilt from the current core',
    },

    // ── iOS: the Haven scheme's test action (HavenUITests) on a booted simulator.
    //    Signing is disabled; a real run needs macOS + Xcode + an available sim.
    ios: {
      buildGroup: 'ios',   // one compile shared by ios, ui-ipad (same scheme, platform, signing)
      type: 'xcodebuild-test',
      project: 'apple/Haven.xcodeproj',
      scheme: 'Haven',
      xcodegen: true,          // apple/Haven.xcodeproj is generated + gitignored — regenerate so the
                               // compiled source list is the tree's, never a previous run's
      // By UDID, not name: 'name=iPhone 17 Pro' resolves to whichever runtime is installed first —
      // with the OS 27 beta present that was the iOS 27.0 device even under Xcode 26.6.
      // This is the iOS 26.5 iPhone 17 Pro (see `xcrun simctl list devices available`).
      destination: 'platform=iOS Simulator,name=Haven UI iPhone 17 Pro',
      // Release toolchain, explicitly: xcode-select points at the OS 27 beta on this Mac, and its
      // iOS 27 simulator classifies glass buttons as PopUpButton / drops identifiers the UI tests
      // query by, so the gate went red on the runtime the store build does not even use.
      env: { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' },
      // These UI tests drive the REAL keychain-backed identity; an unsigned build has no
      // data-protection keychain entitlement, so the seed never persists and the social engine
      // never builds. Sign with the team so the identity path actually runs.
      signing: { team: '8ZVSPZYSVF' },
      description: 'iOS simulator tests (Haven scheme)',
    },

    // ── iPad: the same Haven scheme / HavenUITests (every screen test runs on both idioms), on a
    //    DEDICATED iOS 26.5 iPad simulator by UDID so it never fights another suite for a device.
    //    Every test launches `-UITestMode -UITestReset` (DEBUG-only: wiped container, seeded demo
    //    cast, no network, animations off). Shut down again afterwards.
    'ui-ipad': {
      buildGroup: 'ios',   // one compile shared by ios, ui-ipad (same scheme, platform, signing)
      type: 'xcodebuild-test',
      project: 'apple/Haven.xcodeproj',
      scheme: 'Haven',
      xcodegen: true,
      destination: 'platform=iOS Simulator,name=Haven UI iPad Pro 13-inch (M5)',   // iOS 26.5 iPad Pro 13-inch (M5)
      env: { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' },
      signing: { team: '8ZVSPZYSVF' },   // real keychain identity, as for `ios`
      extraArgs: ['-parallel-testing-enabled', 'NO'],
      shutdownSimulator: true,
      description: 'iPad UI tests (Haven scheme on an iPad simulator)',
    },

    // ── macOS UI tests. They drive HavenMacUITestHost — the HavenMac sources under their OWN bundle
    //    id (com.blaineam.kith.uitesthost), container and keychain group — and NEVER
    //    com.blaineam.kith (the owner's real account on this Mac) or the e2e fleet's qa.stub. The
    //    XCUITest runner needs this Mac's one-time Accessibility/Automation approval.
    'ui-mac': {
      type: 'xcodebuild-test',
      platform: 'macos',
      project: 'apple/Haven.xcodeproj',
      scheme: 'HavenMacUITests',
      xcodegen: true,
      destination: 'platform=macOS',
      env: { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' },
      signing: { team: '8ZVSPZYSVF' },   // the host's data-protection keychain needs a signed build
      extraArgs: ['-parallel-testing-enabled', 'NO'],
      description: 'macOS UI tests (HavenMacUITests against the isolated UI-test host)',
    },

    // ── watchOS UI tests: HavenWatch in its DEBUG demo (`-UITestMode`: synthetic threads, no paired
    //    iPhone, replies/reactions echo locally). Dedicated watchOS 26.5 simulator by UDID.
    'ui-watch': {
      type: 'xcodebuild-test',
      project: 'apple/Haven.xcodeproj',
      scheme: 'HavenWatchUITests',
      xcodegen: true,
      // A DEDICATED, UNPAIRED watch: "Haven UI Watch (46mm)", watchOS 26.5 Series 11. The shared
      // Series 11 (844E45C8…) is paired with an iPhone 17 Pro Max that has no Haven installed, so
      // ~45 s after boot appconduitd processed the companion's deletion list and UNINSTALLED the
      // watch app mid-run — the 4th test then failed "application … is not running" (2026-10-07).
      destination: 'platform=watchOS Simulator,id=A5C0E9C1-547F-4B2C-8065-FA8CB7FA69DC',
      env: { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' },
      extraArgs: ['-parallel-testing-enabled', 'NO'],
      shutdownSimulator: true,
      description: 'watchOS UI tests (HavenWatchUITests, demo mode)',
    },

    // ── macOS: the native HavenMac scheme has no XCTest target (its logic is covered by the core
    //    Rust suite), so the meaningful gate is that it compiles cleanly on the macOS destination.
    macos: {
      type: 'xcodebuild-test',
      action: 'build',
      platform: 'macos',
      project: 'apple/Haven.xcodeproj',
      scheme: 'HavenMac',
      xcodegen: true,          // apple/Haven.xcodeproj is generated + gitignored — regenerate so the
                               // compiled source list is the tree's, never a previous run's
      destination: 'platform=macOS',
      env: { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' },
      description: 'macOS build (HavenMac scheme)',
    },

    // ── Apple LOGIC tests: HavenLogicTests is host-less and FFI-less by design (pure Swift files
    //    listed explicitly in project.yml), so it runs on the Mac in seconds with no simulator and
    //    no signing. Until this suite existed it ran ONLY in .github/workflows/apple-tests.yml —
    //    `ios` runs the UI tests and `macos` is build-only, so ~360 Swift tests (media upload plan,
    //    relay-first media, heavy-work gate, call audio gate, link-preview SSRF guard, safety words,
    //    Instagram import, Watch wire…) were never part of the release gate.
    'apple-logic': {
      type: 'xcodebuild-test',
      vm: true, // macOS tests run in the QA VM (see _shared/qa-vm), not on this Mac
      platform: 'macos',
      project: 'apple/Haven.xcodeproj',
      scheme: 'HavenLogicTests',
      xcodegen: true,
      destination: 'platform=macOS',
      env: { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' },
      description: 'Host-less Swift logic tests (HavenLogicTests, macOS)',
    },

    // ── macOS hosted unit tests for the FFI-backed stores (FeedStore, SharedStore, MediaStore,
    //    RelayMailboxStore, SelfSync, HistoryHandoff, CallManager signalling…). The stores are process
    //    singletons over the real HavenFFI macOS slice, so the tests run INSIDE the isolated UI-test
    //    host (com.blaineam.kith.uitesthost — never com.blaineam.kith or the qa.stub), against a wiped
    //    container, offline (HAVEN_NO_NET in the scheme), with second HavenSocial identities standing
    //    in for friends. No simulator and no UI automation.
    //    Runs through Scripts/apple-unit-cov.mjs (a cmd suite, not xcodebuild-test): the sandboxed host's
    //    coverage archive is unreadable to xccov, so the script runs the tests AND turns the host's own
    //    flushed profile (CoverageHook.c) into `soren-coverage` lines for apple/HavenApp + apple/Shared.
    'apple-unit': {
      type: 'cmd',
      cmd: 'node',
      args: ['Scripts/apple-unit-cov.mjs'],
      env: { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' },
      coverageFloor: 66, // ratchet up, never down; measured 66.5% 2026-10-12
      description: 'macOS hosted unit tests (HavenMacUnitTests inside the isolated UI-test host) + hosted line coverage',
      tags: ['apple'],
    },

    // ── Apple Watch companion: compile gate. HavenWatch ships embedded in the iOS app but no other
    //    suite builds its scheme, so a watch-only compile error would first surface at archive time.
    //    Generic destination → no simulator is booted.
    'watch-build': {
      type: 'xcodebuild-test',
      action: 'build',
      project: 'apple/Haven.xcodeproj',
      scheme: 'HavenWatch',
      xcodegen: true,
      destination: 'generic/platform=watchOS Simulator',
      env: { DEVELOPER_DIR: '/Applications/Xcode.app/Contents/Developer' },
      description: 'watchOS companion builds (HavenWatch scheme, generic simulator)',
    },

    // ── Android: JVM unit tests always; instrumented (connected) tests boot the
    //    `haven_phone` AVD on demand (reusing a running emulator when present),
    //    poll for full boot, then run — gracefully skipped if it can't boot.
    //    JAVA_HOME pinned to 17; ANDROID_HOME + platform-tools/emulator are put
    //    on PATH by the runner (both are commonly unset in the shell). The
    //    emulator is LEFT RUNNING after the run for faster reruns (stopEmulator).
    // ── Android NATIVE library. This has to run before `android`, and it is in the release gate,
    //    because NOTHING else rebuilds it: `compileDebugKotlin` and `testDebugUnitTest` compile
    //    Kotlin against the GENERATED BINDINGS and never look at the .so those bindings call into.
    //
    //    That is not hypothetical. The preview work added FFI functions, the Kotlin bindings were
    //    regenerated, the Android suite went green — and the app died on every launch with
    //    `UnsatisfiedLinkError: undefined symbol: uniffi_haven_ffi_fn_func_link_constraint`,
    //    because the jniLibs .so was three weeks old. A compile-only gate cannot see that; it is a
    //    launch crash, not a build error, and the class-init failure is cached so every subsequent
    //    attempt is rejected too.
    'android-native': {
      type: 'cmd',
      cmd: 'bash',
      args: ['build-rust.sh'],
      cwd: 'android',
      description: 'Android jniLibs (libhaven_ffi.so) are rebuilt from the current core',
    },

    android: {
      type: 'gradle',
      cwd: 'android',
      unit: 'testDebugUnitTest',
      connected: 'connectedDebugAndroidTest',
      javaHome: '/opt/homebrew/opt/openjdk@17',
      androidHome: '/opt/homebrew/share/android-commandlinetools',
      avd: 'haven_phone',
      // bootEmulator: true (default) — set false to only use an already-running one.
      // stopEmulator: false (default) — leave the emulator up between runs.
      description: 'Android unit + (emulator) connected tests',
    },

    // ── Android JVM unit tests ONLY — no emulator. Same task as `android`'s unit half, for quick
    //    local runs and for hosts where an AVD can't boot. `android` stays the release gate.
    'android-unit': {
      type: 'gradle',
      cwd: 'android',
      unit: 'testDebugUnitTest',
      javaHome: '/opt/homebrew/opt/openjdk@17',
      androidHome: '/opt/homebrew/share/android-commandlinetools',
      bootEmulator: false,
      description: 'Android JVM unit tests (no emulator)',
    },

    // ── Android JVM unit-test LINE COVERAGE (JaCoCo). Prints soren-coverage for Haven's own app
    //    sources — generated UniFFI Kotlin and tests excluded; instrumented tests not counted.
    'android-cov': {
      type: 'cmd',
      cmd: 'node',
      args: ['Scripts/android-cov.mjs'],
      env: { JAVA_HOME: '/opt/homebrew/opt/openjdk@17', ANDROID_HOME: '/opt/homebrew/share/android-commandlinetools' },
      coverageFloor: 38, // ratchet up, never down; measured 38.3% 2026-10-13
      description: 'Android JVM unit-test coverage (JaCoCo) for Haven app sources',
      tags: ['android'],
    },

    // ── Android RELEASE configuration (R8 minify + obfuscation), run on an emulator. Every suite
    //    above tests the debug build, which R8 never touches — yet Haven's FFI (JNA + UniFFI) and
    //    its JNI entry point look classes, fields and methods up BY NAME, so a missing keep rule in
    //    android/app/proguard-rules.pro is a crash that only release has. This builds the `minified`
    //    build type (release's R8 config, debug-signed, its own applicationId), runs the
    //    MinifiedSmokeTest flows (identity, feed, text + photo post, settings, demo DM, call
    //    start/end) plus ConnectionServiceTimeoutTest on cleared installs, and fails on any R8
    //    signature in the app's logcat. In the release gate. Needs an emulator (boots haven_phone
    //    if none is running, and shuts it down again).
    'android-minified': {
      type: 'cmd',
      cmd: 'node',
      args: ['Scripts/android-minified-smoke.mjs'],
      env: { JAVA_HOME: '/opt/homebrew/opt/openjdk@17', ANDROID_HOME: '/opt/homebrew/share/android-commandlinetools' },
      description: 'Android R8-minified build: smoke flows across the JNA/UniFFI boundary on an emulator',
      tags: ['android', 'release'],
    },

    desktop: {
      type: 'cargo',
      cwd: 'desktop/src-tauri',
      description: 'Tauri desktop Rust tests',
    },
    // Line coverage of the desktop client's OWN code (Rust src-tauri/src via instrument-coverage +
    // Xcode llvm-cov; ui/app.js via node coverage), as `soren-coverage:` lines. Heavy — a full
    // instrumented build of the crate — so run it through buildq. See Scripts/desktop-cov.mjs.
    'desktop-cov': {
      type: 'cmd',
      cmd: 'node',
      args: ['Scripts/desktop-cov.mjs'],
      coverageFloor: 78, // ratchet up, never down; measured 78.8% (rust 77.9 + app.js 80.8) 2026-10-13
      description: 'Desktop (Tauri) own-code line coverage: Rust src-tauri + ui/app.js',
    },
    'desktop-ui': {
      type: 'node-check',
      files: ['desktop/ui/app.js'],
      description: 'desktop web UI syntax check',
    },

    // ── Desktop web UI LOGIC (not just syntax): the i18n tables (six export-compliant languages,
    //    placeholder parity with English, every t("key") the UI uses is defined) and app.js's pure
    //    helpers, lifted verbatim out of the shipped scripts into a node:vm sandbox.
    'desktop-ui-test': {
      type: 'cmd',
      cmd: 'node',
      args: ['--test', 'desktop/ui/ui.test.mjs', 'desktop/ui-test/app.dom.test.mjs', 'desktop/ui-test/app.regressions.test.mjs', 'desktop/ui-test/app.webclient.test.mjs', 'desktop/ui-test/desktop-cov.test.mjs', 'desktop/ui-test/emoji-data.test.mjs', 'desktop/ui-test/emoji-gif.test.mjs'],
      description: 'Desktop UI i18n + pure-helper tests + whole-app.js DOM-stub tests (node --test)',
    },

    // ── Website /open landing page: the #fragment → haven:// link detection every shared link
    //    lands on when the app does not intercept it.
    web: {
      type: 'cmd',
      cmd: 'node',
      args: ['--test', 'web/open/open.test.mjs'],
      description: 'Website /open link detection (node --test)',
    },

    // ── Haven Plus (optional paid tier): the guard that keeps entitlement out of wire/relay/push/extension
    //    code, the shared limits table (docs/paid-tier.json) and the nine-locale support note. The
    //    per-platform gate tests (Apple PlusTierTests via apple-logic, Android PlusPolicyTest, desktop
    //    ui.test.mjs via desktop-ui-test) read the same table.
    'paid-tier': {
      type: 'cmd',
      cmd: 'node',
      args: ['--test', 'Scripts/check-paid-tier.test.mjs'],
      description: 'Haven Plus guard: no entitlement on the wire, table + locale checks (node --test)',
    },

    // ── Blind push relay (Cloudflare Worker, push/worker.js): its security contract run offline —
    //    signed registration, no existence oracle, report-only moderation ledger with no reporter,
    //    rate limit, APNs payload shapes — against an in-memory KV and a recording fetch stub. It also
    //    verifies a registration signature produced by the Rust core (shared vector).
    'push-worker': {
      type: 'cmd',
      cmd: 'node',
      args: ['--test', 'push/worker.test.mjs'],
      description: 'Push relay worker tests (node --test, no network)',
    },

    // ── The web client's service worker (web-client/sw.js): it shows a content-free notification
    //    for a push, and nothing else — in particular it has no fetch handler. Run offline in a
    //    fake ServiceWorkerGlobalScope.
    'web-push-sw': {
      type: 'cmd',
      cmd: 'node',
      args: ['--test', 'web-client/sw.test.mjs'],
      description: 'Web client service worker tests (node --test, no network)',
    },

    // ── The web client in a REAL browser against a native engine hosting a real relay: linking,
    //    posts and media both ways, storage at rest, then what a person does with it — video and
    //    voice playback under the page's security policy, carousels, the grid viewer, story swipes,
    //    songs. Builds the wasm client first; run it through buildq. See Scripts/web-smoke.mjs.
    'web-client-browser': {
      type: 'cmd',
      cmd: 'node',
      args: ['Scripts/web-smoke.mjs'],
      description: 'Web client end to end in a headless browser (builds the wasm client)',
    },

    // ── Desktop (Tauri) BINARY. `desktop` above runs the crate's tests and `desktop-ui` is a JS
    //    syntax check — neither of them ever produces the app. A crate whose tests pass can still
    //    fail to link an actual binary (a native dependency that resolves for `cargo test` but not
    //    for the bin target, a missing system lib), and until this suite existed the Tauri app was
    //    never built by any gate: `macos` builds the NATIVE HavenMac app, which is a different
    //    product entirely. Debug, because that is what the e2e fleet runs.
    'desktop-build': {
      type: 'cmd',
      cmd: 'cargo',
      // The `qa` profile (optimized, wraps on overflow like release, keeps the debug-only QA hooks)
      // — the exact binary the e2e fleet runs, so this build is not wasted and the gate checks it.
      args: ['build', '--profile', 'qa', '--bin', 'haven-desktop'],
      cwd: 'desktop/src-tauri',
      description: 'Tauri desktop binary actually links (haven-desktop, qa profile)',
    },

    // ── Full cross-device E2E: iOS sim + Android emu + macOS HavenStub (relay
    //    host + friend account) + Tauri desktop on one fleet account. Exercises
    //    every in-app action (posts/stories/DMs/reactions/comments/files/music/
    //    captions/profile/circles), asserts convergence on EVERY device, and
    //    gates on propagation-latency budgets with a run-over-run regression
    //    check (build/e2e-history.jsonl). The mac leg is ALWAYS the isolated
    //    HavenStub — the personal account/container is never touched.
    //    Needs: DEBUG builds of all four clients (see docs/QA.md "qa-cmd v2").
    // The release gate runs in the Tart QA guest (silent: no audio pass-through) with the Android emulator
    // in a container on a KVM host, so no simulator, emulator, stub, desktop app or sound device runs on
    // this Mac (docs/QA.md, "e2e in the QA guest"). Only the builds stay here.
    e2e: {
      type: 'cmd',
      cmd: 'node',
      args: ['Scripts/qa-e2e-vm.mjs'],
      description: 'Full cross-device E2E (iOS+Android+macStub+Tauri) with perf gates, run in the QA guest',
      tags: ['e2e', 'relay', 'perf'],
      // The release gate: the `responsive` step's perf fields must be present (absent = FAIL).
      // Steps picked by hand stop at the first red (a debugging loop); a share of the gate runs to its end like the whole.
      env: { E2E_REQUIRE_PERF: '1', E2E_REQUIRE_ANDROID: '1', ...(process.env.E2E_STEPS ? {} : { E2E_FAIL_FAST: '0' }) },
      // Whole on one machine; `soren … --shard K/N` runs an even share, each with a fleet of its own (docs/QA.md, "e2e on
      // GitHub"). A piece holds steps that build on each other; the numbers are minutes. e2e-split.test.mjs fails when a
      // step of the harness is in no piece.
      split: {
        env: 'E2E_STEPS',
        always: 'circle',
        pieces: {
          'newfriend,profile': 5, 'post,media,story,file,music,react,comment': 14, 'dm,audience': 6, 'relayfirst,progress': 8,
          call: 18, 'screenshare,callgate': 10, emoji: 8, satellite: 15, 'launch,responsive': 8, 'invite_offline,relayhistory': 8,
          multirelay: 22, terms: 2,
        },
      },
    },

    // The same fleet on this Mac's own simulator/emulator. Not a gate: for debugging a guest-only problem.
    'e2e-host': {
      type: 'cmd',
      cmd: 'node',
      args: ['Scripts/qa-e2e-full.mjs'],
      description: 'Full cross-device E2E run natively on this Mac (debugging only)',
      tags: ['e2e-host'],
      env: { E2E_REQUIRE_PERF: '1' },
    },

    // ── The e2e harness's OWN unit tests. Only one piece of that harness can invent a failure
    //    rather than find one — the dump-channel freshness decision — so it is the piece that gets
    //    tested here, off the fleet, in under a second. It is in the release gate for the same
    //    reason `e2e` is: a check that can fail a release must not itself be unverified, and this
    //    one needs no simulator, no emulator and no relay to run.
    'qa-harness': {
      type: 'cmd',
      cmd: 'node',
      args: ['--test', 'Scripts/lib/dump-freshness.test.mjs', 'Scripts/lib/e2e-steps.test.mjs', 'Scripts/lib/multirelay.test.mjs',
             'Scripts/lib/screenshare-flow.test.mjs', 'Scripts/lib/clock-subtraction.test.mjs',
             'Scripts/lib/location-permission.test.mjs', 'Scripts/lib/e2e-split.test.mjs'],
      description: 'e2e harness unit tests (dump-channel freshness + step decisions + multirelay + screenshare flow)',
      tags: ['e2e'],
    },

    // ── Fabric / path-proxy / WebSocket hairpin (Mac host + sim/emu consumers).
    //    Automated gate for Haven-first policy + free-CF-compatible call hairpin.
    //    Multi-device (iOS sim / Android emu / Mac) points at the Mac host path proxy;
    //    this suite proves the server side without requiring a physical device farm.
    fabric: {
      type: 'cargo',
      cwd: 'core',
      package: 'haven-net',
      args: ['--test', 'path_proxy_hairpin'],
      description: 'Path proxy + WebSocket hairpin + Haven-first DERP policy',
      tags: ['fabric', 'relay'],
    },

    // (Run LAST — see the note above: the VMs stay off the box while the e2e fleet needs the cores.)
    // ── Desktop acceptance VMs (UTM). These LAUNCH the VM and report it up; there
    //    is no in-guest test agent wired yet, so success = "VM launched" (honestly
    //    labelled). When a guest smoke agent exists, add a `guest: { host, user,
    //    cmd }` block and the leg will ssh in and run it. See docs/QA.md. Driven by
    //    UUID (two VMs can share a name). Missing UTM/VM ⇒ the leg SKIPS, not hangs.
    // Both run on the NAS (nas-vm: fresh, networkless guest per run), not UTM, so the Mac stays
    // free. Launch-level checks: the real desktop session comes up and answers. Set
    // SOREN_VM_DOCKER_HOST=ssh://<nas> (already in the owner's environment).
    'vm-linux': {
      type: 'nas-desktop',
      desktop: 'debian13-kde',
      run: 'uname -srm && test -n "$(ls /run/user/1000 2>/dev/null)" && echo desktop-session-ok',
      description: 'Boot the Debian 13 KDE desktop VM on the NAS and check its session answers',
    },
    'vm-windows': {
      type: 'nas-desktop',
      desktop: 'windows11',
      run: 'ver',
      description: 'Boot the Windows 11 desktop VM on the NAS and check its session answers',
    },

    // ── Desktop (Tauri): the Rust side tests + a JS syntax gate on the web UI.
  },

  // `soren migrate Haven` runs these (the FFI migration harness rides in both).
  migration: ['migrate', 'core'],

  // Suites whose green is the release gate (documented in docs/QA.md).
  release: {
    // `e2e` is a gate, not a nice-to-have. It sat broken at bootstrap for long enough that nothing
    // in it had run — a suite nobody notices is dead is worse than no suite, and the only way it
    // gets noticed is by blocking a release.
    //
    // `desktop-build` is here because `desktop` (crate tests) and `desktop-ui` (JS syntax) between
    // them never produce the Tauri app, and `macos` builds the native HavenMac app, which is a
    // different product.
    // ui-ipad / ui-mac / ui-watch: every screen's UI tests on each Apple platform (owner, 2026-10-06:
    // "the fixes should land on main and be part of the release gate"). ui-mac needs macOS Automation
    // Mode without an auth prompt on the gate Mac (`automationmodetool enable-automationmode-without-authentication`).
    requireGreen: [
      'core', 'fabric', 'apple-logic', 'apple-unit', 'ios', 'ui-ipad', 'ui-mac', 'ui-watch', 'macos', 'watch-build', 'android-native', 'android', 'android-minified',
      'desktop', 'desktop-ui', 'desktop-ui-test', 'desktop-build', 'push-worker', 'web', 'qa-harness', 'e2e', 'web-push-sw', 'web-client-browser',
    ],
  },
};
