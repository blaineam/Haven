// Top-level build file. Plugin versions are declared here and applied per-module.
plugins {
    // AGP 9 compiles Kotlin itself (built-in Kotlin), so there is no org.jetbrains.kotlin.android
    // plugin any more. AGP 9.5.3 brings its own KGP; declaring the Compose compiler plugin at 2.4.21
    // lifts KGP to the matching 2.4.21 — the two must stay on the same Kotlin version.
    // AGP 9 also brought R8's optimized resource shrinking and strict full-mode keep rules
    // (Play vitals flagged the 8.x R8 setup for memory/performance).
    id("com.android.application") version "9.5.3" apply false
    id("org.jetbrains.kotlin.plugin.compose") version "2.4.21" apply false
}
