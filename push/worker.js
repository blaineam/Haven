// Haven push relay — a "blind" APNs sender on Cloudflare Workers.
//
// It knows only `nodeId → device token` and forwards ENCRYPTED payloads; it never sees
// message content (the app's Notification Service Extension decrypts on-device). APNs is
// free; this Worker is free to 100k req/day, then ~$5/mo for 10M. No third-party SDK.
//
// Secrets (set with `wrangler secret put …`):
//   APNS_KEY      – the .p8 AuthKey PEM contents (-----BEGIN PRIVATE KEY----- … )
//   APNS_KEY_ID   – the 10-char Key ID
//   APNS_TEAM_ID  – your Apple Team ID (8ZVSPZYSVF)
// Vars (in wrangler.toml):
//   APNS_TOPIC = "com.blaineam.kith"
//   APNS_HOST  = "api.push.apple.com"   (use api.sandbox.push.apple.com for dev builds)
// Binding: KV namespace `TOKENS`.

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    // A browser (the web client, served from any circle's relay) calls this worker from a page, so
    // it needs CORS. `*` is safe here: the worker holds no cookies and no ambient authority — every
    // route that changes anything is authorized by a signature in the body, not by who is asking.
    if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS_PREFLIGHT });
    // The VAPID public key a browser needs to subscribe. 404 until the owner configures Web Push.
    if (request.method === "GET" && url.pathname === "/webpush") {
      return webPushConfigured(env) ? json({ key: env.VAPID_PUBLIC_KEY }) : json({ error: "web push is not configured" }, 404);
    }
    if (request.method !== "POST") return json({ ok: true, service: "haven-push" });

    try {
      if (url.pathname === "/register") {
        // A node id can have MULTIPLE devices (multi-device / linked devices) — keep a list of
        // tokens, not one, so a push reaches every device on that identity.
        const reg = await registrationBody(request);
        // A browser registers a Web Push endpoint, under its own device key (see registerWeb).
        if (reg.platform === "web") return (await registrationGate(env, request, reg.nodeId)) || await registerWeb(env, request, reg);
        return await registerDevice(env, request, reg);
      }

      if (url.pathname === "/unregister") {
        // The device is turning notifications off (or its identity is being erased): forget its token
        // now instead of waiting for the push service to report it dead. Proven the same way a
        // registration is — the identity key's signature — over `unregister-v1:<token>`.
        return await unregisterDevice(env, request, await registrationBody(request), false);
      }

      if (url.pathname === "/unregister-voip") {
        return await unregisterDevice(env, request, await registrationBody(request), true);
      }

      if (url.pathname === "/unregister-web") {
        // The ACCOUNT revoked a browser: forget its endpoint and refuse it from now on.
        return await unregisterWeb(env, request, await registrationBody(request));
      }

      if (url.pathname === "/register-owner") {
        // A member who shares an S3 bucket as their circle's mailbox registers here, so the cron
        // can nudge them (silently) to re-mint fresh pre-signed URLs before the old ones expire.
        return await registerOwner(env, request, await registrationBody(request));
      }

      if (url.pathname === "/register-voip") {
        // PushKit VoIP token (separate from the regular APNs token) so calls can ring from a
        // fully-killed/locked device. A node id (ACCOUNT id) can have MULTIPLE iOS devices —
        // keep a LIST like /register does. The old single-record shape silently broke ringing
        // for every device except whichever registered last (each launch of any linked device
        // clobbered the one slot), which reads as "calls never ring in the background".
        return await registerVoip(env, request, await registrationBody(request));
      }

      if (url.pathname === "/call") {
        // Blind VoIP wake for an incoming call. `ciphertext` is the caller's name SEALED to the
        // callee — the worker can't read it; the device's PushKit handler decrypts it and calls
        // reportNewIncomingCall. The worker is NOT in the call: signaling rides sealed iroh,
        // media is P2P DTLS-SRTP. This is a one-shot doorbell.
        const { nodeId, ciphertext } = await request.json();
        if (!isNodeId(nodeId)) return json({ error: "nodeId required" }, 400);
        if (String(ciphertext || "").length > MAX_CIPHERTEXT) return json({ error: "too large" }, 413);
        if (rateLimited(env, request, "call") || rateLimited(env, request, "call-to", PER_TARGET_CALL, nodeId))
          return json({ ok: true }, 200);
        // A call push that lands after the caller gave up (~30s) must NOT ring a ghost call —
        // tell APNs to drop it instead of storing-and-forwarding it minutes later.
        const expiry = String(Math.floor(Date.now() / 1000) + 45);
        const rec = await env.TOKENS.get(`voip:${nodeId}`, "json");
        // Every registered iOS device of this identity (list; legacy single-record migrated).
        const voip = rec ? (rec.tokens || (rec.token ? [{ token: rec.token, sandbox: rec.sandbox }] : [])) : [];
        const nrecAll = await env.TOKENS.get(nodeId, "json");
        const allTokens = nrecAll ? (nrecAll.tokens || (nrecAll.token ? [{ token: nrecAll.token, sandbox: nrecAll.sandbox }] : [])) : [];
        // Android has no VoIP token: a high-priority data-only wake makes the app poll its live-call
        // lane at once. Content-free, like the APNs path (the caller's name never leaves the sealed frame).
        const droids = allTokens.filter((t) => t.platform === "android");
        if (droids.length) {
          const dead = await sendFcmWake(env, droids, { c: "1" }, 45);
          if (dead.length) await pruneTokens(env, nodeId, dead);
        }
        // A browser gets the same content-free doorbell; the page (or its notification) does the rest.
        const callWebs = allTokens.filter((t) => t.platform === "web");
        if (callWebs.length) {
          const dead = await sendWebPushWake(env, callWebs, 45);
          if (dead.length) await pruneTokens(env, nodeId, dead);
        }
        const nonDroid = allTokens.filter((t) => t.platform !== "android" && t.platform !== "web");
        const jwt = (voip.length || nonDroid.length) ? await providerToken(env) : null;
        const survivors = [];
        let anyOk = false;
        for (const t of voip) {
          const host = t.sandbox ? "api.sandbox.push.apple.com" : (env.APNS_HOST || "api.push.apple.com");
          const res = await fetch(`https://${host}/3/device/${t.token}`, {
            method: "POST",
            headers: {
              authorization: `bearer ${jwt}`,
              "apns-topic": `${env.APNS_TOPIC}.voip`,   // VoIP pushes use the <bundleId>.voip topic
              "apns-push-type": "voip",
              "apns-priority": "10",
              "apns-expiration": expiry,
            },
            body: JSON.stringify({ e: ciphertext || "" }),
          });
          if (res.ok) anyOk = true;
          else await logApns("call/voip", res, t.token);
          if (res.status !== 410) survivors.push(t);   // drop tokens APNs says are dead
        }
        if (survivors.length !== voip.length) {
          if (survivors.length) await putRecord(env, `voip:${nodeId}`, { tokens: survivors, seen: rec?.seen });
          else await env.TOKENS.delete(`voip:${nodeId}`);
        }
        // FALLBACK: no live VoIP token (registration failed / old build / token pruned) → ring
        // the regular alert path loudly instead of silently doing nothing. The NSE decrypts the
        // same sealed {t,h} payload into "Incoming call"; macOS gets its usual silent+decrypt.
        if (!anyOk) {
          const ntokens = nonDroid;
          for (const t of ntokens) {
            const host = t.sandbox ? "api.sandbox.push.apple.com" : (env.APNS_HOST || "api.push.apple.com");
            const quiet = t.platform === "macos";
            const payload = quiet
              ? { aps: { "content-available": 1 }, ...(ciphertext && ciphertext !== "_" ? { e: ciphertext } : {}), call: 1 }
              : {
                  aps: {
                    "mutable-content": 1,
                    alert: { title: "Haven", body: "Incoming call" },
                    sound: "default",
                    "interruption-level": "time-sensitive",
                  },
                  ...(ciphertext && ciphertext !== "_" ? { e: ciphertext } : {}),
                  call: 1,
                };
            const res = await fetch(`https://${host}/3/device/${t.token}`, {
              method: "POST",
              headers: {
                authorization: `bearer ${jwt}`,
                "apns-topic": env.APNS_TOPIC,
                "apns-push-type": quiet ? "background" : "alert",
                "apns-priority": quiet ? "5" : "10",
                "apns-expiration": expiry,
              },
              body: JSON.stringify(payload),
            });
            if (res.ok) anyOk = true;
            else await logApns("call/alert-fallback", res, t.token);
          }
        }
        // Uniform response whether or not the node is registered (audit F6): a distinguishable
        // error would let anyone enumerate which node-ids are real, call-capable Haven users.
        return json({ ok: true }, 200);
      }

      if (url.pathname === "/flag") {
        // Moderation ledger (App Review 1.2 "notify the developer"). Haven is E2E — the developer
        // sees NO content, ever. An explicit REPORT appends one row: subject, action, category.
        //
        // Three deliberate limits, all from audit F1:
        //   * `action` is report-ONLY. A block is a private, local act; it must not be expressible
        //     here at all, so an old client that still pings on block is refused by the server.
        //   * The row carries NO actor — not even hashed. Node ids are enumerable (this same KV is
        //     full of them), so any deterministic function of the actor that the worker can compute
        //     is one the operator can invert. Not storing it is the only honest way to not hold the
        //     "A reported B" graph edge the mandate forbids.
        //   * Rows expire (90d). A forgery-resistant record is still not a permanent one.
        const { actor, subject, action, reason, ts, sig } = await request.json();
        if (action !== "report") return json({ error: "bad action" }, 400);
        if (!/^[0-9a-f]{8,64}$/.test(actor || "") || !/^[0-9a-f]{8,64}$/.test(subject || ""))
          return json({ error: "actor + subject node hex required" }, 400);
        const category = String(reason || "").slice(0, 64);   // category only — free text stays in the circle
        // The reporter must prove the identity key (audit F1): TERMS.md attaches real consequences to
        // these rows, so an unauthenticated POST must not be able to plant one against anyone. Same
        // Ed25519-over-a-domain-string check the /register routes use; the signed material binds
        // subject + action + category (not just the actor), so a captured flag cannot be re-aimed.
        // The 5-min window in verifyReg plus the ts-derived key below make a replay a no-op write.
        if (!(await verifyReg(actor, flagMaterial(subject, action, category), ts, sig)))
          return json({ error: "unauthorized" }, 401);
        // Reports are rare, so the per-source cap is tight (a fresh key costs nothing to mint, so the
        // limit is on the SOURCE, never on the actor). When the deployment binds a Cloudflare rate
        // limiter as FLAG_LIMITER (see wrangler.toml), it is a hard, global per-IP limit on top.
        if (rateLimited(env, request, "flag", 6)) return json({ ok: true }, 200);
        // Coarse limits on the endpoint itself that need no source address at all (nothing here is
        // keyed on, or remembers, an IP): one bucket for the whole endpoint, so a flood of fresh
        // keys cannot burn the KV write quota that /register depends on, and one per SUBJECT, so
        // no single person can be buried in sybil reports. Answered uniformly, like every limit.
        if (!flagBudgetTake(subject)) return json({ ok: true }, 200);
        if (env.FLAG_LIMITER) {
          const ip = request.headers.get("cf-connecting-ip") || "unknown";
          const { success } = await env.FLAG_LIMITER.limit({ key: ip });
          if (!success) return json({ ok: true }, 200);
        }
        // Key is derived from the SIGNED ts + the row's own contents, never a fresh uuid and never
        // the signature: re-POSTing a captured flag inside the freshness window rewrites the identical
        // row instead of inflating the count, and nothing derived from the signature is kept.
        const key = `ledger:${new Date(Number(ts) * 1000).toISOString()}:${await rowTag(subject, action, category)}`;
        await env.TOKENS.put(key, JSON.stringify({ subject, action, reason: category }),
                             { expirationTtl: LEDGER_TTL_SECONDS });
        return json({ ok: true });
      }

      if (url.pathname === "/notify") {
        // ciphertext = base64 of the circle-sealed banner the NSE decrypts.
        // event = base64 of the sealed circle event itself (push-inline sync).
        // silent = true → a content-available push with no banner (used to sync an authored
        //          event to the sender's OWN other devices, so it doesn't self-notify).
        // The relay reads neither `e` nor `ev` (both ciphertext).
        const { nodeId, ciphertext, event, silent } = await request.json();
        // nodeId is used as a KV key, so it must be exactly a node id (never `owner:…` / `voip:…`).
        if (!isNodeId(nodeId) || (!silent && !ciphertext)) return json({ error: "nodeId required" }, 400);
        if (String(ciphertext || "").length > MAX_CIPHERTEXT || String(event || "").length > MAX_EVENT)
          return json({ error: "too large" }, 413);
        if (rateLimited(env, request, "notify") || rateLimited(env, request, "notify-to", PER_TARGET_NOTIFY, nodeId))
          return json({ ok: true }, 200);
        const rec = await env.TOKENS.get(nodeId, "json");
        const tokens = rec ? (rec.tokens || (rec.token ? [{ token: rec.token, sandbox: rec.sandbox }] : [])) : [];
        // Uniform response for an unknown node (audit F6) — no existence oracle.
        if (!tokens.length) return json({ ok: true }, 200);

        // Android: a content-free, high-priority data wake. The app pulls the real message from the
        // relay itself, so nothing readable ever passes through the worker or FCM.
        const droids = tokens.filter((t) => t.platform === "android");
        let droidOk = false;
        if (droids.length) {
          const dead = await sendFcmWake(env, droids, {}, 300);
          droidOk = dead.length < droids.length;
          if (dead.length) await pruneTokens(env, nodeId, dead);
        }
        // Browsers: a content-free Web Push. A browser must SHOW something for every push it is sent,
        // so a `silent` notify (my own post syncing to my other devices) skips them.
        const webs = tokens.filter((t) => t.platform === "web");
        if (webs.length && !silent) {
          const dead = await sendWebPushWake(env, webs, 300);
          if (dead.length < webs.length) droidOk = true;   // "a non-APNs device was reached"
          if (dead.length) await pruneTokens(env, nodeId, dead);
        }
        const apnsTokens = tokens.filter((t) => t.platform !== "android" && t.platform !== "web");
        // The answer is the SAME for every outcome (registered or not, delivered or not): a
        // distinguishable status or device count would tell anyone which node ids are real users.
        if (!apnsTokens.length) return json({ ok: true }, 200);
        const jwt = await providerToken(env);
        // Payload is per-token: macOS has no Notification Service Extension, so instead of an
        // alert+mutable-content push (which the iOS NSE rewrites in place), we send macOS a
        // SILENT content-available push carrying `e` — the running Mac app decrypts it
        // in-process and posts its own local notification. iOS keeps the NSE path.
        const bodyFor = (platform) => {
          const isMac = platform === "macos";
          const payload = (silent || isMac)
            ? { aps: { "content-available": 1 }, ...(ciphertext ? { e: ciphertext } : {}) }
            : {
                aps: {
                  "mutable-content": 1,                              // triggers the on-device NSE
                  "content-available": 1,                            // wakes a backgrounded app to fetch before the user opens it
                  alert: { title: "Haven", body: "New activity" },  // fallback if the NSE can't decrypt
                  sound: "default",
                },
                e: ciphertext,
              };
          // Inline the sealed event only if the whole payload stays under APNs' 4KB limit.
          //
          // When it does NOT fit, the recipient gets a banner announcing a message whose bytes are
          // nowhere in the payload — so delivery falls back entirely to p2p or the mailbox, and a
          // device that was asleep at that moment sees a notification for something it never receives.
          // The apps now treat any push as "go fetch" for exactly this reason. This drop used to be
          // silent, which made the resulting non-delivery look random rather than size-dependent —
          // count it so the pattern is visible in the logs.
          if (event) {
            if (JSON.stringify(payload).length + event.length < 3900) payload.ev = event;
            else console.log(`notify: ev dropped, ${event.length}B event exceeds the APNs payload budget`);
          }
          return JSON.stringify(payload);
        };

        const survivors = [];
        let anyOk = droidOk;
        for (const t of apnsTokens) {
          const host = t.sandbox ? "api.sandbox.push.apple.com" : (env.APNS_HOST || "api.push.apple.com");
          // macOS uses a silent (background) push so the app can decrypt + notify itself.
          const quiet = silent || t.platform === "macos";
          const res = await fetch(`https://${host}/3/device/${t.token}`, {
            method: "POST",
            headers: {
              authorization: `bearer ${jwt}`,
              "apns-topic": env.APNS_TOPIC,
              "apns-push-type": quiet ? "background" : "alert",
              "apns-priority": quiet ? "5" : "10",
            },
            body: bodyFor(t.platform),
          });
          if (res.ok) anyOk = true;
          else await logApns(`notify/${t.platform || "ios"}`, res, t.token);
          if (res.status !== 410) survivors.push(t);   // drop tokens APNs says are dead
        }
        if (survivors.length !== apnsTokens.length) {
          // Re-read so a concurrent Android prune above isn't undone, then keep every live token.
          const cur = await env.TOKENS.get(nodeId, "json");
          const keep = [...survivors, ...(cur?.tokens || []).filter((t) => t.platform === "android" || t.platform === "web")];
          await putOrDelete(env, nodeId, keep, cur?.revokedWeb, cur?.seen);
        }
        return json({ ok: true }, 200);
      }

      return json({ error: "not found" }, 404);
    } catch (e) {
      if (e instanceof HttpError) return json({ error: e.message }, e.status);
      console.error(`request failed: ${String(e).slice(0, 200)}`);
      // A delivery error on /notify must look like every other answer (no registration oracle).
      if (url.pathname === "/notify" || url.pathname === "/call") return json({ ok: true }, 200);
      return json({ error: "internal error" }, 500);
    }
  },

  // Cron trigger (see wrangler.toml): nudge every S3-bucket owner with a SILENT push so their
  // app wakes in the background and re-mints fresh pre-signed URLs for their circles — keeping
  // the mailbox alive without the user thinking about it. Best-effort (iOS throttles silent
  // pushes); the app also re-mints on launch and schedules a local fallback reminder.
  async scheduled(event, env, ctx) {
    // The report ledger expires on its own (KV expirationTtl); this sweep is the belt to that brace:
    // it removes any row that predates the TTL or somehow outlived it. Independent of APNs.
    ctx.waitUntil(purgeLedger(env).catch((e) => console.error(`ledger purge failed: ${String(e).slice(0, 200)}`)));
    ctx.waitUntil(stampLegacyExpiry(env).catch((e) => console.error(`expiry stamp failed: ${String(e).slice(0, 200)}`)));
    ctx.waitUntil((async () => {
      const jwt = await providerToken(env);
      let cursor;
      do {
        const page = await env.TOKENS.list({ prefix: "owner:", cursor });
        cursor = page.list_complete ? undefined : page.cursor;
        for (const k of page.keys) {
          const rec = await env.TOKENS.get(k.name, "json");
          if (!rec || !rec.token) continue;
          const host = rec.sandbox ? "api.sandbox.push.apple.com" : (env.APNS_HOST || "api.push.apple.com");
          const res = await fetch(`https://${host}/3/device/${rec.token}`, {
            method: "POST",
            headers: {
              authorization: `bearer ${jwt}`,
              "apns-topic": env.APNS_TOPIC,
              "apns-push-type": "background",
              "apns-priority": "5",
            },
            body: JSON.stringify({ aps: { "content-available": 1 }, remint: 1 }),
          });
          if (res.status === 410) await env.TOKENS.delete(k.name);   // owner's token died
        }
      } while (cursor);
    })());
  },
};

/// The moderation ledger keeps a row for 90 days, then it is gone.
const LEDGER_TTL_SECONDS = 90 * 24 * 3600;

/// Delete every `ledger:` row older than the TTL, judged by the time in its own key
/// (`ledger:<ISO time>:<tag>`), or whose key does not carry a readable time. Adds no data: it only
/// reads key names, and deletes. Returns how many rows it removed.
export async function purgeLedger(env, nowMs = Date.now()) {
  const cutoff = nowMs - LEDGER_TTL_SECONDS * 1000;
  let cursor, removed = 0;
  do {
    const page = await env.TOKENS.list({ prefix: "ledger:", cursor });
    cursor = page.list_complete ? undefined : page.cursor;
    for (const k of page.keys) {
      const at = Date.parse(k.name.slice(7, 31))   // the 24-character ISO time after "ledger:";
      if (Number.isNaN(at) || at < cutoff) { await env.TOKENS.delete(k.name); removed++; }
    }
  } while (cursor);
  return removed;
}

/// A node id is the identity's Ed25519 public key: exactly 64 lowercase hex digits.
const isNodeId = (s) => typeof s === "string" && /^[0-9a-f]{64}$/.test(s);
/// Size ceilings for the sealed blobs a doorbell may carry (APNs itself caps a payload at 4 KB).
const MAX_CIPHERTEXT = 8192;
const MAX_EVENT = 8192;

const CORS_PREFLIGHT = {
  "access-control-allow-origin": "*",
  "access-control-allow-methods": "GET, POST, OPTIONS",
  "access-control-allow-headers": "content-type",
  "access-control-max-age": "86400",
};

function json(obj, status = 200) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "content-type": "application/json", "access-control-allow-origin": "*" },
  });
}

/// The material a /flag signature covers, slotted into verifyReg's `token` position. The core FFI
/// exposes exactly one purpose-specific signer (`sign_push_registration`) and deliberately no raw
/// signing oracle (audit H3), so /flag reuses it rather than growing a second one — and the two
/// message spaces are kept provably disjoint by `hexToken` below: a real APNs/PushKit token is always
/// hex, and this string never is. Subject is hex and action is a fixed word, so only `reason` is free
/// and it sits at the tail — the mapping from fields to string is injective, no delimiter ambiguity.
/// (Cleaner long-term: a `sign_moderation_flag` with its own `haven-push-flag-v1` tag in core.)
function flagMaterial(subject, action, reason) {
  return `flag-v1:${subject}:${action}:${reason}`;
}

/// Device tokens are hex, always (both platforms format them `%02x`). Enforcing that is what keeps a
/// /flag signature from being replayable as a registration — see flagMaterial.
const hexToken = (t) => typeof t === "string" && /^(?:[0-9a-f]{2}){16,100}$/.test(t);

/// Short tag for a ledger key, made ONLY from what the row itself already holds (subject, action,
/// category). It adds no information: its job is to make a replayed flag land on the same key, so the
/// row is idempotent. Nothing derived from the reporter or from the signature is kept — the signature
/// is checked and discarded.
async function rowTag(subject, action, category) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${subject}:${action}:${category}`));
  return [...new Uint8Array(d).slice(0, 8)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/// Verify a signed registration (audit F5): the node id IS the identity's Ed25519 public key, so the
/// worker checks the Ed25519 signature over `haven-push-register-v1:<nodeId>:<token>:<ts>` and a 5-min
/// freshness window. A forger who doesn't hold the identity key can't register under that node id.
/// Also used by /flag with `token` = flagMaterial(...).
async function verifyReg(nodeId, token, ts, sigB64) {
  try {
    if (!isNodeId(nodeId) && !/^[0-9a-f]{8,64}$/.test(String(nodeId))) return false;
    if (!ts || !sigB64) return false;
    const now = Math.floor(Date.now() / 1000);
    if (Math.abs(now - Number(ts)) > 300) return false;
    const pub = hexToBytes(nodeId);
    const sig = base64ToBytes(sigB64);
    if (pub.length !== 32 || sig.length !== 64) return false;
    const msg = new TextEncoder().encode(`haven-push-register-v1:${nodeId}:${token}:${ts}`);
    const key = await crypto.subtle.importKey("raw", pub, { name: "Ed25519" }, false, ["verify"]);
    return await crypto.subtle.verify("Ed25519", key, sig, msg);
  } catch {
    return false;
  }
}

function hexToBytes(h) {
  if (typeof h !== "string" || h.length % 2) return new Uint8Array();
  const out = new Uint8Array(h.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(h.substr(i * 2, 2), 16);
  return out;
}

function base64ToBytes(b) {
  const bin = atob(b);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

/// Token buckets for /flag that are not tied to who is asking (no address, no actor): the endpoint
/// as a whole, and each reported subject. In-memory per isolate, bounded. They exist because a
/// signature from a freshly minted key is free, while every accepted flag is a KV write and the
/// free tier allows ~1,000 writes/day shared with /register.
const FLAG_GLOBAL_BURST = 20;            // flags accepted in a burst, whole endpoint
const FLAG_GLOBAL_REFILL_MS = 120_000;   // then one more every two minutes (~720/day at most)
const FLAG_SUBJECT_BURST = 3;            // flags kept against one subject in a burst
const FLAG_SUBJECT_REFILL_MS = 3_600_000;
const FLAG_SUBJECTS_MAX = 5_000;
let flagGlobal = { tokens: FLAG_GLOBAL_BURST, at: Date.now() };
const flagSubjects = new Map();   // subject → { tokens, at }
function refill(b, burst, everyMs, now) {
  const gained = Math.floor((now - b.at) / everyMs);
  if (gained > 0) { b.tokens = Math.min(burst, b.tokens + gained); b.at += gained * everyMs; }
}
function flagBudgetTake(subject) {
  const now = Date.now();
  refill(flagGlobal, FLAG_GLOBAL_BURST, FLAG_GLOBAL_REFILL_MS, now);
  if (flagSubjects.size > FLAG_SUBJECTS_MAX) {
    for (const [k, v] of flagSubjects) { refill(v, FLAG_SUBJECT_BURST, FLAG_SUBJECT_REFILL_MS, now); if (v.tokens >= FLAG_SUBJECT_BURST) flagSubjects.delete(k); }
    if (flagSubjects.size > FLAG_SUBJECTS_MAX) flagSubjects.clear();
  }
  const sb = flagSubjects.get(subject) || { tokens: FLAG_SUBJECT_BURST, at: now };
  refill(sb, FLAG_SUBJECT_BURST, FLAG_SUBJECT_REFILL_MS, now);
  if (flagGlobal.tokens < 1 || sb.tokens < 1) { flagSubjects.set(subject, sb); return false; }
  flagGlobal.tokens -= 1;
  sb.tokens -= 1;
  flagSubjects.set(subject, sb);
  return true;
}
/// Test hook: put the /flag buckets back to full.
export function resetFlagBudgets() {
  flagGlobal = { tokens: FLAG_GLOBAL_BURST, at: Date.now() };
  flagSubjects.clear();
}

/// Soft per-source-IP rate limit (audit F6) so the blind doorbell can't be used to push-spam, ring,
/// or battery-drain a victim. ~60 requests/min/IP.
///
/// IN-MEMORY, not KV. The KV version spent a WRITE on every /notify, /call and /flag — and the KV
/// free tier allows only 1,000 writes/day, so the limiter alone capped the whole service at ~1,000
/// requests/day and was the top consumer of the quota. That is a steep price for a check the old
/// implementation itself described as "best-effort, not a hard gate": KV reads are eventually
/// consistent (up to ~60s stale), so a fast burst — exactly the thing being defended against — read
/// a stale count and slipped through anyway.
///
/// The trade-off, stated plainly: this counts per ISOLATE rather than globally, so an attacker whose
/// requests land on several isolates gets a proportionally looser effective cap. Against the actual
/// threat (one source hammering the doorbell, which lands on few isolates) it behaves much like the
/// KV version did, at zero quota cost. For a hard global limit use Cloudflare's own rate-limiting
/// rules — the right layer for it — or a Durable Object, which is strongly consistent and priced for
/// per-request writes.
///
/// `target` (optional) counts per DESTINATION instead of per source: /notify and /call need no
/// signature from the sender (shipped clients send none), so a per-IP cap alone let many sources
/// together ring one person's devices without limit. These per-target caps sit far above what any
/// circle sends one member, and like the per-IP cap they answer uniformly when hit.
const rlCounts = new Map();   // `${bucket}:${ip}` or `${bucket}:${target}` → { n, resetAt }
const PER_TARGET_NOTIFY = 120;   // per destination node, per minute
const PER_TARGET_CALL = 12;      // per destination node, per minute
function rateLimited(env, request, bucket, limit = 60, target = null) {
  const ip = request.headers.get("cf-connecting-ip") || "unknown";
  const key = target ? `${bucket}:${String(target).slice(0, 128)}` : `${bucket}:${ip}`;
  const now = Date.now();
  // Bound the map: an isolate is short-lived, but a long-lived one seeing many IPs must not grow
  // without limit. Sweeping only when it gets big keeps the common path allocation-free.
  if (rlCounts.size > 10_000) {
    for (const [k, v] of rlCounts) if (v.resetAt <= now) rlCounts.delete(k);
    if (rlCounts.size > 10_000) rlCounts.clear();   // pathological: start over rather than grow
  }
  const cur = rlCounts.get(key);
  if (!cur || cur.resetAt <= now) {
    rlCounts.set(key, { n: 1, resetAt: now + 60_000 });
    return false;
  }
  cur.n += 1;
  return cur.n > limit;
}

// ---- Registration safety: shape, rate, budget, expiry ----
//
// The registration routes are open to anyone who can mint an Ed25519 key (a key costs nothing), and
// every accepted registration is a KV write on a plan that allows 1,000 a day. So they are bounded
// four ways, none of which stores an address:
//
//  1. SHAPE: a body over REG_BODY_MAX, a node id that is not 64 hex digits, a token that is not the
//     right format for its platform, or an unknown platform is refused before any signature work.
//  2. RATE: per source and per node id, in memory only. The source is a BUCKET — the first 128 bits of
//     SHA-256(address ‖ UTC date) — never the address; it is held in this isolate's memory, handed to
//     the optional Cloudflare rate-limit binding (REG_LIMITER), which is what makes the limit hold
//     across isolates, and forgotten. It rotates every UTC day, so it cannot follow anyone.
//  3. BUDGET: hard per-day ceilings counted in the RegistrationBudget Durable Object (strongly
//     consistent; counters and a date, plus a few small per-day tallies keyed by a 32-bit slice of the
//     ephemeral source bucket / node tag, reset every UTC day). Four separate allowances, so one kind of
//     traffic cannot starve another:
//       - NEW keys and CHANGES (a row gains or loses a token) share a daily write ceiling, with a
//         smaller ceiling on new keys, and each source bucket and each node id may use only a small
//         slice of it. One address (or one key) therefore cannot use up the day's allowance; many
//         sources still can (see README: that is the residual, a botnet-sized one).
//       - RENEWALS (an owner re-signing an unchanged row) have their own reserve that new keys and
//         changes cannot touch. A renewal can only extend a row that already exists, once per
//         REG_REFRESH_DAYS, so they are bounded by rows/30 a day.
//       - the cron's legacy-row stamping has its own allowance too.
//     When the budget says no — or cannot be reached — a NEW key or change is refused with 503 (the
//     app retries next launch); a renewal is skipped quietly (the row has weeks left). It fails closed
//     for creation and open for what already exists: no registered device is ever dropped by it.
//  4. EXPIRY: every registration row carries a KV expirationTtl of REG_TTL_SECONDS, refreshed when the
//     device re-registers (every launch does, but a write is spent at most once per REG_REFRESH_DAYS,
//     recorded as a day number in the row's `seen`). An abandoned registration disappears by itself;
//     a device in use renews long before it could.
const REG_TTL_SECONDS = 120 * 24 * 3600;
const REG_REFRESH_DAYS = 30;
const REG_BODY_MAX = 40_000;            // web credentials are the large case (~22 KB)
const REG_PER_SOURCE = 30;              // registration-family requests per source bucket per minute
const REG_PER_NODE = 20;                // per node id per minute (one device re-registers a handful of times)
const REG_DEFAULT_NEW_PER_DAY = 200;    // new keys per UTC day, whole service
const REG_DEFAULT_WRITES_PER_DAY = 300; // new + changed registrations per UTC day, whole service
const REG_DEFAULT_RENEWALS_PER_DAY = 400; // renewals per UTC day: a reserve new/changed registrations cannot touch
const REG_DEFAULT_LEGACY_PER_DAY = 150; // the cron's legacy-expiry stamping: its own allowance
const REG_DEFAULT_NEW_PER_SOURCE = 20;  // new keys per source bucket per UTC day (10% of the default day)
const REG_DEFAULT_WRITES_PER_SOURCE = 40; // new + changed per source bucket per UTC day
const REG_DEFAULT_NEW_PER_NET = 30;     // new keys per IPv6 /48 per UTC day (15% of the default day)
const REG_DEFAULT_WRITES_PER_NET = 60;  // new + changed per IPv6 /48 per UTC day
const REG_DEFAULT_WRITES_PER_NODE = 12; // new + changed per node id per UTC day
const WEB_REG_TTL_SECS = 30 * 24 * 3600;
const PLATFORMS = new Set(["ios", "macos", "android", "web"]);

class HttpError extends Error { constructor(status, message) { super(message); this.status = status; } }

const today = () => Math.floor(Date.now() / 86_400_000);
const isFresh = (rec) => Number.isFinite(rec?.seen) && rec.seen >= today() - REG_REFRESH_DAYS;

/// Write a registration row with its expiry. `seen` (a day number) is what a client's renewal bumps.
function putRecord(env, key, value) {
  const body = Number.isFinite(value.seen) ? value : { ...value, seen: undefined };
  return env.TOKENS.put(key, JSON.stringify(body), { expirationTtl: rowTtl(body) });
}

/// A row that holds only browser registrations lives as long as those do (WEB_REG_TTL_SECS, renewed
/// weekly by a live browser); any other row, or one that remembers a revoked browser, keeps the
/// longer REG_TTL_SECONDS. KV expires a whole row, so this is what makes "a browser registration
/// expires after 30 days" true of the stored data and not only of the `exp` inside it.
export function rowTtl(rec) {
  const toks = rec && Array.isArray(rec.tokens) ? rec.tokens : null;
  const webOnly = toks && toks.length > 0 && toks.every((t) => t.platform === "web") && !(rec.revokedWeb && rec.revokedWeb.length);
  return webOnly ? WEB_REG_TTL_SECS : REG_TTL_SECONDS;
}

/// Parse a registration-family body: bounded, a JSON object, and a node id that is exactly a node id.
async function registrationBody(request) {
  const text = await request.text();
  if (text.length > REG_BODY_MAX) throw new HttpError(413, "too large");
  let body;
  try { body = JSON.parse(text); } catch { throw new HttpError(400, "bad json"); }
  if (!body || typeof body !== "object" || Array.isArray(body)) throw new HttpError(400, "bad request");
  if (body.platform !== undefined && !PLATFORMS.has(body.platform)) throw new HttpError(400, "unknown platform");
  return body;
}

const busy = () => new Response(JSON.stringify({ error: "busy, try again later" }), {
  status: 503,
  headers: { "content-type": "application/json", "access-control-allow-origin": "*", "retry-after": "3600" },
});
const tooMany = () => new Response(JSON.stringify({ error: "slow down" }), {
  status: 429,
  headers: { "content-type": "application/json", "access-control-allow-origin": "*", "retry-after": "60" },
});

const regSources = new Map();   // bucket → { n, resetAt }, in memory only
const regNodes = new Map();
function windowHit(map, key, limit, now = Date.now()) {
  if (map.size > 10_000) {
    for (const [k, v] of map) if (v.resetAt <= now) map.delete(k);
    if (map.size > 10_000) map.clear();
  }
  const cur = map.get(key);
  if (!cur || cur.resetAt <= now) { map.set(key, { n: 1, resetAt: now + 60_000 }); return false; }
  cur.n += 1;
  return cur.n > limit;
}

/// Expand an IPv6 text address to eight 16-bit groups (numbers), or null when it is not one. Accepts a
/// `::` run, a dotted IPv4 tail and a `%zone` suffix.
function ipv6Groups(text) {
  let t = text.trim().replace(/^\[|\]$/g, "").split("%")[0].toLowerCase();
  if (!t.includes(":")) return null;
  const v4 = t.match(/(\d+)\.(\d+)\.(\d+)\.(\d+)$/);
  if (v4) {
    const o = v4.slice(1).map(Number);
    if (o.some((n) => n > 255)) return null;
    t = t.slice(0, v4.index) + ((o[0] << 8) | o[1]).toString(16) + ":" + ((o[2] << 8) | o[3]).toString(16);
  }
  const halves = t.split("::");
  if (halves.length > 2) return null;
  const parse = (h) => (h === "" ? [] : h.split(":"));
  const head = parse(halves[0]);
  const tail = halves.length === 2 ? parse(halves[1]) : [];
  const fill = 8 - head.length - tail.length;
  if (halves.length === 2 ? fill < 1 : fill !== 0) return null;
  const all = [...head, ...Array(halves.length === 2 ? fill : 0).fill("0"), ...tail];
  if (all.length !== 8 || !all.every((g) => /^[0-9a-f]{1,4}$/.test(g))) return null;
  return all.map((g) => parseInt(g, 16));
}

/// What counts as ONE source. An IPv4 address is one source (as is). An IPv6 host owns a whole /64 (and
/// often far more), so every address in the same /64 is the same source, and a /48 is the wider
/// neighbourhood `net` that gets its own, larger cap. An IPv4-mapped IPv6 address is the IPv4 it maps.
/// Returns { src, net } as plain strings (never stored): `net` is null for IPv4.
export function sourceKeys(ip) {
  const raw = String(ip || "unknown").trim();
  const g = ipv6Groups(raw);
  if (!g) return { src: `v4|${raw}`, net: null };
  if (g.slice(0, 5).every((x) => x === 0) && g[5] === 0xffff) {
    return { src: `v4|${g[6] >> 8}.${g[6] & 255}.${g[7] >> 8}.${g[7] & 255}`, net: null };
  }
  const hx = (a) => a.map((x) => x.toString(16)).join(":");
  return { src: `v6|${hx(g.slice(0, 4))}`, net: `v6|${hx(g.slice(0, 3))}` };
}

/// A secret for this isolate only, made the first time it is needed and never written, logged or sent
/// anywhere. It stands in for `SOURCE_SALT` when that secret is not set, so the salt is never a constant
/// anyone could read in this file. A fresh isolate has a fresh one, so without `SOURCE_SALT` a source's
/// tag differs between isolates: the tags still cannot be reversed, but the per-source limits then
/// only hold inside one isolate (set `SOURCE_SALT` and they hold everywhere).
let isolateSalt = null;
function isolateSecret() {
  if (!isolateSalt) isolateSalt = crypto.getRandomValues(new Uint8Array(32));
  return isolateSalt;
}

/// SHA-256 of a message under the day's salt. The salt is HMAC(secret, UTC date), where the secret is the
/// Worker secret `SOURCE_SALT` (`wrangler secret put SOURCE_SALT`) or, when that is not set, a random
/// per-isolate secret (see above). Either way it never leaves the Worker and the date rotates it daily,
/// so the short tags below cannot be reversed by trying every IPv4 address. Nothing here is written or
/// logged anywhere.
async function saltedDigest(env, message) {
  const day = new Date().toISOString().slice(0, 10);
  const configured = env && env.SOURCE_SALT ? new TextEncoder().encode(String(env.SOURCE_SALT)) : null;
  const key = await crypto.subtle.importKey("raw", configured || isolateSecret(), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const daySalt = new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`haven-push|${day}`)));
  const hex = [...daySalt].map((b) => b.toString(16).padStart(2, "0")).join("");
  return new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`${hex}|${message}`)));
}
const toHex = (bytes) => [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");

/// The ephemeral source bucket (see above): the salted hash of the source (IPv4 address, or IPv6 /64).
/// Never the address, never stored by this worker.
async function sourceBucket(request, env) {
  const { src } = sourceKeys(request.headers.get("cf-connecting-ip"));
  return toHex((await saltedDigest(env, src)).slice(0, 16));
}

/// Shape + SOURCE rate checks every registration-family route runs first. Returns a Response to
/// stop, or null. The per-NODE window is deliberately not charged here: an unauthenticated caller can
/// name any node id, so charging it before the signature is checked would let anyone keep somebody
/// else's registration at 429 (see `chargeNode`, which every route calls after `verifyReg`).
async function registrationGate(env, request, nodeId) {
  if (!isNodeId(nodeId)) return json({ error: "nodeId required" }, 400);
  const bucket = await sourceBucket(request, env);
  if (windowHit(regSources, bucket, REG_PER_SOURCE)) return tooMany();
  if (env.REG_LIMITER) {
    try {
      const { success } = await env.REG_LIMITER.limit({ key: bucket });
      if (!success) return tooMany();
    } catch { /* an unreachable limiter must not turn the others off: they already ran */ }
  }
  return null;
}

/// The per-node window, charged only for a request whose signature verified (the node's own key).
function chargeNode(nodeId) {
  return windowHit(regNodes, nodeId, REG_PER_NODE) ? tooMany() : null;
}

/// Pure step of the daily budget, shared by the Durable Object and the in-isolate fallback.
/// `kind`:
///   "new"     a key that did not exist: counts against the new-key ceiling AND the write ceiling;
///   "change"  an existing key gains or loses a token: counts against the write ceiling;
///   "renew"   a re-signing of an unchanged row: its own reserve, which "new" and "change" cannot touch
///             (and "refresh" is the old name of the same thing);
///   "legacy"  the cron stamping an expiry on an old row: its own allowance.
/// `who` = { src, net, node } are short tags (a 32-bit slice of the salted source bucket, of the salted
/// IPv6 /48, of a node tag) that cap how much of the day ONE source (an IPv4 address or an IPv6 /64),
/// ONE IPv6 /48 or ONE node id may use for "new"/"change". Returns { ok, state }.
export function budgetStep(state, kind, limits, day, who = {}) {
  const cur = state && state.day === day
    ? { ...state, src: { ...(state.src || {}) }, net: { ...(state.net || {}) }, node: { ...(state.node || {}) } }
    : { day, fresh: 0, writes: 0, renew: 0, legacy: 0, src: {}, net: {}, node: {} };
  for (const k of ["fresh", "writes", "renew", "legacy"]) if (!Number.isFinite(cur[k])) cur[k] = 0;
  let ok;
  if (kind === "renew" || kind === "refresh") {
    ok = cur.renew < (limits.renew ?? 0);
    if (ok) cur.renew += 1;
  } else if (kind === "legacy") {
    ok = cur.legacy < (limits.legacy ?? 0);
    if (ok) cur.legacy += 1;
  } else {
    const isNew = kind === "new";
    ok = cur.writes < limits.writes && (!isNew || cur.fresh < limits.fresh);
    if (ok && who.src) {
      const used = cur.src[who.src] || { n: 0, w: 0 };
      ok = used.w < (limits.srcWrites ?? Infinity) && (!isNew || used.n < (limits.srcNew ?? Infinity));
    }
    if (ok && who.net) {
      const used = cur.net[who.net] || { n: 0, w: 0 };
      ok = used.w < (limits.netWrites ?? Infinity) && (!isNew || used.n < (limits.netNew ?? Infinity));
    }
    if (ok && who.node) ok = (cur.node[who.node] || 0) < (limits.nodeWrites ?? Infinity);
    if (ok) {
      cur.writes += 1;
      if (isNew) cur.fresh += 1;
      if (who.src) { const u = cur.src[who.src] || { n: 0, w: 0 }; cur.src[who.src] = { n: u.n + (isNew ? 1 : 0), w: u.w + 1 }; }
      if (who.net) { const u = cur.net[who.net] || { n: 0, w: 0 }; cur.net[who.net] = { n: u.n + (isNew ? 1 : 0), w: u.w + 1 }; }
      if (who.node) cur.node[who.node] = (cur.node[who.node] || 0) + 1;
    }
  }
  return { ok, state: cur };
}

const positive = (v, dflt) => (Number(v) > 0 ? Number(v) : dflt);
const budgetLimits = (env) => ({
  fresh: positive(env.REG_MAX_NEW_PER_DAY, REG_DEFAULT_NEW_PER_DAY),
  writes: positive(env.REG_MAX_WRITES_PER_DAY, REG_DEFAULT_WRITES_PER_DAY),
  renew: positive(env.REG_MAX_RENEWALS_PER_DAY, REG_DEFAULT_RENEWALS_PER_DAY),
  legacy: positive(env.REG_MAX_LEGACY_PER_DAY, REG_DEFAULT_LEGACY_PER_DAY),
  srcNew: positive(env.REG_MAX_NEW_PER_SOURCE, REG_DEFAULT_NEW_PER_SOURCE),
  srcWrites: positive(env.REG_MAX_WRITES_PER_SOURCE, REG_DEFAULT_WRITES_PER_SOURCE),
  netNew: positive(env.REG_MAX_NEW_PER_NET, REG_DEFAULT_NEW_PER_NET),
  netWrites: positive(env.REG_MAX_WRITES_PER_NET, REG_DEFAULT_WRITES_PER_NET),
  nodeWrites: positive(env.REG_MAX_WRITES_PER_NODE, REG_DEFAULT_WRITES_PER_NODE),
});

let localBudget = null;   // fallback when no Durable Object is bound: per isolate only (weaker; see README)
/// Test hook: forget every in-memory registration limit and budget.
export function resetRegistrationLimits() { regSources.clear(); regNodes.clear(); localBudget = null; }

/// Short, ephemeral tags for the per-source / per-node slices. A 32-bit slice of a hash that already
/// rotates every UTC day: it cannot be turned back into an address or a node id, and it is dropped
/// with the day's counters. `request` may be omitted (the cron has no source).
async function budgetWho(env, request, nodeId) {
  const who = {};
  if (request && request.headers.get("cf-connecting-ip")) {
    const { src, net } = sourceKeys(request.headers.get("cf-connecting-ip"));
    who.src = toHex((await saltedDigest(env, src)).slice(0, 4));
    if (net) who.net = toHex((await saltedDigest(env, net)).slice(0, 4));
  }
  if (nodeId) who.node = toHex((await saltedDigest(env, `node|${nodeId}`)).slice(0, 4));
  return who;
}

/// Ask whether one more registration write may happen today. Fails closed on any error.
async function takeBudget(env, kind, who = {}) {
  const limits = budgetLimits(env);
  if (!env.REG_BUDGET) {
    const r = budgetStep(localBudget, kind, limits, today(), who);
    localBudget = r.state;
    return r.ok;
  }
  try {
    const stub = env.REG_BUDGET.get(env.REG_BUDGET.idFromName("registrations"));
    const res = await stub.fetch("https://budget/take", { method: "POST", body: JSON.stringify({ kind, limits, who }) });
    return res.ok && (await res.json()).ok === true;
  } catch {
    return false;
  }
}

/// The Durable Object that holds the daily counters: integers and a date, plus tallies keyed by short
/// ephemeral tags — no address, no node id, no token. Declared in wrangler.toml (binding REG_BUDGET,
/// migration new_sqlite_classes). Everything resets at the first request of a new UTC day.
export class RegistrationBudget {
  constructor(state) { this.state = state; }
  async fetch(request) {
    const { kind, limits, who } = await request.json();
    const num = (v) => (Number.isFinite(Number(v)) && Number(v) > 0 ? Number(v) : 0);
    const lim = { fresh: num(limits?.fresh), writes: num(limits?.writes), renew: num(limits?.renew), legacy: num(limits?.legacy),
      srcNew: num(limits?.srcNew) || Infinity, srcWrites: num(limits?.srcWrites) || Infinity,
      netNew: num(limits?.netNew) || Infinity, netWrites: num(limits?.netWrites) || Infinity, nodeWrites: num(limits?.nodeWrites) || Infinity };
    const tag = (v) => (typeof v === "string" && /^[0-9a-f]{8}$/.test(v) ? v : undefined);
    const prior = await this.state.storage.get("budget");
    const r = budgetStep(prior, String(kind), lim, today(), { src: tag(who?.src), net: tag(who?.net), node: tag(who?.node) });
    await this.state.storage.put("budget", r.state);
    return new Response(JSON.stringify({ ok: r.ok }), { headers: { "content-type": "application/json" } });
  }
}

/// The filing stamp of a registration: `rts` is the client-signed time it was filed, `rseen` the time
/// THIS worker received it (both in seconds). A removal is compared with `rts` (see `removalApplies`).
const REG_STAMP_GRACE_SECS = 700;   // 2 x the 300 s signature window + margin
const nowSecs = () => Math.floor(Date.now() / 1000);
const stampFor = (ts) => ({ rts: Number(ts), rseen: nowSecs() });
const withoutStamp = (t) => { const { rts, rseen, ...rest } = t; return rest; };   // eslint-disable-line no-unused-vars

/// May a verified removal signed at `ts` remove this registration? Yes when it was signed no earlier
/// than the registration was filed (the replay rule: a removal captured before the device filed again
/// cannot remove the newer registration), when the registration carries no stamp (a row written before
/// stamps; the 5-minute signature window is then its only bound), or when the registration was
/// received more than REG_STAMP_GRACE_SECS ago. The last case is the clock rollback: a signature is
/// only accepted within 300 s of this worker's clock, so a registration filed by a clock that ran
/// fast carries a stamp at most 300 s ahead, and any removal signed later than the grace period after
/// it was received is a genuine later action of the device, never a replay of something signed before.
export function removalApplies(entry, ts, now = nowSecs()) {
  if (entry.rts === undefined) return true;
  if (Number(ts) >= Number(entry.rts)) return true;
  const filedAt = Number.isFinite(entry.rseen) ? entry.rseen : Number(entry.rts);
  return now - filedAt > REG_STAMP_GRACE_SECS;
}

/// Add `token` to a list, drop any older copy of it, and cap the list (oldest evicted).
/// A renewal of a token that is already held keeps the stamp it had, so an unchanged launch stays free
/// (no write), unless `refresh` (the row is being rewritten anyway, because its `seen` day went stale)
/// or the held copy has no stamp yet (a row from before stamps: it gets one the first time the device
/// is heard from with a valid signature). A token that was removed and files again gets a new stamp.
const withToken = (list, entry, cap, refresh = false) => {
  const prev = list.find((t) => t.token === entry.token);
  const next = list.filter((t) => t.token !== entry.token);
  if (prev && prev.rts !== undefined && !refresh) { entry = { ...entry, rts: prev.rts }; if (prev.rseen !== undefined) entry.rseen = prev.rseen; else delete entry.rseen; }
  next.push(entry);
  if (next.length > cap) next.splice(0, next.length - cap);
  return next;
};
const sameBesidesStamps = (a, b) => JSON.stringify((a || []).map(withoutStamp)) === JSON.stringify((b || []).map(withoutStamp));
const tokenList = (rec) => (rec ? (rec.tokens || (rec.token ? [{ token: rec.token, sandbox: rec.sandbox }] : [])) : []);
/// A browser registration past its own `exp` is dead weight: drop it whenever the row is rewritten.
const liveTokens = (list) => { const n = Math.floor(Date.now() / 1000); return list.filter((t) => t.platform !== "web" || t.exp > n); };

async function registerDevice(env, request, reg) {
  const { nodeId, token, sandbox, platform, ts, sig } = reg;
  // Android registers an FCM token (not hex). Its signature covers `fcm-v1:<token>` so a
  // signature made for an APNs token or a /flag can never be replayed as an Android
  // registration (the prefix keeps the message spaces disjoint — see flagMaterial).
  const android = platform === "android";
  if (!isNodeId(nodeId) || !(android ? fcmToken(token) : hexToken(token))) return json({ error: "nodeId + token required" }, 400);
  const gated = await registrationGate(env, request, nodeId);
  if (gated) return gated;
  // The registration must be signed by the identity (audit F5) — stops anyone registering
  // their token under someone else's node id (token hijack / eviction of the real device).
  if (!(await verifyReg(nodeId, android ? `fcm-v1:${token}` : token, ts, sig))) return json({ error: "unauthorized" }, 401);
  const nodeLimited = chargeNode(nodeId);
  if (nodeLimited) return nodeLimited;
  const rec = await env.TOKENS.get(nodeId, "json");
  // platform ("ios" | "macos") lets the push step pick alert+NSE (iOS) vs a silent
  // content-available push the macOS app decrypts in-process (macOS has no NSE).
  const held = tokenList(rec).find((t) => t.token === token);
  const tokens = withToken(liveTokens(tokenList(rec)), { token, sandbox: !!sandbox, platform: platform || "ios", ...stampFor(ts) }, 10, !isFresh(rec));   // cap per identity
  // Write only when the record changes, or when its `seen` day has gone stale (REG_REFRESH_DAYS), or
  // to give a token held from before stamps its first stamp. Every app launch re-registers, so an
  // unconditional put spent a KV WRITE per launch per device for a byte-identical record — and the
  // free tier allows just 1,000 writes/day. Reads are 100x cheaper. A stamp alone is not a change.
  const next = webRecord(tokens, rec?.revokedWeb);
  const changed = !sameBesidesStamps(next.tokens, rec?.tokens || []) || JSON.stringify(next.revokedWeb || []) !== JSON.stringify(rec?.revokedWeb || []);
  if (changed || !isFresh(rec) || (held && held.rts === undefined)) {
    if (!(await takeBudget(env, !rec ? "new" : changed ? "change" : "renew", await budgetWho(env, request, nodeId)))) {
      if (!changed) return json({ ok: true, devices: tokens.length });   // a renewal can wait
      return busy();
    }
    await putRecord(env, nodeId, { ...next, seen: today() });
  }
  return json({ ok: true, devices: tokens.length });
}

async function registerOwner(env, request, { nodeId, token, sandbox, ts, sig }) {
  if (!isNodeId(nodeId) || !hexToken(token)) return json({ error: "nodeId + token required" }, 400);
  const gated = await registrationGate(env, request, nodeId);
  if (gated) return gated;
  if (!(await verifyReg(nodeId, token, ts, sig))) return json({ error: "unauthorized" }, 401);
  const nodeLimited = chargeNode(nodeId);
  if (nodeLimited) return nodeLimited;
  // Unchanged and recently renewed → no write (this is also re-sent on launch). See registerDevice.
  const key = `owner:${nodeId}`;
  const cur = await env.TOKENS.get(key, "json");
  const changed = !cur || cur.token !== token || !!cur.sandbox !== !!sandbox;
  if (changed || !isFresh(cur) || (cur && cur.rts === undefined)) {
    if (!(await takeBudget(env, !cur ? "new" : changed ? "change" : "renew", await budgetWho(env, request, nodeId)))) {
      if (!changed) return json({ ok: true });
      return busy();
    }
    const next = { token, sandbox: !!sandbox, seen: today() };
    // A token filed (again), a stale row being renewed, or one held from before stamps gets a fresh
    // stamp; an unchanged, fresh row keeps the one it had.
    if (!cur || cur.token !== token || cur.rts === undefined || !isFresh(cur)) Object.assign(next, stampFor(ts));
    else { next.rts = cur.rts; if (cur.rseen !== undefined) next.rseen = cur.rseen; }
    await putRecord(env, key, next);
  }
  return json({ ok: true });
}

async function registerVoip(env, request, { nodeId, token, sandbox, ts, sig }) {
  if (!isNodeId(nodeId) || !hexToken(token)) return json({ error: "nodeId + token required" }, 400);
  const gated = await registrationGate(env, request, nodeId);
  if (gated) return gated;
  if (!(await verifyReg(nodeId, token, ts, sig))) return json({ error: "unauthorized" }, 401);
  const nodeLimited = chargeNode(nodeId);
  if (nodeLimited) return nodeLimited;
  const key = `voip:${nodeId}`;
  const rec = await env.TOKENS.get(key, "json");
  const held = tokenList(rec).find((t) => t.token === token);
  const tokens = withToken(tokenList(rec), { token, sandbox: !!sandbox, ...stampFor(ts) }, 5, !isFresh(rec));   // cap per identity
  const changed = !sameBesidesStamps(tokens, rec ? tokenList(rec) : []) || !!rec?.token;
  if (changed || !isFresh(rec) || (held && held.rts === undefined)) {
    if (!(await takeBudget(env, !rec ? "new" : changed ? "change" : "renew", await budgetWho(env, request, nodeId)))) {
      if (!changed) return json({ ok: true, devices: tokens.length });
      return busy();
    }
    await putRecord(env, key, { tokens, seen: today() });
  }
  return json({ ok: true, devices: tokens.length });
}

/// Real unregister: the device proves it holds the identity key (signature over `unregister-v1:<token>`,
/// or `unregister-voip-v1:<token>` for a PushKit token — disjoint from every registration message),
/// and its token is removed. Idempotent, and answers the same whether or not the token was there.
///
/// REPLAY: the signature covers the signed time `ts`, and a token row remembers the signed time it was
/// filed (`rts`). A removal only applies to a token filed no later than its `ts`, so a captured removal
/// replayed after the device registered again (a quick off/on) finds a newer registration and changes
/// nothing. Rows written before `rts` existed have no stamp and behave as before (the 5-minute
/// signature window is their only bound). Removing a token only rings that device less until it files
/// again, which the apps do on every launch and foreground while notifications are on.
async function unregisterDevice(env, request, { nodeId, token, ts, sig }, voip) {
  const valid = voip ? hexToken(token) : (hexToken(token) || fcmToken(token));
  if (!isNodeId(nodeId) || !valid) return json({ error: "nodeId + token required" }, 400);
  const gated = await registrationGate(env, request, nodeId);
  if (gated) return gated;
  if (!(await verifyReg(nodeId, `${voip ? "unregister-voip-v1" : "unregister-v1"}:${token}`, ts, sig))) {
    return json({ error: "unauthorized" }, 401);
  }
  const nodeLimited = chargeNode(nodeId);
  if (nodeLimited) return nodeLimited;
  const older = (t) => removalApplies(t, ts);   // see removalApplies: replay-safe, tolerant of a clock that stepped back
  if (voip) {
    const key = `voip:${nodeId}`;
    const rec = await env.TOKENS.get(key, "json");
    const before = tokenList(rec);
    const tokens = before.filter((t) => t.token !== token || !older(t));
    if (rec && tokens.length !== before.length) {
      if (tokens.length) await putRecord(env, key, { tokens, seen: rec.seen });
      else await env.TOKENS.delete(key);
    }
    return json({ ok: true });
  }
  const rec = await env.TOKENS.get(nodeId, "json");
  const before = tokenList(rec);
  const tokens = before.filter((t) => t.token !== token || !older(t));
  if (rec && tokens.length !== before.length) await putOrDelete(env, nodeId, tokens, rec.revokedWeb, rec.seen);
  // The storage-owner nudge uses the same APNs token: stop it too.
  const owner = await env.TOKENS.get(`owner:${nodeId}`, "json");
  if (owner && owner.token === token && older(owner)) await env.TOKENS.delete(`owner:${nodeId}`);
  return json({ ok: true });
}

/// Rows written before registrations expired have no TTL. The cron gives each one a clock (the full
/// REG_TTL_SECONDS from now), at most `max` per run so it stays inside the write budget, and drawing
/// on its OWN daily allowance ("legacy"), never the reserve renewals depend on; a device in use renews
/// its row long before that clock runs out, and an abandoned one finally goes. It rewrites the stored
/// value byte for byte.
///
/// A concurrent change must not be undone by that rewrite. KV has no compare-and-swap, so the value is
/// read a second time immediately before the put and the row is left alone (it is picked up on a later
/// run) if it is gone or has changed in between. What remains is the gap between that second read and
/// the put (a few milliseconds, once per legacy row); see push/README.md.
export async function stampLegacyExpiry(env, max = 150) {
  let cursor, stamped = 0;
  do {
    const page = await env.TOKENS.list({ cursor });
    cursor = page.list_complete ? undefined : page.cursor;
    for (const k of page.keys) {
      if (stamped >= max) return stamped;
      if (k.expiration || k.name.startsWith("ledger:")) continue;
      const raw = await env.TOKENS.get(k.name);
      if (raw == null) continue;
      if (!(await takeBudget(env, "legacy"))) return stamped;
      if ((await env.TOKENS.get(k.name)) !== raw) continue;   // changed or removed meanwhile: leave it
      await env.TOKENS.put(k.name, raw, { expirationTtl: REG_TTL_SECONDS });
      stamped++;
    }
  } while (cursor);
  return stamped;
}

// ---- APNs failure reporting ----
// Every send site checked `res.ok` and then threw the answer away, so a push that APNs refused was
// indistinguishable from one it delivered — from the worker, from the device, from anywhere. APNs
// puts the actual cause in a JSON `reason` (BadDeviceToken, ExpiredProviderToken, TopicDisallowed,
// InvalidProviderToken …), which is exactly the thing needed to tell "this one token is stale" apart
// from "no push has worked for anyone since the credentials changed". `wrangler tail` surfaces it.
/// FCM registration tokens: URL-safe base64 plus `:` and `-`, ~150-200 chars in practice.
const fcmToken = (t) => typeof t === "string" && /^[A-Za-z0-9_:\-]{100,512}$/.test(t);

/// Drop the given tokens from a node's list (a token the provider reported dead).
async function pruneTokens(env, nodeId, dead) {
  const rec = await env.TOKENS.get(nodeId, "json");
  const keep = (rec?.tokens || []).filter((t) => !dead.includes(t.token));
  await putOrDelete(env, nodeId, keep, rec?.revokedWeb, rec?.seen);
}

/// Write a node's record, or delete it when nothing is left to remember — no tokens AND no revoked
/// browsers (that list must outlive the last token, or a revoked browser could simply file again).
async function putOrDelete(env, nodeId, tokens, revokedWeb, seen) {
  if (tokens.length || (revokedWeb && revokedWeb.length)) await putRecord(env, nodeId, webRecord(tokens, revokedWeb, seen));
  else await env.TOKENS.delete(nodeId);
}

// ---- Web Push (browsers), optional: no-op unless the VAPID key pair and subject are set ----
//
// A browser linked to an account holds NO account key — only its own device key and the
// credential the account signed for it. So a browser's registration is authorized differently
// from a phone's: it presents that credential (which names the account, and the device's key) and
// signs the registration with the device key. The worker checks the account's signature on the
// credential, that the credential is for a WEB device, and the device's signature on the
// endpoint. Nobody can register an endpoint under an account that has not linked them.
//
// What is sent is a doorbell with no payload at all: the push service (Google, Mozilla, Apple,
// Microsoft) learns that this browser was rung and when, never by whom or about what. The page —
// or the notification the service worker shows — does the rest through the circle's relay.
//
// REVOCATION: the worker cannot see an account's device list, so the account tells it. A device
// that holds the account key signs `webpush-revoke-v1:<device>` (`/unregister-web`); the worker
// drops that browser's endpoint and remembers the device id, so the credential the browser kept
// can never file an endpoint again. Until an account device has said so — it has to be online
// once — a revoked browser can still be rung: it learns that something happened, nothing else.
// A registration also lapses on its own (WEB_REG_TTL_SECS; a live browser renews it each visit).
const WEB_RENEW_SECS = 7 * 24 * 3600;   // a live browser renews at most weekly
const WEB_REVOKED_MAX = 64;   // revoked browsers remembered per account (newest kept)
const CRED_DOMAIN = new TextEncoder().encode("haven-device-cred-v1");   // core/haven-p2p/src/device.rs
const WEB_MARK = new Uint8Array([0xf0, 0x9f, 0x8c, 0x90, 0x20]);        // "🌐 " — webpolicy::WEB_DEVICE_MARK

const webPushConfigured = (env) => !!(env.VAPID_PUBLIC_KEY && env.VAPID_PRIVATE_KEY && env.VAPID_SUBJECT);

/// The push services a subscription may point at. The worker POSTs to whatever endpoint it is
/// given, so without this list a registration would make it a request forwarder to any host.
const WEB_PUSH_HOSTS = [
  /^fcm\.googleapis\.com$/,                         // Chrome, Edge, Brave, Opera, Samsung
  /^updates\.push\.services\.mozilla\.com$/,       // Firefox
  /^([a-z0-9-]+\.)?push\.apple\.com$/,              // Safari (web.push.apple.com)
  /^[a-z0-9-]+\.notify\.windows\.com$/,             // Edge on Windows (WNS)
];
function webEndpoint(e) {
  if (typeof e !== "string" || e.length > 1024) return null;
  let u;
  try { u = new URL(e); } catch { return null; }
  if (u.protocol !== "https:" || u.port || u.username || u.password || u.hash) return null;
  return WEB_PUSH_HOSTS.some((h) => h.test(u.hostname)) ? u : null;
}

/// The device key a credential names, if the account (`nodeId`) really signed it for a web device.
/// `cred` is the credential's signed bytes — `domain ‖ account(32) ‖ created(8) ‖ name_len(4 LE) ‖
/// name ‖ device bundle`, the bundle starting with the device's Ed25519 key — and `credSig` the
/// Ed25519 half of the account's signature over them (the half this worker can check, as for every
/// other registration).
async function webDeviceOf(nodeId, credB64, credSigB64) {
  try {
    const acct = hexToBytes(nodeId), cred = base64ToBytes(credB64), sig = base64ToBytes(credSigB64);
    const d = CRED_DOMAIN.length;
    if (acct.length !== 32 || sig.length !== 64 || cred.length < d + 44 + 32 || cred.length > 16384) return null;
    for (let i = 0; i < d; i++) if (cred[i] !== CRED_DOMAIN[i]) return null;
    for (let i = 0; i < 32; i++) if (cred[d + i] !== acct[i]) return null;
    const nameLen = new DataView(cred.buffer, cred.byteOffset + d + 40, 4).getUint32(0, true);
    const nameAt = d + 44, devAt = nameAt + nameLen;
    if (nameLen < WEB_MARK.length || devAt + 32 > cred.length) return null;
    for (let i = 0; i < WEB_MARK.length; i++) if (cred[nameAt + i] !== WEB_MARK[i]) return null;   // a browser, by the account's word
    const key = await crypto.subtle.importKey("raw", acct, { name: "Ed25519" }, false, ["verify"]);
    if (!(await crypto.subtle.verify("Ed25519", key, sig, cred))) return null;
    return [...cred.slice(devAt, devAt + 32)].map((b) => b.toString(16).padStart(2, "0")).join("");
  } catch {
    return null;
  }
}

async function registerWeb(env, request, { nodeId, token, ts, sig, deviceId, cred, credSig }) {
  if (!webPushConfigured(env)) return json({ error: "web push is not configured" }, 404);
  if (!nodeId || !deviceId || !webEndpoint(token)) return json({ error: "nodeId + deviceId + endpoint required" }, 400);
  const named = await webDeviceOf(nodeId, cred, credSig);
  // The credential must name THIS device, and the device must have signed THIS endpoint. The
  // `webpush-v1:` prefix keeps the message apart from every other registration's.
  if (!named || named !== String(deviceId).toLowerCase() || !(await verifyReg(named, `webpush-v1:${token}`, ts, sig))) {
    return json({ error: "unauthorized" }, 401);
  }
  const nodeLimited = chargeNode(nodeId);
  if (nodeLimited) return nodeLimited;
  const now = Math.floor(Date.now() / 1000);
  const existing = await env.TOKENS.get(nodeId, "json");
  const rec = existing || { tokens: [] };
  // The account has revoked this browser: its credential is still a valid signature, and is no
  // longer the account's word.
  if ((rec.revokedWeb || []).includes(named)) return json({ error: "unauthorized" }, 401);
  const before = rec.tokens || [];
  const same = before.find((t) => t.platform === "web" && t.token === token && t.device === named);
  // Renewing an unchanged registration costs a KV write only once a week (see /register).
  if (same && same.exp - now > WEB_REG_TTL_SECS - WEB_RENEW_SECS) return json({ ok: true, devices: before.length });
  // One endpoint per browser: a new subscription replaces that device's old one.
  const tokens = liveTokens(before).filter((t) => t.token !== token && !(t.platform === "web" && t.device === named));
  tokens.push({ token, platform: "web", device: named, exp: now + WEB_REG_TTL_SECS, ...stampFor(ts) });   // a renewal write refreshes the stamp
  if (tokens.length > 10) tokens.splice(0, tokens.length - 10);
  if (!(await takeBudget(env, !existing ? "new" : same ? "renew" : "change", await budgetWho(env, request, nodeId)))) {
    if (same) return json({ ok: true, devices: before.length });   // a renewal can wait; the old one still has days left
    return busy();
  }
  await putRecord(env, nodeId, webRecord(tokens, rec.revokedWeb, today()));
  return json({ ok: true, devices: tokens.length });
}

/// A node's record: its tokens, plus the browsers its account has revoked (only when there are any,
/// so a record with none is byte-identical to what it always was).
function webRecord(tokens, revokedWeb, seen) {
  const rec = revokedWeb && revokedWeb.length ? { tokens, revokedWeb } : { tokens };
  if (Number.isFinite(seen)) rec.seen = seen;
  return rec;
}

/// The account revokes a browser. Signed by the ACCOUNT key (the node id), like a phone's
/// registration — a browser cannot do this to another browser, and nobody can do it to an account
/// that is not theirs. Idempotent, and answers the same whether or not the device was registered.
///
/// It never creates a row: revoking for an account the worker holds nothing for is a no-op (a key
/// costs nothing to mint, so a row created here would be an unbudgeted write). When the account does
/// have a row the revocation is recorded, and that write draws on the same daily allowance as any other
/// change (a refused one answers 503 and the app retries).
async function unregisterWeb(env, request, body) {
  // A browser turning its OWN notifications off carries its credential (see unregisterWebSelf); the
  // account's revocation of a browser carries none.
  if (body.cred !== undefined) return unregisterWebSelf(env, request, body);
  const { nodeId, deviceId, ts, sig } = body;
  const gated = await registrationGate(env, request, nodeId);
  if (gated) return gated;
  const device = String(deviceId || "").toLowerCase();
  if (!nodeId || !/^[0-9a-f]{64}$/.test(device)) return json({ error: "nodeId + deviceId required" }, 400);
  if (!(await verifyReg(nodeId, `webpush-revoke-v1:${device}`, ts, sig))) return json({ error: "unauthorized" }, 401);
  const nodeLimited = chargeNode(nodeId);
  if (nodeLimited) return nodeLimited;
  const rec = await env.TOKENS.get(nodeId, "json");
  if (!rec) return json({ ok: true });
  const tokens = (rec.tokens || []).filter((t) => !(t.platform === "web" && t.device === device));
  const revokedWeb = [...(rec.revokedWeb || []).filter((d) => d !== device), device].slice(-WEB_REVOKED_MAX);
  if (JSON.stringify(webRecord(tokens, revokedWeb)) !== JSON.stringify(webRecord(rec.tokens || [], rec.revokedWeb))) {
    if (!(await takeBudget(env, "change", await budgetWho(env, request, nodeId)))) return busy();
    await putRecord(env, nodeId, webRecord(tokens, revokedWeb, rec.seen));
  }
  return json({ ok: true });
}

/// A browser turns its own notifications off: it proves it is the device the account linked (the
/// account-signed credential names its key, and the key signs `webpush-off-v1:<endpoint>`, a message
/// disjoint from registration and revocation) and its endpoint is removed at once, instead of lingering
/// until the push service reports it dead or its registration lapses. It is NOT a revocation: the
/// browser may register again later. Idempotent, and answers the same whether or not the row existed.
async function unregisterWebSelf(env, request, { nodeId, deviceId, token, ts, sig, cred, credSig }) {
  const gated = await registrationGate(env, request, nodeId);
  if (gated) return gated;
  if (!deviceId || !webEndpoint(token)) return json({ error: "nodeId + deviceId + endpoint required" }, 400);
  const named = await webDeviceOf(nodeId, cred, credSig);
  if (!named || named !== String(deviceId).toLowerCase() || !(await verifyReg(named, `webpush-off-v1:${token}`, ts, sig))) {
    return json({ error: "unauthorized" }, 401);
  }
  const nodeLimited = chargeNode(nodeId);
  if (nodeLimited) return nodeLimited;
  const rec = await env.TOKENS.get(nodeId, "json");
  const before = (rec && rec.tokens) || [];
  // As unregisterDevice: a removal signed before the browser filed again does not remove the newer one.
  const tokens = before.filter((t) => !(t.platform === "web" && t.token === token && t.device === named && removalApplies(t, ts)));
  if (rec && tokens.length !== before.length) await putOrDelete(env, nodeId, tokens, rec.revokedWeb, rec.seen);
  return json({ ok: true });
}

let _vapid = new Map();   // audience → { jwt, at }
async function vapidAuth(env, audience) {
  const now = Math.floor(Date.now() / 1000);
  const hit = _vapid.get(audience);
  if (hit && now - hit.at < 3600) return hit.jwt;
  const pub = b64urlToBytes(env.VAPID_PUBLIC_KEY);
  if (pub.length !== 65 || pub[0] !== 4) throw new Error("VAPID_PUBLIC_KEY is not an uncompressed P-256 point");
  const key = await crypto.subtle.importKey("jwk", {
    kty: "EC", crv: "P-256", d: env.VAPID_PRIVATE_KEY.trim(),
    x: b64urlBytes(pub.slice(1, 33)), y: b64urlBytes(pub.slice(33, 65)),
  }, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const input = `${b64url(JSON.stringify({ typ: "JWT", alg: "ES256" }))}.${b64url(JSON.stringify({ aud: audience, exp: now + 12 * 3600, sub: env.VAPID_SUBJECT }))}`;
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(input));
  const jwt = `${input}.${b64urlBytes(new Uint8Array(sig))}`;
  if (_vapid.size > 16) _vapid.clear();
  _vapid.set(audience, { jwt, at: now });
  return jwt;
}

/// Ring each browser: an empty Web Push (no payload, so nothing to encrypt and nothing to read).
/// Returns the endpoints that are gone or expired so the caller can prune them. Never throws.
async function sendWebPushWake(env, tokens, ttlSeconds) {
  const dead = [];
  if (!webPushConfigured(env)) return dead;
  const now = Math.floor(Date.now() / 1000);
  for (const t of tokens) {
    const u = webEndpoint(t.token);
    if (!u || !(t.exp > now)) { dead.push(t.token); continue; }
    try {
      const res = await fetch(t.token, {
        method: "POST",
        headers: {
          authorization: `vapid t=${await vapidAuth(env, u.origin)}, k=${env.VAPID_PUBLIC_KEY}`,
          ttl: String(ttlSeconds),
          urgency: "high",
          "content-length": "0",
        },
      });
      if (res.ok) continue;
      console.error(`WEBPUSH FAIL status=${res.status} host=${u.hostname}`);
      if (res.status === 404 || res.status === 410) dead.push(t.token);
    } catch (e) {
      console.error(`WEBPUSH FAIL ${String(e).slice(0, 120)}`);
    }
  }
  return dead;
}

function b64urlToBytes(s) {
  return base64ToBytes(String(s || "").trim().replace(/-/g, "+").replace(/_/g, "/"));
}

// ---- FCM (HTTP v1) data-only wake, optional: no-op unless FCM_SERVICE_ACCOUNT is set ----
let _fcm = { token: null, at: 0 };
async function fcmAccessToken(env) {
  const now = Math.floor(Date.now() / 1000);
  if (_fcm.token && now - _fcm.at < 3000) return _fcm.token;
  const sa = JSON.parse(env.FCM_SERVICE_ACCOUNT);
  const header = b64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claims = b64url(JSON.stringify({
    iss: sa.client_email,
    scope: "https://www.googleapis.com/auth/firebase.messaging",
    aud: sa.token_uri || "https://oauth2.googleapis.com/token",
    iat: now,
    exp: now + 3600,
  }));
  const input = `${header}.${claims}`;
  const key = await crypto.subtle.importKey(
    "pkcs8", pemToBytes(sa.private_key),
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" }, false, ["sign"]
  );
  const sig = await crypto.subtle.sign("RSASSA-PKCS1-v1_5", key, new TextEncoder().encode(input));
  const res = await fetch(sa.token_uri || "https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: `grant_type=${encodeURIComponent("urn:ietf:params:oauth:grant-type:jwt-bearer")}&assertion=${input}.${b64urlBytes(new Uint8Array(sig))}`,
  });
  if (!res.ok) throw new Error(`fcm oauth ${res.status}`);
  _fcm = { token: (await res.json()).access_token, at: now };
  return _fcm.token;
}

/// Send a bare wake to each Android token. The payload carries NO content (`w`, plus `c` for a
/// call) — the app wakes, pulls the real message from the relay and decrypts it itself. Returns the
/// tokens FCM says are gone so the caller can prune them. Never throws: push is best-effort, and a
/// missing/invalid service account just means Android stays on its foreground service.
async function sendFcmWake(env, tokens, extra, ttlSeconds) {
  const dead = [];
  if (!env.FCM_SERVICE_ACCOUNT) return dead;
  let project, access;
  try {
    project = JSON.parse(env.FCM_SERVICE_ACCOUNT).project_id;
    access = await fcmAccessToken(env);
  } catch (e) {
    console.error(`FCM auth failed: ${String(e).slice(0, 120)}`);
    return dead;
  }
  for (const t of tokens) {
    const res = await fetch(`https://fcm.googleapis.com/v1/projects/${project}/messages:send`, {
      method: "POST",
      headers: { authorization: `Bearer ${access}`, "content-type": "application/json" },
      body: JSON.stringify({
        message: {
          token: t.token,
          data: { w: "1", ...extra },
          android: { priority: "HIGH", ttl: `${ttlSeconds}s`, collapse_key: extra.c ? "haven-call" : "haven" },
        },
      }),
    });
    if (res.ok) continue;
    let status = "";
    try { status = ((await res.clone().json()).error || {}).status || ""; } catch { /* not JSON */ }
    console.error(`FCM FAIL status=${res.status} ${status}`);
    if (res.status === 404 || status === "UNREGISTERED" || status === "INVALID_ARGUMENT") dead.push(t.token);
  }
  return dead;
}

async function logApns(where, res, token) {
  let reason = "";
  try { reason = ((await res.clone().json()) || {}).reason || ""; } catch { /* body not JSON */ }
  // No token, not even a prefix: the reason and status are what diagnose a failure, and a token
  // fragment would tie the line to one person's device.
  void token;
  console.error(`APNS FAIL ${where} status=${res.status} reason=${reason || "?"}`);
}

// ---- APNs provider JWT (ES256), cached ~50 min ----
let _cached = { jwt: null, at: 0 };
async function providerToken(env) {
  const now = Math.floor(Date.now() / 1000);
  if (_cached.jwt && now - _cached.at < 3000) return _cached.jwt;   // reuse for <50 min

  const header = b64url(JSON.stringify({ alg: "ES256", kid: env.APNS_KEY_ID }));
  const payload = b64url(JSON.stringify({ iss: env.APNS_TEAM_ID, iat: now }));
  const signingInput = `${header}.${payload}`;

  const key = await crypto.subtle.importKey(
    "pkcs8", pemToBytes(env.APNS_KEY),
    { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]
  );
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(signingInput));
  const jwt = `${signingInput}.${b64urlBytes(new Uint8Array(sig))}`;
  _cached = { jwt, at: now };
  return jwt;
}

function pemToBytes(pem) {
  const b64 = pem.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out.buffer;
}
function b64url(str) { return b64urlBytes(new TextEncoder().encode(str)); }
function b64urlBytes(bytes) {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
