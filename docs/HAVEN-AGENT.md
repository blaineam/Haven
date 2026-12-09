# The Haven agent

A small program that runs as **one of your own Haven devices** and posts to your circles when another program tells it to.
There is no Haven-run server to post to: every post is sealed on a device of yours. The agent is such a device, with no screen. It is how
Shoutfetti (or any tool you write) schedules posts to your circles. It lives in `core/haven-agent`.

- **A linked, seedless device.** It never holds your account's master seed. It is added with Haven's normal device link, appears in
  **Settings → Devices** under the name you give it, and can be revoked there like any device.
- **It posts as you**, from that device, only to circles you are in. It never lists or posts to direct messages.
- **It reads nothing from your circles for anyone.** It has no endpoint that returns messages, members, contacts or media.
- The wire contract (version 1) is the one Shoutfetti is written against: `GET /v1/hello`, `GET /v1/circles`,
  `POST /v1/circles/{id}/posts`.

## Set it up

You need a Rust toolchain and, on Linux, `libdbus-1-dev pkg-config nasm`.

```sh
cargo build --release -p haven-agent --manifest-path core/Cargo.toml     # core/target/release/haven-agent
```

1. **Link it to your account** (once). On a device that holds your account use Haven's device link (Settings → Devices) to get a
   code that starts `haven-enroll:`, then:

   ```sh
   haven-agent link 'haven-enroll:…' --name "Shoutfetti on the NAS"
   ```

   Approve the request on your Haven device. The code lives ten minutes. The name is what the Devices list and `GET /v1/hello` show.
2. **Make the token.** It is shown once, stored only as a hash, and a new one replaces the old one at once:

   ```sh
   haven-agent token new
   ```

3. **Run it:**

   ```sh
   haven-agent run                      # http://127.0.0.1:8787, this computer only
   haven-agent run --listen 127.0.0.1:18787
   ```

   Then in Shoutfetti: Social → Haven circles → paste the address and the token.

`haven-agent status` says whether it is linked and has a token. The data folder is `$HAVEN_AGENT_DATA`, or the platform's
application-data folder under `HavenAgent`. It holds this device's key and the agent's journal: **protect it and back it up like a key**,
and never copy it to a second machine (two machines would be the same device).

### Reaching it from another machine

The agent speaks plain `http` **only on a loopback address**; it refuses to start on any other address without TLS. To reach it from
Shoutfetti on another machine, keep the agent on loopback and put a TLS front in front of it:

```sh
tailscale serve --bg --https=443 http://127.0.0.1:8787     # then use https://<machine>.<tailnet>.ts.net
```

or a tunnel (Cloudflare Tunnel, `ssh -L`). Alternatively give the agent a certificate and a non-loopback address itself:

```sh
haven-agent run --listen 0.0.0.0:8443 --tls-cert fullchain.pem --tls-key key.pem
```

The token is a bearer credential: anyone who has it and can reach the agent can post as you. Treat it like a password, and prefer a
private network (a tailnet) over the open internet. Rate limits and a lock-out for wrong tokens are on, but they are a second line.

### Keeping it running

It is a long-running process; run it under your service manager. For systemd:

```ini
[Service]
ExecStart=/usr/local/bin/haven-agent run
Environment=HAVEN_AGENT_DATA=/var/lib/haven-agent
User=haven-agent
Restart=always
```

Do **not** put the token in the unit file, an argument or an environment variable. The agent does not read it from any of them; it only
holds its hash.

## The API

All requests carry `Authorization: Bearer <token>`. Errors are `{ "error": "<code>", "message": "<words>" }`.

| Request | Answer |
|---|---|
| `GET /v1/hello` | `{ "agent": "haven-agent", "api": 1, "device": "<name>", "account": "<8 hex>" }` |
| `GET /v1/circles` | `{ "circles": [{ "id", "name", "members" }] }`: circles this device can post to; never direct messages |
| `POST /v1/circles/{id}/posts` | needs `Idempotency-Key`; JSON `{ "text" }`, or `multipart/form-data` with `text` and **one** `media` file (`image/jpeg`, `image/png`, `video/mp4`). `201 {id, created:true}` or `200 {id, created:false}` for a repeated key |

| Status | `error` | Meaning |
|---|---|---|
| 401 | `token` | missing, wrong or revoked token |
| 404 | `no_circle` | no such circle, or this device left it |
| 409 | `not_member` | the core refused the post |
| 413 | `too_large` | text over 10,000 characters, picture over 25 MiB, video over 128 MiB, or a JSON body over 64 KiB |
| 429 | `busy` | rate limit (`Retry-After` seconds), or an upload already being received |
| 503 | `offline` | the device is not linked or not running yet (`Retry-After: 60`) |
| 400 | `key`, `bad_request`, `bad_media`, `empty` | a malformed request; nothing was posted |
| 422 | `key_reused` | that key was already used for a *different* post; nothing was posted |
| 500 | `internal` | unclear: try again with the same key |

A picture is decoded and written out again, which removes EXIF (GPS, camera) and trailing data, and the camera's rotation is applied
first. A **video is sealed as uploaded**: its metadata cannot be removed without re-encoding it, so strip it before you upload if that
matters. Media is sealed to one circle's key, so a media post goes to exactly one circle (the one in the path).

### The idempotency promise

> One `Idempotency-Key` makes at most one post, however the request is repeated.

Keys are remembered for **90 days** (the contract asks for 30), in `idempotency.jsonl` in the data folder, which is `fsync`ed on every
line and survives restarts. What a repeat gets:

- **The answer was lost.** The repeat finds the key, answers `200 created:false` with the first id, and posts nothing.
- **Two identical requests at once.** Requests for one key are serialised; one posts, the others wait and get `200 created:false`.
- **The agent restarted** (or was killed). The journal is replayed on start.
- **A crash between posting and recording the key.** This is the hard one, and it is made impossible rather than unlikely:
  1. Before it authors anything, the agent writes and syncs an **intent** line holding the key, the post's fingerprint, and the
     post's `created_at`.
  2. It authors the post **at exactly that time**. A Haven event id is a hash of the author and `created_at`, so the same post
     authored at the same time is the same id, and every device folds it into one item.
  3. It flushes the engine's state to disk, then writes and syncs a **done** line, and only then answers `201`.

  If the process dies before step 1 completes, nothing was posted. After step 1: a repeat of the request finds the intent and asks
  the engine whether it holds a post at that time; if so it records it and answers `200`; if not (it died before authoring, or the
  engine lost what it had not yet saved) it authors again **at the same time**, which is the same id even if the first copy had
  already left the machine. There is no order of events in which a crash produces two posts, and no state in which a request is
  answered `201` for a post that is not on disk.
- **A key reused for different content** gets `422 key_reused`, never the first post's id.
- **If the journal cannot be written** (disk full, bad permissions) the agent posts nothing and answers `500`.

What this does *not* promise: that a post authored before a crash was *delivered* to every member before the crash (delivery is the
engine's normal queue and sync, as for any device), and that two different keys with identical text are one post (they are two posts).
`created_at` is the agent's clock, made strictly increasing across restarts; do not run two agents for one account with the same
data folder.

## Security

- **Token.** 256 random bits, shown once, stored as a SHA-256 hash, compared in constant time. Never read from arguments or the
  environment, never logged. `haven-agent token new` replaces it.
- **Transport.** https, or http on a loopback address only. No redirects are followed by Shoutfetti; the agent sends none.
- **No CORS.** The agent never sends an `Access-Control-*` header and `OPTIONS` is not a route, so a web page cannot call it.
- **Limits.** 60 requests burst then 1 per second; 8 wrong tokens then a lock-out per address (checked before the token is compared);
  a 16 KiB header limit, 64 KiB JSON, 128 MiB video; two uploads in memory at once; 64 connections; header and idle timeouts.
  Behind `tailscale serve` or a tunnel every caller shares the front's address, so the lock-out is then global.
- **Logs.** A few fixed lines (`post made`, `listening on …`). Never post text, media, circle ids, keys, tokens or headers. The
  engine's own log is dropped unless `HAVEN_AGENT_ENGINE_LOG=1` is set on purpose.
- **Device key.** It lives in the agent's data folder (`device-roster.json`, `seedless.json`) in a `0700` directory with `0600`
  files, the same files a Haven desktop app keeps for a linked device. It is **not** in the OS keyring: a headless service has no
  login session to unlock one. A stolen data folder is a stolen device: revoke it in **Settings → Devices**, which cuts it off from
  every circle's future keys.
- **What a revoked or removed device sees.** Nothing new. Remove the agent from Devices and it can post no more.

## Tests

`cargo test -p haven-agent --manifest-path core/Cargo.toml` (and CI's `cargo test --workspace`) covers: the journal (restart,
retention beyond 30 days, torn writes, timestamps never repeating); the post path (repeat, lost answer, 16 racing requests, restart, a
crash after the intent, after authoring, and after sending-but-unsaved, journal failure at both writes); the real engine (same
time, same id, one feed item, a flushed post found after restart, no direct-message circles, a picture is sealed and openable); the
HTTP contract (every status, multipart rules, chunked bodies and smuggling); and the security properties above (rate limit, lock-out,
no CORS, loopback-only plain http, https with a certificate, no secrets in the log, argv, environment or data folder).
