# Security Audit

- **Last audit:** 2026-12-09 (AI-assisted, Claude, iterative loop)
- **Audited commit:** 84781518e9deae593c7ce5ea1661583486c1dc4a
- **Result:** owner action pending
- **Method:** see AUDIT-PROMPT.md template (checklist + fix-until-clean loop). Two passes: a full pass with fixes, then a re-read of every changed file (one compile-level fix). Rust core, relay, net and desktop crates were built and their unit tests run; Apple and Android edits were not compiled locally and rely on CI.

## Findings fixed
| # | Severity | Area | Summary | Fix commit |
|---|----------|------|---------|------------|
| 1 | High | Media refs (core, Android) | Peer-supplied media ref used as a file name; could delete or write files outside the media dir. Now one safe name, hostile refs map to a name nothing matches | 4777084 |
| 2 | High | Relay logging | Circle ids, interface JSON (token, TURN password) printed to persisted stdout; cloudflared request log on by default; launchd log file | 4777084 |
| 3 | High | Relay sibling scope | A sibling (enrolled on any member's word) could PUT any non-circle key, including `haven/relay/__interface__`. Writes now denied except media and the circle's own mailbox | 4777084 |
| 4 | High | Dependency | serde_json 1.0.154 stack overflow on hostile JSON (RUSTSEC-2026-0649/0650), both lockfiles | 4777084 |
| 5 | Medium | Relay announce | Epoch-key open path never verified the signature, so any member could forge the announce owner. Sender reported only after verification | 4777084 |
| 6 | Medium | Relay HTTP auth | Node id outside the signed transcript: upper-case hex bypassed the nonce replay cache | 4777084 |
| 7 | Medium | Apple | Per-circle Face ID lock could be turned off with no authentication | 4777084 |
| 8 | Medium | Apple Watch | Watch mirrored locked circles (list and thread text) | 4777084 |
| 9 | Medium | Desktop | `haven://` link auto-connected and admitted the sender with no prompt | 4777084 |
| 10 | Medium | Android | Spoofable `EXTRA_REFERRER` could trigger an Assistant auto-dial | 4777084 |
| 11 | Medium | Android | Share target accepted `file://` and Haven's own provider URIs | 4777084 |
| 12 | Medium | Android | No `dataExtractionRules`: device-to-device transfer of state not blocked | 4777084 |
| 13 | Medium | Core DM ratchet | Receiver advanced the delete-on-use ratchet before verifying the signature: forged envelopes burned a contact's keys | 84781518 |
| 14 | Low | Core FFI | `&sender_hex[..16]` slice panics on a short sender while holding the state lock | 4777084 |
| 15 | Low | Dependencies | `heapless` 0.7 (4 advisories) dropped via postcard default features; serde and pin-project-lite yanked versions updated | 84781518 |
| 16 | Low | CI | Third-party actions pinned to SHAs (dtolnay with explicit toolchain); `workflow_dispatch` input moved out of `run:` interpolation; cargo-audit workflow; CODEOWNERS | 84781518 |
| 17 | Low | Relay hosting | Sample S3 compose shipped default credentials; now required | 84781518 |
| 18 | Low | Android | Debug/info logging in release builds stripped by R8 | 84781518 |
| 19 | Info | Docs | `docs/SECURITY.md` claimed engine state is unreadable on a locked device; rewritten to match reality | 84781518 |

## Accepted risks (do not re-raise)
- Android and relay cleartext HTTP to relays: documented design, all payloads sealed end to end.
- Relay container runs as root: documented NAS choice.
- Push worker `/notify` and `/call` unauthenticated: payloads are content-free.
- `curve25519-dalek` RUSTSEC-2026-0620: AVX-512 backend not built on stable (ignored in `.cargo/audit.toml`).
- `androidx.security:security-crypto` kept (owner decision).
- Relay no-logs rule: absolute; nothing here adds logging.
- gitleaks hits on full history (5): test vectors, a docs sentence and a `UserDefaults` key name, no live secrets.

## Owner action required
- **Encrypted engine state at rest and backup exclusion** (all platforms): DONE. The state is sealed under a random key in the Keychain, Android Keystore or desktop key store (`core/haven-p2p/src/statebox.rs`), and Apple backups include it only with identity recovery on.
- **Sibling relays still read the non-circle namespaces** (self-sync, invite lanes, devrosters) because mesh replication pulls `haven/`. Scoping that, or making siblings owner-vouched only, changes relay replication.
- **Repo settings (GitHub, owner only): WON'T FIX (owner decision 2026-12-20).** No branch protection or ruleset on `main` or `v*` tags, and `sha_pinning_required` stays off. Required protection would block AI sessions from releasing by pushing straight to `main`, so this is deliberately not applied and should not be raised again. CODEOWNERS is kept but only bites if protection is ever enabled.
- First-party `actions/*` are still on major tags (Dependabot covers them).
- Remaining Tier 2/3 items from the 2026-12-07 audit not done here: relay free-storage/DoS caps and GC, signing-transcript length prefixes, zeroize, spoofable push sender checks, web client on its own origin, cloudflared binary checksum in Docker, `cargo deny`. Done since: Gradle dependency verification (`android/gradle/verification-metadata.xml`), locked-circle FLAG_SECURE (`SecureWindow.kt`).
- Per-circle lock: rename, leave and relay changes are still reachable on an unlocked phone while the circle is open.
- A concurrent worktree (`~/Worktrees/haven-sec`) holds separate security work; reconcile before merging it.

## History
| Date | Commit | Passes | Result |
|------|--------|--------|--------|
| 2026-12-09 | 84781518 | 2 | owner action pending |
