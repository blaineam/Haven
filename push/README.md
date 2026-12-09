# Haven push relay (Cloudflare Worker)

A **blind** APNs sender: it only maps `nodeId → device token` and forwards **encrypted**
payloads. Content is decrypted on-device by the app's Notification Service Extension. APNs
is free; the Worker is free to 100k req/day (~$5/mo at 10M). No third-party SDK, no content.

## Deploy (≈5 min)
1. Apple Developer → Keys → create an **APNs Auth Key** (.p8). Note the **Key ID** + your **Team ID**.
2. `npm i -g wrangler && wrangler login`
3. `wrangler kv namespace create TOKENS` → paste the `id` into `wrangler.toml`.
4. Secrets:
   ```
   wrangler secret put APNS_KEY      # paste the .p8 file contents
   wrangler secret put APNS_KEY_ID   # 10-char Key ID
   wrangler secret put APNS_TEAM_ID  # 8ZVSPZYSVF
   wrangler secret put SOURCE_SALT   # any long random string; see "Registration limits"
   ```
   `SOURCE_SALT` is not optional in practice: set it before the first deploy and keep it. Without it the
   worker still works, but the per-source limits only hold inside one isolate (see "Registration limits").
5. `wrangler deploy` → note the `https://haven-push.<you>.workers.dev` URL.

## API
- `POST /register { nodeId, token, sandbox?, platform?, ts, sig }` — the app calls this with its APNs token.
- `POST /unregister { nodeId, token, ts, sig }` and `POST /unregister-voip { nodeId, token, ts, sig }` — the
  app calls these when notifications are turned off (or its identity is erased). `sig` is the identity
  signature (the same one a registration uses) over `unregister-v1:<token>` / `unregister-voip-v1:<token>`,
  so no registration signature can be replayed as one and nobody else can remove your token. The token is
  removed; `/unregister` also stops the storage-owner nudge if it used the same token. Idempotent; answers
  `{ok:true}` whether or not the token was there.
- `POST /notify { nodeId, ciphertext }` — sender/mailbox calls this to wake an offline peer;
  `ciphertext` = base64 of the circle-sealed blob the NSE will decrypt.

## App side (still to wire — see docs/NOTIFICATIONS.md)
- Add a **Notification Service Extension** target that decrypts `e` via the Rust core and
  rewrites the alert. Needs a **Keychain access group / app group** so the extension can read
  the identity seed.
- `registerForRemoteNotifications`, POST the token to `/register`.
- Call `/notify` on the mailbox-upload path (offline recipient).

Dev builds use the sandbox: register with `sandbox: true`.

## Android wake-up via FCM (optional)

Android has no APNs, so a pocketed phone that the OS has killed only hears about a DM when the app is
reopened. The worker can ring it with a **content-free FCM data message** — a doorbell, nothing else.
The app then pulls and decrypts the real message from its relay. Google sees timing + the device's push
token, never content (the same level of metadata Apple sees for APNs).

- `POST /register { nodeId, token, platform:"android", ts, sig }` — `token` is the FCM registration token;
  `sig` is the identity signature over `fcm-v1:<token>` (the prefix keeps it disjoint from APNs/`/flag`).
- `/notify` and `/call` send `{ w:"1" }` (`c:"1"` for a call, 45 s TTL) at high priority to Android tokens.
  A dead token (FCM `UNREGISTERED`/404/`INVALID_ARGUMENT`) is pruned automatically.
- **Off until configured:** with no `FCM_SERVICE_ACCOUNT` secret the worker never calls FCM and Android
  simply stays on its foreground service.

### Owner setup
1. Firebase console → create a project (no Analytics) → add an **Android app** `com.blaineam.haven`.
2. Project settings → Service accounts → **Generate new private key** (JSON).
3. `wrangler secret put FCM_SERVICE_ACCOUNT < key.json` then `wrangler deploy`.
4. Build the Android app with the Firebase web-app values (Project settings → Your apps): Gradle
   properties `havenFcmProjectId`, `havenFcmAppId`, `havenFcmApiKey`, `havenFcmSenderId`, or the env vars
   `HAVEN_FCM_PROJECT_ID`, `HAVEN_FCM_APP_ID`, `HAVEN_FCM_API_KEY`, `HAVEN_FCM_SENDER_ID` (CI secrets).
   No `google-services.json` and no Gradle plugin are used.
5. In the app: Settings ▸ Connection ▸ **Push wake-up (Google)** (default off; hidden when the build has no
   Firebase values or the phone has no Play services).

## Browser wake-up via Web Push (optional)

A browser linked to an account (the web client, `docs/WEB-PARITY.md`) can be rung while its tab is
closed. Like the Android wake, it is a **doorbell with no content**: the worker POSTs an empty,
VAPID-signed request to the browser's push endpoint, the browser's service worker shows "something
new is waiting", and the page fetches and decrypts the real thing from the circle's relay when it
is opened. The push service (Google, Mozilla, Apple or Microsoft, depending on the browser) learns
that this browser was rung and when — never by whom, about what, or which Haven account it is.

- `GET /webpush` → `{ key }`, the VAPID public key a browser subscribes with. 404 until configured.
- `POST /register { nodeId, platform:"web", token, deviceId, cred, credSig, ts, sig }` — `token` is
  the subscription's endpoint URL. A browser holds **no account key**, so this registration is
  authorized differently from a phone's: `cred` is the credential the account signed for this
  device (its signed bytes; `credSig` the Ed25519 half of the account's signature), and `sig` is the
  **device** key's signature over `webpush-v1:<endpoint>`. The worker checks that the account signed
  the credential, that the credential marks the device as a browser, that it names the key that
  signed, and that the endpoint belongs to a known push service. Filed under the account's node id,
  so `/notify` and `/call` ring it with no change on the sender's side.
- A registration lasts 30 days; a live browser renews it on every visit. A dead endpoint (404/410)
  is pruned.
- Every route answers with `Access-Control-Allow-Origin: *`: the web client is served from each
  circle's own relay, so its origin is not known in advance. That is safe here — the worker has no
  cookies and no ambient authority; every route that changes anything is authorized by a signature
  in the body.
- `POST /unregister-web { nodeId, deviceId, ts, sig }` — the ACCOUNT revokes a browser: `sig` is
  the account key's signature over `webpush-revoke-v1:<deviceId>`. The worker drops that browser's
  endpoint and remembers the device id (up to 64 per account), so its credential files nothing
  again. The apps send this when a browser is revoked, and keep sending until the worker answers.
- `POST /unregister-web { nodeId, deviceId, token, ts, sig, cred, credSig }` — a browser turns its
  OWN notifications off: the credential the account signed for it names its device key, and that key
  signs `webpush-off-v1:<endpoint>`. Only that endpoint of that browser is removed; it is not a
  revocation (the browser may register again) and the answer is the same whether or not the row existed.
- **Limit:** the worker cannot see an account's device list, so until that notice arrives a
  revoked browser can still be rung — it learns that something happened, nothing else.
- **Off until configured:** with no VAPID keys the worker never speaks Web Push, and the web
  client's switch says "not available right now".

### Owner setup
1. Make a key pair: `npx web-push generate-vapid-keys` (prints a public and a private key, both
   base64url).
2. ```
   wrangler secret put VAPID_PRIVATE_KEY   # the private key
   wrangler secret put VAPID_PUBLIC_KEY    # the public key (not secret; kept beside its pair)
   wrangler secret put VAPID_SUBJECT       # a contact the push services can reach: https://… or mailto:…
   ```
3. `wrangler deploy`.

Changing the key pair later invalidates every browser's subscription; each one re-subscribes the
next time its owner opens Haven with the switch on.

## /flag limits

`/flag` (moderation reports) is limited in three layers, none of which records a source address:

1. In the worker: a coarse token bucket for the whole endpoint (burst 20, then one per two minutes) and one per reported subject (burst 3, then one per hour). Over the limit the answer is the same `{ok:true}` as success, nothing is written.
2. In the worker, in memory only: a per-isolate source cap (6 per minute) that is discarded with the isolate.
3. At the Cloudflare edge: `cloudflare-flag-ratelimit.json` is a ready-made rate-limiting ruleset (POST `/flag`, 3 per 10 s per source). The owner applies it in the dashboard (Security, WAF, Rate limiting rules) or through the Rulesets API; this repository never calls Cloudflare. Optionally also bind `FLAG_LIMITER` (see `wrangler.toml`).

## Registration limits (audit M1)

The registration routes are open to anyone who can make a key, so they are bounded. None of it stores an address.

- **Shape.** Bodies over 40 KB, unknown `platform`, a node id that is not 64 lower-case hex digits, an APNs/PushKit token that is not 16-100 bytes of hex, or an FCM token outside 100-512 URL-safe characters are refused (4xx) before any signature work.
- **Rate.** 30 requests a minute per source and 20 a minute per node id. The source is a *bucket*, the first 128 bits of a salted SHA-256 of the source: an IPv4 address as it is, an IPv6 address by its /64 (a single IPv6 host owns a whole /64, so every address in it is the same source; an IPv4-mapped IPv6 address counts as the IPv4 it carries). The salt is HMAC(secret, UTC date), where the secret is the Worker secret `SOURCE_SALT` (`wrangler secret put SOURCE_SALT`, part of the deploy steps above), which never leaves the Worker, so the short tags cannot be reversed by trying every IPv4 address. If `SOURCE_SALT` is not set the worker makes a random secret for each isolate (never a constant in the code, never written or logged): the tags are still not reversible, but a source's tag then differs between isolates, so the per-source limits only hold inside one isolate and the daily budget counts a busy source more than once. Set the secret to get the limits as described here. The bucket is held only in the isolate's memory and handed to the Cloudflare rate-limit binding `REG_LIMITER` (which is what makes the limit hold across isolates). The address itself is never written anywhere by the worker and never put in KV, and the bucket changes every UTC day. Over the limit: `429`.
- **Budget.** Hard ceilings per UTC day, counted in the `RegistrationBudget` Durable Object, which stores only counters keyed by short ephemeral tags (a tag is 8 hex digits of a daily-rotating hash, never an address, and the whole record is replaced each day). Kinds are counted separately so one cannot starve another: new keys (default 200), changes (a new or different token, a revocation; 300 together with new keys), renewals of an unchanged row (their own reserve, 400), and the one-time expiry stamp of old rows (their own allowance, 150). A single source (an IPv4 address or an IPv6 /64) can take at most 20 new keys and 40 writes a day, a whole IPv6 /48 at most 30 new keys and 60 writes, and a single node id at most 12 writes a day, so one source or one key cannot use up a shared ceiling. The source slice is 10% of the default day on purpose: a carrier-grade NAT or an office behind one IPv4 address shares it, and twenty new installs a day from one address is ordinary, while taking the whole 200-key day needs ten sources. Each is an env var (`REG_MAX_NEW_PER_DAY`, `REG_MAX_WRITES_PER_DAY`, `REG_MAX_RENEWALS_PER_DAY`, `REG_MAX_LEGACY_PER_DAY`, `REG_MAX_NEW_PER_SOURCE`, `REG_MAX_WRITES_PER_SOURCE`, `REG_MAX_NEW_PER_NET`, `REG_MAX_WRITES_PER_NET`, `REG_MAX_WRITES_PER_NODE`). Over a ceiling, or if the Durable Object cannot be reached, a new key or change is refused with `503` and the app retries on its next launch (fails closed); a renewal is skipped quietly. The per-node rate bucket is charged only after the signature verifies, so a forged request cannot spend a real node's allowance. Without the Durable Object binding the worker falls back to per-isolate counters, which are weaker. Limits of this design, stated plainly: the per-source slices stop a single IPv4 address or IPv6 /64 (and, more loosely, a /48) from taking everything, but an attacker who controls enough separate networks (ten IPv4 addresses, or ten separate IPv6 /48 blocks, at the defaults) can still use up the day's new-key ceiling and delay *new* registrations until the next UTC day, and a renewal can be delayed (not lost) when the renewal reserve is used up; devices registered earlier keep working until their row's expiry, which a later launch refreshes. Shared addresses are the other side of the same trade: everyone behind one carrier-grade NAT address, and everyone in one IPv6 /64 (a school, an office, a home network) share one source slice, 20 new keys and 40 writes a day, and a /48 shares 30 and 60. When a launch event puts more new installs than that behind one address, the extras get `503` (or `429` over the per-minute rate) and register on their next launch, the next day at the latest; renewals have their own reserve and are not held up by the new-key slice. The defaults are env vars (`REG_MAX_NEW_PER_SOURCE` and the others above); raise them for a known event, and lower the day ceilings instead if the aim is to hold the total down. No code path tells a shared address from an abusive one, and the worker does not try, because that would need the address kept.
- **Revocation uses the budget too.** `/unregister-web` for an account with no stored row does nothing and creates nothing; recording a revocation counts as a change and is refused with `503` when over budget, so a client keeps it queued. (A browser revoked before the account had any registration could register later; the next revoke after that registers removes it.)
- **Expiry.** A device row (`<node id>`, `voip:`, `owner:`) is written with a 120-day KV expiry, and a row that holds only browser registrations with 30 days; individual browser entries stop being used 30 days after their last renewal. The row's `seen` field (a day number) records its last renewal. Apps re-register at every launch; the worker spends a write on an unchanged row only when `seen` is more than 30 days old, so a device opened at least every 90 days does not expire, and an abandoned registration disappears by itself; a browser is renewed on each visit and at least weekly while open. The twice-daily cron gives rows written before this change an expiry too (150 per run, from its own allowance; it re-reads each row before writing and skips one that changed, so it cannot undo a removal made at the same moment; KV has no compare-and-set, so a removal landing between the re-read and the write remains a theoretical window of milliseconds). `seen` is a coarse day number, never a time of day. Registrations made by a version before this change that were never removed (notifications already off) expire after 120 days.
- **Removal cannot be undone by an old request.** Each stored token records the client-signed time of its registration (`rts`) and the time this worker received it (`rseen`); an unregister signed earlier than `rts` is ignored while the registration is less than about 12 minutes old, so a captured removal cannot be replayed against a device that has registered again, and a quick off/on does not lose the registration. After that a removal always applies, so a device whose clock ran fast (up to the 5 minutes a signature may be off) and was then corrected can still turn notifications off; the answer is `200` either way. A renewal that rewrites the row (its `seen` day went stale) refreshes the stamp; an unchanged launch does not write, so it keeps the stamp it had. A registration held from before stamps gets one the first time its device is heard from with a valid signature (one write from the renewal reserve). Stated plainly: a removal an attacker withheld and replays within its 5-minute window after the device filed the *same* token again (an unchanged launch, which does not refresh the stamp) still applies; that needs an attacker able to terminate TLS, and costs the owner one launch (the app files again). Clients keep a removal queued until the worker answers `200` (an unknown token also answers `200`); `404`, `401`, `429`, `5xx` and a network failure are retried with backoff and given up after 12 tries.

### Owner deploy steps for this change

Everything is declared in `wrangler.toml`; deploy is one command. Nothing to click in the dashboard, no API call, no KV namespace or secret to add.

```
npm i -g wrangler@latest     # the rate-limit binding needs wrangler 4.36.0 or newer
cd push
wrangler deploy
```

What `wrangler deploy` creates from the config (checked against the Cloudflare docs, December 2026):

- **Workers Rate Limiting binding** `REG_LIMITER`, the exact lines already in `wrangler.toml`:
  ```toml
  [[ratelimits]]
  name = "REG_LIMITER"
  namespace_id = "1002"

    [ratelimits.simple]
    limit = 30
    period = 60
  ```
  `namespace_id` is a string holding a positive integer, unique within your Cloudflare account (change `1002` if another Worker already uses it). `period` can only be `10` or `60` seconds. Counters are per Cloudflare location and eventually consistent ("approximate"), which is why the budget below exists as the hard stop. The docs page does not list plan restrictions or a price for the binding; if `wrangler deploy` is ever refused for it, delete that block and redeploy: the worker then relies on its in-memory per-source and per-node limits and the daily budget.
- **Durable Object** `REG_BUDGET` (class `RegistrationBudget`, migration `v1`, `new_sqlite_classes`). This is the SQLite-backed kind, which **is available on the Workers Free plan** (free limits: 100,000 requests and 100,000 rows written a day; this uses a few hundred). It holds two counters and a date. If you would rather not use it, delete the `[[durable_objects.bindings]]` and `[[migrations]]` blocks; the worker then counts per isolate only, which is weaker.

The existing zone rule set `cloudflare-flag-ratelimit.json` (for `/flag`) stays **optional** and is independent of this. Optional tuning vars `REG_MAX_NEW_PER_DAY` and `REG_MAX_WRITES_PER_DAY` are commented in `wrangler.toml`. After deploying, `wrangler tail` should show no errors while an app launches, and `wrangler kv key list --binding TOKENS --prefix ledger:` still lists reports as before.

## What the worker stores, and for how long

The worker is a serverless function with one key-value store. It holds nothing else.

| Record | Contents | Lifetime |
|---|---|---|
| `<node id>` | the account's push tokens (APNs, FCM, Web Push endpoint), platform, sandbox flag, up to 10 per account; for browsers, the ids of revoked browsers (up to 64) | until the app unregisters it (notifications turned off, identity erased), the push service reports it dead (APNs 410, FCM unregistered, Web Push 404/410), or 120 days pass without the app renewing it. Browser-only registrations also lapse after 30 days unless the browser renews them (a browser entry inside a row that also holds a phone stops being used after 30 days and is deleted the next time the row is written, at the latest when the row expires). |
| `voip:<node id>` | PushKit tokens, up to 5 per account | until the app unregisters it, APNs reports it dead, or 120 days without a renewal |
| `owner:<node id>` | one APNs token, for the twice-daily "re-mint your mailbox links" nudge | until the app unregisters it, APNs reports it dead, or 120 days without a renewal |
| `ledger:<time>:<tag>` | one report: the reported node id, the word "report", a category of at most 64 characters. `<tag>` is the first 8 bytes of SHA-256(subject, action, category), made only from what the row already holds, so a replayed report lands on the same row; nothing derived from the reporter or the signature is kept (the signature is checked and discarded) | **90 days**, then it is deleted |

Node ids are public keys. Nothing here carries an address, an email, a name or message content, and no
source address is stored on any route. Tokens and node ids go to one place only: Apple's push service
or Google's, as needed to deliver the doorbell to that device. The worker is not told what a
notification is about; the sealed payload it forwards is unreadable to it.

### Report ledger expiry (90 days)

- Every row is written with a 90-day `expirationTtl`, so the store drops it by itself.
- The twice-daily cron also runs `purgeLedger`: it deletes any `ledger:` row whose own timestamp is
  older than 90 days or unreadable. That removes rows written before the TTL existed. It reads key
  names only and runs even when push credentials are not configured.
- The row holds no reporter, no address and no content. It is useful to an authority only if they
  already hold the matching node id.

### Token registry hygiene

Registrations leave in four ways: the app unregisters (`/unregister`, `/unregister-voip`) when notifications are turned off or the identity is erased; the push service reports the token dead; the 10-per-account cap; or the 120-day expiry. Native apps send the unregister signed by the identity key and, if offline, retry on the next launch; when an identity is erased there is nothing left to sign a retry with, so an unsent unregister falls back to the 120-day expiry. A browser that turns notifications off sends `/unregister-web` signed with its own device key (below) and unsubscribes at its push service; if that request cannot be sent, the worker drops the endpoint at the next ring (404/410) or when its 30-day registration lapses.
