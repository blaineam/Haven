# Security

Haven keeps private family photos, messages and calls, so we take security reports seriously and
we are grateful to everyone who sends one.

## How to report a problem

Please report it privately, so it can be fixed before anyone can misuse it:

1. Open this repository's **Security** tab.
2. Choose **Report a vulnerability**.
3. Tell us what you found, how to reproduce it, and which version or commit you tested.

Please do not open a public issue, post in a discussion, or share details elsewhere until a fix is
out. Please also leave real people's photos, messages, keys and recovery phrases out of your report;
made-up test data is plenty.

## What to expect

- A reply within a few days. We will tell you whether we can reproduce it and what we plan to do.
- A fix as quickly as we can make a safe one. If it is serious, we ship it first and talk about it
  afterwards.
- Credit in the advisory and the release notes, unless you would rather stay unnamed.

## What is in scope

Anything that could weaken the promises Haven makes. The parts that matter most:

- **Encryption and keys:** the hybrid X25519 and ML-KEM-768 key exchange, signatures, circle and
  epoch keys, per-device keys, device linking and revocation, and account recovery.
  See [docs/SECURITY.md](docs/SECURITY.md) and [docs/GROUP-KEYING.md](docs/GROUP-KEYING.md).
- **The relay** (`haven-relay` and the relay built into the apps): anything that lets a relay, or
  someone talking to one, read content, forge or replay messages, skip its signed authentication,
  or reach data from another circle. Haven relays are meant to keep no logs.
- **Calls:** signaling, the sealed and signed handshake, and anything that leaks who is calling whom.
- **Notifications:** the blind push path and on-device decryption.
- **Importers, link handling and media parsing:** invite links, imported files, and anything that
  decodes untrusted images, video or audio.
- **Install and update paths:** installers, packages, and anything that could make you run code that
  is not ours.
- **The apps and the website:** iOS, macOS, Android, Windows, Linux and the web client, including
  local storage of keys.

## What is not a vulnerability

- Things already written down in the [threat model](docs/THREAT-MODEL.md) as out of scope or as a
  known limit.
- Someone who already has full control of your unlocked device or your recovery phrase.
- Problems in a relay or storage bucket you run yourself that come only from how you set it up.
- Findings that need a modified or jailbroken device and show no way to affect other people.

If you are not sure, report it anyway. We would rather hear about it.

## Supported versions

Only the latest release of each app, and of the relay, gets security fixes. Please update before
reporting, if you can.

Thank you for helping keep people's families safe.
