# Dependency pinning and verification

Everything that ends up in a build or a release is pinned, and a guard fails CI when something floats.
This page lists where each pin lives and the one command that refreshes it.

| What | Pinned by | Refresh |
| --- | --- | --- |
| Android libraries and Gradle plugins | `android/gradle/verification-metadata.xml` (SHA-256 of every artifact; Gradle refuses any other bytes) | `Scripts/android-refresh-verification.sh` (on a shared Mac: `buildq --gradle -- Scripts/android-refresh-verification.sh`) |
| Gradle itself | `distributionSha256Sum` in `android/gradle/wrapper/gradle-wrapper.properties`; wrapper jar checked by `gradle/actions/wrapper-validation` | Take the new `.sha256` from services.gradle.org |
| Rust crates | `core/Cargo.lock`, `desktop/src-tauri/Cargo.lock`; builds use `--locked`; `cargo deny` runs on every change and weekly | `cargo update -p <crate>` and commit the lockfile |
| Rust toolchain | one exact `toolchain: N.N.N` in every workflow | change all of them together; the guard fails if they differ |
| `cargo install` tools | `--version <exact> --locked` | edit the version |
| CI-only node tools (Playwright, wrangler) | `tools/ci-node/*/package-lock.json`, installed with `npm ci --ignore-scripts` | edit `package.json`, run `npm install --package-lock-only`, commit both |
| GitHub Actions | full commit SHA with a `# vX.Y.Z` comment | Dependabot |
| Docker base images and rclone | `@sha256:` digest | `Scripts/docker-digest.sh image:tag` |
| XcodeGen | `Scripts/install-xcodegen.sh` (release archive, SHA-256 checked) | edit version and digest in that script |
| Tamarin | tap commit and version in `.github/workflows/security-proofs.yml` | edit both |

After a dependency bump on Android, run the Gradle refresh command, look at the diff (every changed hash
should belong to something you meant to change) and commit it with the bump. Dependabot's Gradle pull
requests need the same step before they pass.

The guard is `Scripts/check-floating-installs.rb` (tests in `Scripts/check-floating-installs.test.mjs`).
It runs in the `dependency-audit` workflow next to `Scripts/check-actions-pinned.sh`. A deliberate exception
carries `floating-ok: <reason>` on the same or the previous line.
