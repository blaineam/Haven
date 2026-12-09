// push/worker.test.mjs — the blind push relay's security contract, run offline.
//
//   node --test push/worker.test.mjs
//
// The worker is imported as-is and driven through its real `fetch` handler with Request objects.
// Its two outside dependencies are faked: the `TOKENS` KV binding (an in-memory Map) and the global
// `fetch` it uses to reach APNs (a recorder that never touches the network). Registration
// signatures are made with node:crypto Ed25519 keys, exactly the shape the apps produce
// (`haven-push-register-v1:<nodeId>:<token>:<ts>`, nodeId = hex Ed25519 public key).
import test from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, sign as edSign } from 'node:crypto';

import worker, { resetFlagBudgets, purgeLedger, resetRegistrationLimits, budgetStep, RegistrationBudget, stampLegacyExpiry, sourceKeys, removalApplies } from './worker.js';
import { readFileSync } from 'node:fs';

// ── fakes ────────────────────────────────────────────────────────────────────────────────────────

function fakeKV() {
  const m = new Map();
  const writes = [];
  return {
    map: m,
    writes,
    async get(k, type) {
      const v = m.has(k) ? m.get(k).value : null;
      if (v == null) return null;
      return type === 'json' ? JSON.parse(v) : v;
    },
    async put(k, v, opts) { writes.push({ k, v, opts }); m.set(k, { value: v, opts }); },
    async delete(k) { m.delete(k); },
    async list({ prefix = '', cursor } = {}) {
      return {
        keys: [...m.keys()].filter((k) => k.startsWith(prefix)).map((name) => {
          const ttl = m.get(name).opts?.expirationTtl;
          return ttl ? { name, expiration: Math.floor(Date.now() / 1000) + ttl } : { name };
        }),
        list_complete: true,
      };
    },
  };
}

const apnsKey = generateKeyPairSync('ec', { namedCurve: 'P-256' })
  .privateKey.export({ type: 'pkcs8', format: 'pem' });

function fakeEnv() {
  resetRegistrationLimits();
  return {
    TOKENS: fakeKV(),
    APNS_KEY: apnsKey,
    APNS_KEY_ID: 'ABCDEFGHIJ',
    APNS_TEAM_ID: 'TEAM123456',
    APNS_TOPIC: 'com.example.haven',
    APNS_HOST: 'api.push.apple.com',
  };
}

/// Replace global fetch with a recorder answering `status` (or a per-call function).
function stubApns(status = 200) {
  const calls = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (url, init) => {
    calls.push({ url: String(url), init, body: init?.body ? JSON.parse(init.body) : undefined });
    const s = typeof status === 'function' ? status(String(url)) : status;
    return new Response(s === 200 ? '' : JSON.stringify({ reason: 'BadDeviceToken' }), { status: s });
  };
  return { calls, restore: () => { globalThis.fetch = real; } };
}

let ipSeq = 0;
const freshIp = () => `10.0.${Math.floor(++ipSeq / 250)}.${ipSeq % 250}`;

function post(path, body, ip = freshIp()) {
  return new Request(`https://push.example${path}`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'cf-connecting-ip': ip },
    body: typeof body === 'string' ? body : JSON.stringify(body),
  });
}

function identity() {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const raw = publicKey.export({ format: 'der', type: 'spki' }).subarray(-32);
  const nodeId = Buffer.from(raw).toString('hex');
  return {
    nodeId,
    sign(material, ts) {
      const msg = Buffer.from(`haven-push-register-v1:${nodeId}:${material}:${ts}`);
      return edSign(null, msg, privateKey).toString('base64');
    },
  };
}

const now = () => Math.floor(Date.now() / 1000);
const TOKEN_A = 'aa'.repeat(32);
const TOKEN_B = 'bb'.repeat(32);

async function register(env, id, token, extra = {}, path = '/register') {
  const ts = now();
  const res = await worker.fetch(post(path, { nodeId: id.nodeId, token, ts, sig: id.sign(token, ts), ...extra }), env);
  return { res, body: await res.json() };
}

// ── /register ────────────────────────────────────────────────────────────────────────────────────

test('/register accepts a registration signed by the identity key and stores the token', async () => {
  const env = fakeEnv();
  const id = identity();
  const { res, body } = await register(env, id, TOKEN_A, { platform: 'macos', sandbox: true });
  assert.equal(res.status, 200);
  assert.equal(body.devices, 1);
  const stored = await env.TOKENS.get(id.nodeId, 'json');
  assert.ok(Math.abs(stored.tokens[0].rts - now()) <= 2, 'the signed filing time is kept for replay protection');
  assert.ok(Math.abs(stored.tokens[0].rseen - now()) <= 2, 'and when this worker received it');
  delete stored.tokens[0].rts; delete stored.tokens[0].rseen;
  assert.deepEqual(stored, { tokens: [{ token: TOKEN_A, sandbox: true, platform: 'macos' }], seen: Math.floor(Date.now() / 86400000) });
});

test('/register rejects a signature made by a different identity (token hijack)', async () => {
  const env = fakeEnv();
  const victim = identity();
  const attacker = identity();
  const ts = now();
  const res = await worker.fetch(post('/register', {
    nodeId: victim.nodeId, token: TOKEN_A, ts, sig: attacker.sign(TOKEN_A, ts),
  }), env);
  assert.equal(res.status, 401);
  assert.equal(env.TOKENS.map.size, 0, 'nothing may be written for an unauthenticated registration');
});

test('/register rejects a signature over a different token (signature is bound to the token)', async () => {
  const env = fakeEnv();
  const id = identity();
  const ts = now();
  const res = await worker.fetch(post('/register', { nodeId: id.nodeId, token: TOKEN_B, ts, sig: id.sign(TOKEN_A, ts) }), env);
  assert.equal(res.status, 401);
});

test('/register rejects a stale timestamp outside the 5-minute window (replay)', async () => {
  const env = fakeEnv();
  const id = identity();
  const ts = now() - 301;
  const res = await worker.fetch(post('/register', { nodeId: id.nodeId, token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) }), env);
  assert.equal(res.status, 401);
});

test('/register rejects missing / malformed fields with 4xx, never 500', async () => {
  const env = fakeEnv();
  const id = identity();
  const ts = now();
  const cases = [
    { nodeId: id.nodeId, token: 'NOT-HEX', ts, sig: id.sign('NOT-HEX', ts) },   // non-hex token
    { token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) },                           // no nodeId
    { nodeId: id.nodeId, token: TOKEN_A, ts },                                    // no sig
    { nodeId: id.nodeId, token: TOKEN_A, ts, sig: '!!!not base64!!!' },           // garbage sig
    { nodeId: 'abcd', token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) },            // short node id
  ];
  for (const body of cases) {
    const res = await worker.fetch(post('/register', body), env);
    assert.ok(res.status >= 400 && res.status < 500, `expected 4xx for ${JSON.stringify(body)}, got ${res.status}`);
  }
  assert.equal(env.TOKENS.map.size, 0);
});

test('/register keeps one entry per token, supports multiple devices, and skips no-op writes', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_B);
  const writesBefore = env.TOKENS.writes.length;
  // Re-registering the newest token unchanged is the every-launch path: no KV write.
  const { body } = await register(env, id, TOKEN_B);
  assert.equal(body.devices, 2);
  assert.equal(env.TOKENS.writes.length, writesBefore, 'an unchanged re-registration must not spend a KV write');
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  assert.deepEqual(rec.tokens.map((t) => t.token), [TOKEN_A, TOKEN_B]);
});

test('/register caps an identity at 10 tokens, evicting the oldest', async () => {
  const env = fakeEnv();
  const id = identity();
  for (let i = 0; i < 12; i++) await register(env, id, i.toString(16).padStart(2, '0').repeat(16));
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  assert.equal(rec.tokens.length, 10);
  assert.equal(rec.tokens[0].token, '02'.repeat(16));
});

test('/register-voip and /register-owner also require the identity signature', async () => {
  const env = fakeEnv();
  const id = identity();
  const other = identity();
  for (const path of ['/register-voip', '/register-owner']) {
    const ts = now();
    const bad = await worker.fetch(post(path, { nodeId: id.nodeId, token: TOKEN_A, ts, sig: other.sign(TOKEN_A, ts) }), env);
    assert.equal(bad.status, 401, path);
    const { res } = await register(env, id, TOKEN_A, {}, path);
    assert.equal(res.status, 200, path);
  }
  assert.deepEqual((await env.TOKENS.get(`voip:${id.nodeId}`, 'json')).tokens.map(({ token, sandbox }) => ({ token, sandbox })), [{ token: TOKEN_A, sandbox: false }]);
  const owner = await env.TOKENS.get(`owner:${id.nodeId}`, 'json');
  assert.deepEqual({ token: owner.token, sandbox: owner.sandbox }, { token: TOKEN_A, sandbox: false });
});

// ── /notify ──────────────────────────────────────────────────────────────────────────────────────

test('/notify forwards the sealed ciphertext untouched to every registered device', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_B, { platform: 'macos', sandbox: true });
  const apns = stubApns(200);
  try {
    const sealed = Buffer.from('opaque-sealed-banner-bytes\u0000ÿ').toString('base64');
    const res = await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: sealed }), env);
    assert.equal(res.status, 200);
    assert.equal(apns.calls.length, 2);
    const ios = apns.calls.find((c) => c.url.endsWith(TOKEN_A));
    const mac = apns.calls.find((c) => c.url.endsWith(TOKEN_B));
    assert.equal(ios.body.e, sealed, 'ciphertext must be forwarded byte-for-byte');
    assert.equal(ios.body.aps['mutable-content'], 1, 'iOS gets the NSE path');
    assert.equal(ios.init.headers['apns-push-type'], 'alert');
    assert.ok(ios.url.startsWith('https://api.push.apple.com/'));
    // The fallback banner must never contain anything but generic text.
    assert.deepEqual(ios.body.aps.alert, { title: 'Haven', body: 'New activity' });
    assert.equal(mac.body.e, sealed);
    assert.equal(mac.body.aps.alert, undefined, 'macOS gets a silent push, no banner');
    assert.equal(mac.init.headers['apns-push-type'], 'background');
    assert.ok(mac.url.startsWith('https://api.sandbox.push.apple.com/'), 'sandbox tokens go to the sandbox host');
    assert.match(ios.init.headers.authorization, /^bearer [\w-]+\.[\w-]+\.[\w-]+$/, 'ES256 provider JWT');
  } finally { apns.restore(); }
});

test('/notify answers an unregistered node exactly like a registered one (no existence oracle) and sends nothing', async () => {
  const env = fakeEnv();
  const apns = stubApns(200);
  try {
    const res = await worker.fetch(post('/notify', { nodeId: identity().nodeId, ciphertext: 'AAAA' }), env);
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), { ok: true });
    assert.equal(apns.calls.length, 0);
  } finally { apns.restore(); }
});

test('/notify requires ciphertext unless silent', async () => {
  const env = fakeEnv();
  const res = await worker.fetch(post('/notify', { nodeId: identity().nodeId }), env);
  assert.equal(res.status, 400);
});

test('/notify prunes tokens APNs reports as gone (410) and keeps the rest', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_B);
  const apns = stubApns((url) => (url.endsWith(TOKEN_A) ? 410 : 200));
  try {
    await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }), env);
    assert.deepEqual((await env.TOKENS.get(id.nodeId, 'json')).tokens.map((t) => t.token), [TOKEN_B]);
  } finally { apns.restore(); }
});

test('/notify inlines the sealed event only while the payload fits APNs 4KB', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  const apns = stubApns(200);
  try {
    await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA', event: 'E'.repeat(100) }), env);
    await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA', event: 'E'.repeat(5000) }), env);
    assert.equal(apns.calls[0].body.ev, 'E'.repeat(100));
    assert.equal(apns.calls[1].body.ev, undefined, 'an oversized event must be dropped, not sent');
    assert.ok(apns.calls.every((c) => c.init.body.length < 4096));
  } finally { apns.restore(); }
});

test('/notify is rate limited per source IP (60/min) and the limit answers uniformly', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  const apns = stubApns(200);
  try {
    const ip = '192.0.2.77';
    for (let i = 0; i < 60; i++) await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }, ip), env);
    assert.equal(apns.calls.length, 60);
    const res = await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }, ip), env);
    assert.equal(res.status, 200);
    assert.equal(apns.calls.length, 60, 'the 61st request must not reach APNs');
    // A different source is unaffected.
    await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }, '192.0.2.78'), env);
    assert.equal(apns.calls.length, 61);
  } finally { apns.restore(); }
});

test('/notify is also capped per destination, across many sources', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  const apns = stubApns(200);
  try {
    for (let i = 0; i < 120; i++) await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }), env);
    assert.equal(apns.calls.length, 120);
    const res = await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }), env);
    assert.equal(res.status, 200, 'the cap answers uniformly');
    assert.equal(apns.calls.length, 120, 'one destination cannot be flooded from many addresses');
  } finally { apns.restore(); }
});

test('/call is capped per destination', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A, {}, '/register-voip');
  const apns = stubApns(200);
  try {
    for (let i = 0; i < 12; i++) await worker.fetch(post('/call', { nodeId: id.nodeId, ciphertext: 'c2VhbGVk' }), env);
    assert.equal(apns.calls.length, 12);
    await worker.fetch(post('/call', { nodeId: id.nodeId, ciphertext: 'c2VhbGVk' }), env);
    assert.equal(apns.calls.length, 12);
  } finally { apns.restore(); }
});

// ── /call ────────────────────────────────────────────────────────────────────────────────────────

test('/call rings VoIP tokens with a short expiry and the .voip topic', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A, {}, '/register-voip');
  const apns = stubApns(200);
  try {
    const res = await worker.fetch(post('/call', { nodeId: id.nodeId, ciphertext: 'c2VhbGVk' }), env);
    assert.equal(res.status, 200);
    assert.equal(apns.calls.length, 1);
    const h = apns.calls[0].init.headers;
    assert.equal(h['apns-push-type'], 'voip');
    assert.equal(h['apns-topic'], 'com.example.haven.voip');
    const exp = Number(h['apns-expiration']);
    assert.ok(exp > now() && exp <= now() + 46, 'a late call push must expire instead of ringing a ghost call');
    assert.deepEqual(apns.calls[0].body, { e: 'c2VhbGVk' });
  } finally { apns.restore(); }
});

test('/call falls back to a generic alert push when no VoIP token works', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);   // regular token only
  const apns = stubApns(200);
  try {
    await worker.fetch(post('/call', { nodeId: id.nodeId, ciphertext: 'c2VhbGVk' }), env);
    assert.equal(apns.calls.length, 1);
    assert.equal(apns.calls[0].body.call, 1);
    assert.equal(apns.calls[0].body.aps.alert.body, 'Incoming call');
    assert.equal(apns.calls[0].body.e, 'c2VhbGVk');
  } finally { apns.restore(); }
});

test('/call for an unknown node answers 200 and sends nothing', async () => {
  const env = fakeEnv();
  const apns = stubApns(200);
  try {
    const res = await worker.fetch(post('/call', { nodeId: identity().nodeId, ciphertext: 'x' }), env);
    assert.equal(res.status, 200);
    assert.equal(apns.calls.length, 0);
  } finally { apns.restore(); }
});

// ── /flag ────────────────────────────────────────────────────────────────────────────────────────

function signedFlag(reporter, subject, reason, ts = now(), action = 'report') {
  const material = `flag-v1:${subject}:${action}:${reason}`;
  return { actor: reporter.nodeId, subject, action, reason, ts, sig: reporter.sign(material, ts) };
}

test('/flag stores subject/action/category only — never the reporter — with a 90-day TTL', async () => {
  const env = fakeEnv();
  const reporter = identity();
  const subject = identity().nodeId;
  const res = await worker.fetch(post('/flag', signedFlag(reporter, subject, 'harassment')), env);
  assert.equal(res.status, 200);
  const rows = [...env.TOKENS.map.entries()].filter(([k]) => k.startsWith('ledger:'));
  assert.equal(rows.length, 1);
  const [key, { value, opts }] = rows[0];
  assert.deepEqual(JSON.parse(value), { subject, action: 'report', reason: 'harassment' });
  assert.ok(!key.includes(reporter.nodeId) && !value.includes(reporter.nodeId), 'reporter must not be stored');
  assert.equal(opts.expirationTtl, 90 * 24 * 3600);
});

test('/flag replayed inside the window rewrites the same row instead of adding one', async () => {
  const env = fakeEnv();
  const reporter = identity();
  const body = signedFlag(reporter, identity().nodeId, 'spam');
  await worker.fetch(post('/flag', body), env);
  await worker.fetch(post('/flag', body), env);
  assert.equal([...env.TOKENS.map.keys()].filter((k) => k.startsWith('ledger:')).length, 1);
});

test('/flag refuses non-report actions, unsigned flags and re-aimed signatures', async () => {
  const env = fakeEnv();
  const reporter = identity();
  const subject = identity().nodeId;
  // block is a private act and must not be expressible.
  let res = await worker.fetch(post('/flag', signedFlag(reporter, subject, 'x', now(), 'block')), env);
  assert.equal(res.status, 400);
  // A signature for subject A cannot be re-aimed at subject B.
  const good = signedFlag(reporter, subject, 'spam');
  res = await worker.fetch(post('/flag', { ...good, subject: identity().nodeId }), env);
  assert.equal(res.status, 401);
  // Nor its category changed.
  res = await worker.fetch(post('/flag', { ...good, reason: 'csam' }), env);
  assert.equal(res.status, 401);
  // A registration signature (over a hex token) is not a flag signature.
  const ts = now();
  res = await worker.fetch(post('/flag', { actor: reporter.nodeId, subject, action: 'report', reason: '', ts, sig: reporter.sign(TOKEN_A, ts) }), env);
  assert.equal(res.status, 401);
  assert.equal([...env.TOKENS.map.keys()].filter((k) => k.startsWith('ledger:')).length, 0);
});

test('/flag truncates the category to 64 chars (no free text leaves the circle)', async () => {
  const env = fakeEnv();
  const reporter = identity();
  const long = 'r'.repeat(200);
  // The client signs the truncated category — that is what the worker verifies.
  const body = signedFlag(reporter, identity().nodeId, long.slice(0, 64));
  body.reason = long;
  const res = await worker.fetch(post('/flag', body), env);
  assert.equal(res.status, 200);
  const [, { value }] = [...env.TOKENS.map.entries()].find(([k]) => k.startsWith('ledger:'));
  assert.equal(JSON.parse(value).reason.length, 64);
});

test('/flag has an endpoint-wide budget that no number of fresh keys or sources can exceed', async () => {
  resetFlagBudgets();
  const env = fakeEnv();
  const count = () => [...env.TOKENS.map.keys()].filter((k) => k.startsWith('ledger:')).length;
  for (let i = 0; i < 60; i++) {
    const res = await worker.fetch(post('/flag', signedFlag(identity(), identity().nodeId, 'spam')), env);
    assert.equal(res.status, 200, 'over-budget answers look like success');
  }
  assert.equal(count(), 20, 'only the burst budget reaches KV');
  resetFlagBudgets();
});

test('/flag cannot bury one subject under sybil reports', async () => {
  resetFlagBudgets();
  const env = fakeEnv();
  const subject = identity().nodeId;
  for (let i = 0; i < 10; i++) await worker.fetch(post('/flag', signedFlag(identity(), subject, `spam${i}`)), env);
  assert.equal([...env.TOKENS.map.keys()].filter((k) => k.startsWith('ledger:')).length, 3);
  // another subject is unaffected
  await worker.fetch(post('/flag', signedFlag(identity(), identity().nodeId, 'spam')), env);
  assert.equal([...env.TOKENS.map.keys()].filter((k) => k.startsWith('ledger:')).length, 4);
  resetFlagBudgets();
});

test('the ledger sweep removes rows older than 90 days (even without a TTL) and keeps newer ones', async () => {
  const env = fakeEnv();
  const day = 86400e3;
  const at = (d) => new Date(Date.now() - d * day).toISOString();
  const row = JSON.stringify({ subject: 'a'.repeat(64), action: 'report', reason: 'spam' });
  await env.TOKENS.put(`ledger:${at(120)}:aaaaaaaaaaaaaaaa`, row);   // legacy row, no TTL
  await env.TOKENS.put(`ledger:${at(91)}:bbbbbbbbbbbbbbbb`, row);
  await env.TOKENS.put(`ledger:${at(89)}:cccccccccccccccc`, row);
  await env.TOKENS.put(`ledger:${at(1)}:dddddddddddddddd`, row);
  await env.TOKENS.put('ledger:garbage', row);                         // unreadable time: not kept
  const NODE_A = 'ab'.repeat(32);
  await env.TOKENS.put(NODE_A, JSON.stringify({ tokens: [{ token: TOKEN_A }] }));   // registry untouched
  await env.TOKENS.put(`owner:${NODE_A}`, '{}');
  assert.equal(await purgeLedger(env), 3);
  const left = [...env.TOKENS.map.keys()];
  assert.equal(left.filter((k) => k.startsWith('ledger:')).length, 2);
  assert.ok(left.includes(NODE_A) && left.includes(`owner:${NODE_A}`));
});

test('scheduled() runs the ledger sweep even when APNs is not configured', async () => {
  const env = fakeEnv();
  delete env.APNS_KEY;
  await env.TOKENS.put(`ledger:${new Date(Date.now() - 200 * 86400e3).toISOString()}:eeeeeeeeeeeeeeee`, '{}');
  const pending = [];
  await worker.scheduled({}, env, { waitUntil: (p) => pending.push(p) });
  await Promise.allSettled(pending);
  assert.equal([...env.TOKENS.map.keys()].filter((k) => k.startsWith('ledger:')).length, 0);
});

test('the Cloudflare ruleset for /flag is valid and targets POST /flag only', () => {
  const rs = JSON.parse(readFileSync(new URL('./cloudflare-flag-ratelimit.json', import.meta.url), 'utf8'));
  assert.equal(rs.phase, 'http_ratelimit');
  assert.equal(rs.rules.length, 1);
  const [r] = rs.rules;
  assert.match(r.expression, /\/flag/);
  assert.match(r.expression, /POST/);
  assert.equal(r.action, 'block');
  assert.ok(r.ratelimit.requests_per_period <= 10 && r.ratelimit.characteristics.includes('ip.src'));
});

// ── misc ─────────────────────────────────────────────────────────────────────────────────────────

test('GET is a health check and unknown paths are 404', async () => {
  const env = fakeEnv();
  const get = await worker.fetch(new Request('https://push.example/'), env);
  assert.deepEqual(await get.json(), { ok: true, service: 'haven-push' });
  const nf = await worker.fetch(post('/nope', {}), env);
  assert.equal(nf.status, 404);
});

test('scheduled() silently nudges every S3 owner and drops owners whose token died', async () => {
  const env = fakeEnv();
  const alive = identity();
  const dead = identity();
  await register(env, alive, TOKEN_A, {}, '/register-owner');
  await register(env, dead, TOKEN_B, {}, '/register-owner');
  const apns = stubApns((url) => (url.endsWith(TOKEN_B) ? 410 : 200));
  try {
    const pending = [];
    await worker.scheduled({}, env, { waitUntil: (p) => pending.push(p) });
    await Promise.all(pending);
    assert.equal(apns.calls.length, 2);
    for (const c of apns.calls) {
      assert.deepEqual(c.body, { aps: { 'content-available': 1 }, remint: 1 });
      assert.equal(c.init.headers['apns-push-type'], 'background');
    }
    assert.ok(await env.TOKENS.get(`owner:${alive.nodeId}`));
    assert.equal(await env.TOKENS.get(`owner:${dead.nodeId}`), null);
  } finally { apns.restore(); }
});

// ── cross-implementation contract with the Rust core ─────────────────────────────────────────────

test('a registration signed by the Rust core (shared vector) verifies in the worker', async () => {
  // Same constants as core/haven-ffi/tests/links_and_moderation.rs
  // (push_registration_signature_matches_the_worker_vector): Account::from_seed([0x42; 32])
  // .sign_push_registration(TOKEN, TS). If either side changes the signed message, one of the two
  // tests fails instead of every device silently losing push.
  const nodeId = 'a2cdb6c5843e48f2b000afce44b4ba4aa83b8d2cd762d12857b1640dd90f5367';
  const token = 'abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789';
  const ts = 1_800_000_000;
  const sig = 'rnpFvI/SWgHX41JnDTwq2iaKI430QtUkANrLLUhD3j59ygsJKZyLc3ZOpap1Su8uJSKc/DsK//rejAgNn/BJAA==';
  const realNow = Date.now;
  Date.now = () => ts * 1000 + 10_000;   // inside the 5-minute freshness window
  try {
    const env = fakeEnv();
    const ok = await worker.fetch(post('/register', { nodeId, token, ts, sig }), env);
    assert.equal(ok.status, 200);
    const flipped = Buffer.from(sig, 'base64'); flipped[5] ^= 1;
    const bad = await worker.fetch(post('/register', { nodeId, token, ts, sig: flipped.toString('base64') }), fakeEnv());
    assert.equal(bad.status, 401);
  } finally { Date.now = realNow; }
});

// ── Android FCM wake (optional layer; content-free) ──────────────────────────────────────────────

import { generateKeyPairSync as genKeys } from 'node:crypto';

const FCM_TOKEN = 'fcm_' + 'AbC-_9:'.repeat(30);
const fcmSa = () => JSON.stringify({
  project_id: 'haven-test',
  client_email: 'push@haven-test.iam.gserviceaccount.com',
  private_key: genKeys('rsa', { modulusLength: 2048 }).privateKey.export({ type: 'pkcs8', format: 'pem' }),
  token_uri: 'https://oauth2.googleapis.com/token',
});

// Exact-host (or subdomain) match; a substring check would also accept evil.example/?x=apple.com.
function onHost(u, domain) {
  try { const h = new URL(u).hostname; return h === domain || h.endsWith('.' + domain); } catch { return false; }
}

function stubFcm(sendStatus = 200) {
  const calls = [];
  const real = globalThis.fetch;
  globalThis.fetch = async (url, init) => {
    const u = String(url);
    calls.push({ url: u, init, body: init?.body && onHost(u, 'fcm.googleapis.com') ? JSON.parse(init.body) : init?.body });
    if (onHost(u, 'oauth2.googleapis.com')) return new Response(JSON.stringify({ access_token: 'ya29.fake' }), { status: 200 });
    if (onHost(u, 'fcm.googleapis.com')) {
      return sendStatus === 200
        ? new Response('{}', { status: 200 })
        : new Response(JSON.stringify({ error: { status: 'UNREGISTERED' } }), { status: sendStatus });
    }
    return new Response('', { status: 200 });   // APNs
  };
  return { calls, restore: () => { globalThis.fetch = real; } };
}

async function registerAndroid(env, id, token = FCM_TOKEN) {
  const ts = now();
  const res = await worker.fetch(post('/register', {
    nodeId: id.nodeId, token, platform: 'android', ts, sig: id.sign(`fcm-v1:${token}`, ts),
  }), env);
  return { res, body: await res.json() };
}

test('/register accepts an Android FCM token signed over fcm-v1:<token>', async () => {
  const env = fakeEnv();
  const id = identity();
  const { res, body } = await registerAndroid(env, id);
  assert.equal(res.status, 200);
  assert.equal(body.devices, 1);
  const rec = JSON.parse(env.TOKENS.map.get(id.nodeId).value);
  assert.equal(rec.tokens[0].platform, 'android');
});

test('/register rejects an Android token signed WITHOUT the fcm-v1 prefix (no cross-protocol replay)', async () => {
  const env = fakeEnv();
  const id = identity();
  const ts = now();
  const res = await worker.fetch(post('/register', {
    nodeId: id.nodeId, token: FCM_TOKEN, platform: 'android', ts, sig: id.sign(FCM_TOKEN, ts),
  }), env);
  assert.equal(res.status, 401);
  // …and a non-token string never registers as android either.
  const bad = await worker.fetch(post('/register', {
    nodeId: id.nodeId, token: 'short', platform: 'android', ts, sig: id.sign('fcm-v1:short', ts),
  }), env);
  assert.equal(bad.status, 400);
});

test('/notify wakes an Android device with a data-only, content-free, high-priority message', async () => {
  const env = { ...fakeEnv(), FCM_SERVICE_ACCOUNT: fcmSa() };
  const id = identity();
  await registerAndroid(env, id);
  const fcm = stubFcm(200);
  try {
    const res = await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'c2VjcmV0', event: 'ZXZlbnQ=' }), env);
    assert.equal(res.status, 200);
    const send = fcm.calls.find((c) => c.url.includes('/v1/projects/haven-test/messages:send'));
    assert.ok(send, 'FCM send happened');
    assert.equal(send.init.headers.authorization, 'Bearer ya29.fake');
    const m = send.body.message;
    assert.equal(m.token, FCM_TOKEN);
    assert.deepEqual(m.data, { w: '1' }, 'the wake carries no content at all');
    assert.equal(m.notification, undefined, 'data-only: no notification block');
    assert.equal(m.android.priority, 'HIGH');
    assert.ok(!JSON.stringify(send.body).includes('c2VjcmV0'), 'ciphertext never reaches FCM');
    assert.equal(fcm.calls.filter((c) => onHost(c.url, 'apple.com')).length, 0, 'no APNs call for an Android-only node');
  } finally { fcm.restore(); }
});

test('/notify prunes an Android token FCM reports UNREGISTERED and never touches APNs tokens', async () => {
  const env = { ...fakeEnv(), FCM_SERVICE_ACCOUNT: fcmSa() };
  const id = identity();
  await register(env, id, TOKEN_A);
  await registerAndroid(env, id);
  const fcm = stubFcm(404);
  try {
    const res = await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'YQ==' }), env);
    assert.equal(res.status, 200, 'the iOS device still succeeded');
    const rec = JSON.parse(env.TOKENS.map.get(id.nodeId).value);
    assert.deepEqual(rec.tokens.map((t) => t.token), [TOKEN_A], 'dead Android token dropped, iOS kept');
    assert.ok(fcm.calls.some((c) => c.url.endsWith(TOKEN_A)), 'APNs got only the hex token');
    assert.ok(!fcm.calls.some((c) => onHost(c.url, 'apple.com') && c.url.includes(FCM_TOKEN)));
  } finally { fcm.restore(); }
});

test('Android push is a silent no-op until FCM_SERVICE_ACCOUNT is configured', async () => {
  const env = fakeEnv();   // no service account
  const id = identity();
  await registerAndroid(env, id);
  const fcm = stubFcm(200);
  try {
    const res = await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'YQ==' }), env);
    assert.ok([200, 502].includes(res.status), 'never a 500');
    assert.equal(fcm.calls.length, 0, 'nothing is sent');
  } finally { fcm.restore(); }
});

test('/call wakes Android with a short-lived data message and does not send its token to APNs', async () => {
  const env = { ...fakeEnv(), FCM_SERVICE_ACCOUNT: fcmSa() };
  const id = identity();
  await registerAndroid(env, id);
  const fcm = stubFcm(200);
  try {
    const res = await worker.fetch(post('/call', { nodeId: id.nodeId, ciphertext: 'c2VhbGVk' }), env);
    assert.equal(res.status, 200);
    const send = fcm.calls.find((c) => c.url.includes('messages:send'));
    assert.deepEqual(send.body.message.data, { w: '1', c: '1' });
    assert.equal(send.body.message.android.ttl, '45s');
    assert.equal(fcm.calls.filter((c) => onHost(c.url, 'apple.com')).length, 0);
  } finally { fcm.restore(); }
});

// ── Web Push (browsers) ──────────────────────────────────────────────────────────────────────────
//
// A browser holds no account key: it registers with its DEVICE key plus the credential the
// account signed for that device. `webDevice` builds exactly what the core produces
// (core/haven-p2p/src/device.rs `DeviceCredential::signing_bytes`): the signed bytes and the
// Ed25519 half of the account's signature over them.
import { createPublicKey, verify as cryptoVerify } from 'node:crypto';

const vapidPair = generateKeyPairSync('ec', { namedCurve: 'P-256' });
const vapidJwk = vapidPair.privateKey.export({ format: 'jwk' });
const VAPID_PUBLIC = Buffer.concat([Buffer.from([4]), Buffer.from(vapidJwk.x, 'base64url'), Buffer.from(vapidJwk.y, 'base64url')]).toString('base64url');
const webEnv = () => ({ ...fakeEnv(), VAPID_PUBLIC_KEY: VAPID_PUBLIC, VAPID_PRIVATE_KEY: vapidJwk.d, VAPID_SUBJECT: 'https://haven.example/contact' });

function edIdentity() {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const raw = Buffer.from(publicKey.export({ format: 'der', type: 'spki' }).subarray(-32));
  return { raw, hex: raw.toString('hex'), signRaw: (bytes) => edSign(null, bytes, privateKey) };
}

/// A device the account has linked. `name` decides whether it is a web device ("🌐 …").
function webDevice(account, name = '🌐 Chrome on Mac') {
  const dev = edIdentity();
  const nameB = Buffer.from(name, 'utf8');
  const head = Buffer.alloc(12);
  head.writeBigUInt64LE(1700000000n, 0);
  head.writeUInt32LE(nameB.length, 8);
  // The bundle is ed25519(32) ‖ x25519(32) ‖ post-quantum keys; only its first 32 bytes matter here.
  const bundle = Buffer.concat([dev.raw, Buffer.alloc(200, 7)]);
  const signed = Buffer.concat([Buffer.from('haven-device-cred-v1'), account.raw, head, nameB, bundle]);
  return {
    dev,
    cred: signed.toString('base64'),
    credSig: account.signRaw(signed).toString('base64'),
    sign: (endpoint, ts) => dev.signRaw(Buffer.from(`haven-push-register-v1:${dev.hex}:webpush-v1:${endpoint}:${ts}`)).toString('base64'),
  };
}

const ENDPOINT = 'https://fcm.googleapis.com/fcm/send/abc123:def';
function webReg(account, d, over = {}) {
  const ts = now();
  const endpoint = over.token ?? ENDPOINT;
  return { nodeId: account.hex, platform: 'web', token: endpoint, ts, sig: d.sign(endpoint, ts), deviceId: d.dev.hex, cred: d.cred, credSig: d.credSig, ...over };
}
async function send(env, path, body) {
  const res = await worker.fetch(post(path, body), env);
  return { res, body: await res.json() };
}

test('a browser asks for the VAPID key cross-origin; there is none until Web Push is configured', async () => {
  const get = (env) => worker.fetch(new Request('https://push.example/webpush'), env);
  assert.equal((await get(fakeEnv())).status, 404);
  const res = await get(webEnv());
  assert.equal(res.status, 200);
  assert.equal(res.headers.get('access-control-allow-origin'), '*');
  assert.deepEqual(await res.json(), { key: VAPID_PUBLIC });
  const pre = await worker.fetch(new Request('https://push.example/register', { method: 'OPTIONS' }), webEnv());
  assert.equal(pre.status, 204);
  assert.equal(pre.headers.get('access-control-allow-origin'), '*');
  assert.match(pre.headers.get('access-control-allow-headers'), /content-type/);
});

test('a linked browser registers its endpoint with its device key and the account-signed credential', async () => {
  const env = webEnv();
  const account = edIdentity();
  const d = webDevice(account);
  const { res, body } = await send(env, '/register', webReg(account, d));
  assert.equal(res.status, 200, JSON.stringify(body));
  const [t] = (await env.TOKENS.get(account.hex, 'json')).tokens;
  assert.equal(t.token, ENDPOINT);
  assert.equal(t.platform, 'web');
  assert.equal(t.device, d.dev.hex);
  assert.ok(t.exp > now() + 29 * 86400, 'a registration lasts about thirty days');

  // Renewing it straight away is not a KV write; a new endpoint replaces the old one.
  const writes = env.TOKENS.writes.length;
  assert.equal((await send(env, '/register', webReg(account, d))).res.status, 200);
  assert.equal(env.TOKENS.writes.length, writes);
  const next = 'https://updates.push.services.mozilla.com/wpush/v2/xyz';
  assert.equal((await send(env, '/register', webReg(account, d, { token: next }))).res.status, 200);
  assert.deepEqual((await env.TOKENS.get(account.hex, 'json')).tokens.map((x) => x.token), [next]);
});

test('nobody registers a browser under an account that has not linked it', async () => {
  const env = webEnv();
  const account = edIdentity(), stranger = edIdentity();
  const d = webDevice(account);
  const refused = async (body, why) => {
    const { res } = await send(env, '/register', body);
    assert.equal(res.status, 401, why);
  };
  // A credential signed by some other account, presented under the victim's node id.
  const forged = webDevice(stranger);
  await refused(webReg(account, forged), 'a credential the account did not sign');
  // A real credential, but the endpoint signed by a different device key.
  const other = webDevice(account);
  await refused({ ...webReg(account, d), sig: other.sign(ENDPOINT, now()) }, 'signed by another device');
  await refused({ ...webReg(account, d), deviceId: other.dev.hex }, 'the credential names a different device');
  // A signature over a different endpoint, and one without the webpush prefix.
  await refused({ ...webReg(account, d), token: 'https://fcm.googleapis.com/fcm/send/other' }, 'signed for another endpoint');
  const ts = now();
  await refused({ ...webReg(account, d), ts, sig: d.dev.signRaw(Buffer.from(`haven-push-register-v1:${d.dev.hex}:${ENDPOINT}:${ts}`)).toString('base64') }, 'no webpush-v1 prefix');
  // A stale timestamp.
  const old = now() - 3600;
  await refused({ ...webReg(account, d), ts: old, sig: d.sign(ENDPOINT, old) }, 'stale');
  // A credential for a device the account did NOT mark as a browser (a phone's credential).
  const phone = webDevice(account, "Blaine's iPhone");
  await refused(webReg(account, phone), 'not a web device');
  // A tampered credential: the mark added after the account signed.
  const tampered = Buffer.from(phone.cred, 'base64');
  await refused({ ...webReg(account, phone), cred: Buffer.concat([tampered.subarray(0, 64), Buffer.from('🌐 '), tampered.subarray(64)]).toString('base64') }, 'tampered');
  assert.equal(env.TOKENS.map.size, 0, 'nothing is stored for a refused registration');
});

test('an endpoint must be a known push service over https, and Web Push must be configured', async () => {
  const account = edIdentity();
  const d = webDevice(account);
  for (const bad of [
    'https://evil.example/hook', 'http://fcm.googleapis.com/fcm/send/x', 'https://fcm.googleapis.com.evil.example/x',
    'https://fcm.googleapis.com:8443/x', 'https://user@fcm.googleapis.com/x', 'not a url', `https://fcm.googleapis.com/${'a'.repeat(1100)}`,
  ]) {
    const { res } = await send(webEnv(), '/register', webReg(account, d, { token: bad }));
    assert.equal(res.status, 400, bad);
  }
  for (const good of ['https://web.push.apple.com/QGx', 'https://db5p.notify.windows.com/w/?token=abc']) {
    const { res } = await send(webEnv(), '/register', webReg(account, d, { token: good }));
    assert.equal(res.status, 200, good);
  }
  assert.equal((await send(fakeEnv(), '/register', webReg(account, d))).res.status, 404, 'off until the owner sets the VAPID keys');
});

test('/notify rings a browser with an empty, VAPID-signed push — and nothing else', async () => {
  const env = webEnv();
  const account = edIdentity();
  await send(env, '/register', webReg(account, webDevice(account)));
  const apns = stubApns(200);
  try {
    const { res } = await send(env, '/notify', { nodeId: account.hex, ciphertext: 'c2VhbGVk', event: 'ZXZlbnQ=' });
    assert.equal(res.status, 200);
    assert.equal(apns.calls.length, 1, 'one request, to the push service only');
    const call = apns.calls[0];
    assert.equal(call.url, ENDPOINT);
    assert.equal(call.init.method, 'POST');
    assert.equal(call.init.body, undefined, 'no payload: nothing to read, nothing to decrypt');
    assert.equal(call.init.headers.ttl, '300');
    const m = /^vapid t=([^,]+), k=(.+)$/.exec(call.init.headers.authorization);
    assert.ok(m, call.init.headers.authorization);
    assert.equal(m[2], VAPID_PUBLIC);
    const [h, c, s] = m[1].split('.');
    assert.deepEqual(JSON.parse(Buffer.from(h, 'base64url')), { typ: 'JWT', alg: 'ES256' });
    const claims = JSON.parse(Buffer.from(c, 'base64url'));
    assert.equal(claims.aud, 'https://fcm.googleapis.com');
    assert.equal(claims.sub, 'https://haven.example/contact');
    assert.ok(claims.exp > now() && claims.exp <= now() + 24 * 3600, 'the push services refuse a token valid for more than a day');
    const pub = createPublicKey({ key: { kty: 'EC', crv: 'P-256', x: vapidJwk.x, y: vapidJwk.y }, format: 'jwk' });
    assert.ok(cryptoVerify('sha256', Buffer.from(`${h}.${c}`), { key: pub, dsaEncoding: 'ieee-p1363' }, Buffer.from(s, 'base64url')), 'signed by the VAPID key');

    // A silent notify (my own post reaching my other devices) must not ring a browser: a browser
    // has to show something for every push it gets.
    await send(env, '/notify', { nodeId: account.hex, silent: true });
    assert.equal(apns.calls.length, 1);
    // A call rings it too, briefly.
    await send(env, '/call', { nodeId: account.hex, ciphertext: '_' });
    assert.equal(apns.calls.length, 2);
    assert.equal(apns.calls[1].init.headers.ttl, '45');
  } finally { apns.restore(); }
});

test('a browser that unsubscribed, or whose registration lapsed, is forgotten', async () => {
  const env = webEnv();
  const account = edIdentity();
  await send(env, '/register', webReg(account, webDevice(account)));
  const gone = stubApns(410);
  try {
    await send(env, '/notify', { nodeId: account.hex, ciphertext: 'c2VhbGVk' });
  } finally { gone.restore(); }
  assert.equal(await env.TOKENS.get(account.hex, 'json'), null, 'a 410 from the push service drops the endpoint');

  await send(env, '/register', webReg(account, webDevice(account)));
  const rec = await env.TOKENS.get(account.hex, 'json');
  rec.tokens[0].exp = now() - 1;
  await env.TOKENS.put(account.hex, JSON.stringify(rec));
  const quiet = stubApns(200);
  try {
    await send(env, '/notify', { nodeId: account.hex, ciphertext: 'c2VhbGVk' });
    assert.equal(quiet.calls.length, 0, 'an expired registration is not rung');
  } finally { quiet.restore(); }
  assert.equal(await env.TOKENS.get(account.hex, 'json'), null);
});

test('a browser registration leaves the account\'s phones exactly as they were', async () => {
  const env = webEnv();
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  const raw = Buffer.from(publicKey.export({ format: 'der', type: 'spki' }).subarray(-32));
  const account = { raw, hex: raw.toString('hex'), signRaw: (b) => edSign(null, b, privateKey) };
  const ts = now();
  const sig = account.signRaw(Buffer.from(`haven-push-register-v1:${account.hex}:${TOKEN_A}:${ts}`)).toString('base64');
  assert.equal((await send(env, '/register', { nodeId: account.hex, token: TOKEN_A, ts, sig })).res.status, 200);
  await send(env, '/register', webReg(account, webDevice(account)));
  const apns = stubApns((url) => (new URL(url).hostname === 'fcm.googleapis.com' ? 410 : 200));
  try {
    const { res } = await send(env, '/notify', { nodeId: account.hex, ciphertext: 'c2VhbGVk' });
    assert.equal(res.status, 200);
    assert.equal(apns.calls.filter((c) => new URL(c.url).hostname === 'api.push.apple.com').length, 1, 'the phone is still pushed');
  } finally { apns.restore(); }
  assert.deepEqual((await env.TOKENS.get(account.hex, 'json')).tokens.map((t) => t.token), [TOKEN_A], 'only the dead browser is dropped');
});


test('a browser registration built by the Rust core (shared vector) verifies in the worker', async () => {
  // push/webpush-vector.json is produced by core/haven-ffi/tests/links_and_moderation.rs
  // (web_push_registration_matches_the_worker_vector) from fixed seeds. The worker reads the
  // credential's raw bytes, so this is what keeps its parser and the core's layout the same thing.
  const { readFileSync } = await import('node:fs');
  const v = JSON.parse(readFileSync(new URL('./webpush-vector.json', import.meta.url), 'utf8'));
  const realNow = Date.now;
  Date.now = () => v.ts * 1000 + 10_000;
  try {
    const env = webEnv();
    const ok = await send(env, '/register', v);
    assert.equal(ok.res.status, 200, JSON.stringify(ok.body));
    assert.equal((await env.TOKENS.get(v.nodeId, 'json')).tokens[0].device, v.deviceId);
    const flipped = Buffer.from(v.cred, 'base64'); flipped[70] ^= 1;   // inside the signed name
    assert.equal((await send(webEnv(), '/register', { ...v, cred: flipped.toString('base64') })).res.status, 401);
  } finally { Date.now = realNow; }
});

test('the account revokes a browser: its endpoint is dropped and its credential files nothing again', async () => {
  const env = webEnv();
  const account = edIdentity();
  const d = webDevice(account), other = webDevice(account);
  const next = 'https://updates.push.services.mozilla.com/wpush/v2/other';
  await send(env, '/register', webReg(account, d));
  await send(env, '/register', webReg(account, other, { token: next }));
  const revoke = (signer, device, ts = now()) => ({
    nodeId: account.hex, deviceId: device, ts,
    sig: signer.signRaw(Buffer.from(`haven-push-register-v1:${account.hex}:webpush-revoke-v1:${device}:${ts}`)).toString('base64'),
  });

  // Only the ACCOUNT can: not the browser itself, not another of the account's browsers, not a stranger.
  for (const [who, signer] of [['the browser', d.dev], ['another browser', other.dev], ['a stranger', edIdentity()]]) {
    assert.equal((await send(env, '/unregister-web', revoke(signer, d.dev.hex))).res.status, 401, who);
  }
  assert.equal((await send(env, '/unregister-web', revoke(account, d.dev.hex, now() - 3600))).res.status, 401, 'stale');
  assert.equal((await send(env, '/unregister-web', { ...revoke(account, d.dev.hex), deviceId: 'nope' })).res.status, 400);
  assert.equal((await env.TOKENS.get(account.hex, 'json')).tokens.length, 2, 'nothing changed');

  assert.equal((await send(env, '/unregister-web', revoke(account, d.dev.hex))).res.status, 200);
  let rec = await env.TOKENS.get(account.hex, 'json');
  assert.deepEqual(rec.tokens.map((t) => t.token), [next], 'only the revoked browser is dropped');
  assert.deepEqual(rec.revokedWeb, [d.dev.hex]);
  // Its credential is still a valid signature — and is refused; the other browser is untouched.
  assert.equal((await send(env, '/register', webReg(account, d))).res.status, 401, 'a revoked browser cannot file again');
  assert.equal((await send(env, '/register', webReg(account, other, { token: next }))).res.status, 200);
  // Idempotent, and no extra write for a repeat.
  const writes = env.TOKENS.writes.length;
  assert.equal((await send(env, '/unregister-web', revoke(account, d.dev.hex))).res.status, 200);
  assert.equal(env.TOKENS.writes.length, writes);

  // The list survives everything else that rewrites the record: the last token going away…
  const gone = stubApns(410);
  try { await send(env, '/notify', { nodeId: account.hex, ciphertext: 'c2VhbGVk' }); } finally { gone.restore(); }
  rec = await env.TOKENS.get(account.hex, 'json');
  assert.deepEqual({ tokens: rec.tokens, revokedWeb: rec.revokedWeb }, { tokens: [], revokedWeb: [d.dev.hex] }, 'remembered with no tokens left');
  assert.equal((await send(env, '/register', webReg(account, d))).res.status, 401);
  // …and a phone of the same account registering.
  const ts = now();
  const sig = account.signRaw(Buffer.from(`haven-push-register-v1:${account.hex}:${TOKEN_A}:${ts}`)).toString('base64');
  assert.equal((await send(env, '/register', { nodeId: account.hex, token: TOKEN_A, ts, sig })).res.status, 200);
  assert.deepEqual((await env.TOKENS.get(account.hex, 'json')).revokedWeb, [d.dev.hex]);
  assert.equal((await send(env, '/register', webReg(account, d))).res.status, 401);
});

function revokeBody(account, d) {
  const ts = now();
  const sig = account.signRaw(Buffer.from(`haven-push-register-v1:${account.hex}:webpush-revoke-v1:${d.dev.hex}:${ts}`)).toString('base64');
  return { nodeId: account.hex, deviceId: d.dev.hex, ts, sig };
}

test('revoking a browser bars it when the account has a registration, and never creates a row for an unknown account (audit F2)', async () => {
  const env = webEnv();
  const account = edIdentity();
  const d = webDevice(account);
  // An account the worker holds nothing for: answered, but nothing is written.
  assert.equal((await send(env, '/unregister-web', revokeBody(account, d))).res.status, 200);
  assert.equal(env.TOKENS.map.size, 0, 'no row is created by a revocation');
  assert.equal(env.TOKENS.writes.length, 0);
  // An account that has a registration: the revocation is recorded and bars the credential.
  const other = webDevice(account, '🌐 Firefox');
  assert.equal((await send(env, '/register', webReg(account, other))).res.status, 200);
  assert.equal((await send(env, '/unregister-web', revokeBody(account, d))).res.status, 200);
  assert.equal((await send(env, '/register', webReg(account, d))).res.status, 401);
  // A phone-only account's record keeps its old shape exactly.
  const phone = identity();
  await register(env, phone, TOKEN_A);
  assert.deepEqual(Object.keys(await env.TOKENS.get(phone.nodeId, 'json')), ['tokens', 'seen']);
});

test('one source cannot create rows through /unregister-web: a flood of fresh keys writes nothing', async () => {
  const env = webEnv();
  const before = env.TOKENS.writes.length;
  const ip = '198.51.100.9';
  for (let i = 0; i < 25; i++) {
    const a = edIdentity(), d = webDevice(a);
    const res = await worker.fetch(post('/unregister-web', revokeBody(a, d), ip), env);
    assert.ok([200, 429].includes(res.status));
  }
  assert.equal(env.TOKENS.writes.length, before);
  assert.equal(env.TOKENS.map.size, 0);
});

test('revoking on an account whose daily change allowance is spent is refused with 503, not written', async () => {
  const env = webEnv();
  const account = edIdentity();
  assert.equal((await send(env, '/register', webReg(account, webDevice(account, '🌐 One')))).res.status, 200);
  env.REG_MAX_WRITES_PER_DAY = '1';   // the registration above used it
  const d = webDevice(account);
  const writes = env.TOKENS.writes.length;
  assert.equal((await send(env, '/unregister-web', revokeBody(account, d))).res.status, 503);
  assert.equal(env.TOKENS.writes.length, writes);
});

// ── second-pass hardening ───────────────────────────────────────────────────────────────────────

test('/notify answers identically for a registered node, an unregistered node and a failed delivery', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A, { platform: 'macos' });
  const stranger = identity();
  const apns = stubApns(500);
  try {
  const a = await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'YQ==' }), env);
  const b = await worker.fetch(post('/notify', { nodeId: stranger.nodeId, ciphertext: 'YQ==' }), env);
  assert.equal(a.status, b.status);
  assert.deepEqual(await a.json(), await b.json());
  } finally { apns.restore(); }
});

test('/notify and /call refuse a nodeId that is not a plain node id, and oversized blobs', async () => {
  const env = fakeEnv();
  const id = identity();
  for (const bad of [`owner:${id.nodeId}`, `voip:${id.nodeId}`, id.nodeId.toUpperCase(), 'abc', 42]) {
    assert.equal((await worker.fetch(post('/notify', { nodeId: bad, ciphertext: 'YQ==' }), env)).status, 400);
    assert.equal((await worker.fetch(post('/call', { nodeId: bad, ciphertext: 'YQ==' }), env)).status, 400);
  }
  const big = 'A'.repeat(100000);
  assert.equal((await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: big }), env)).status, 413);
  assert.equal((await worker.fetch(post('/call', { nodeId: id.nodeId, ciphertext: big }), env)).status, 413);
});

// ── registration safety: expiry, shape, rate, budget (audit M1) ──────────────────────────────────

const DAY = 86400;
const TTL_120D = 120 * DAY;
const dayNumber = () => Math.floor(Date.now() / 86400000);

test('every registration row expires on its own (120 days), including voip and owner rows', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_A, {}, '/register-voip');
  await register(env, id, TOKEN_A, {}, '/register-owner');
  assert.equal(env.TOKENS.writes.length, 3);
  for (const w of env.TOKENS.writes) assert.equal(w.opts.expirationTtl, TTL_120D, w.k);
});

test('a device in use renews: unchanged re-registers are free until the row is 30 days old, then one write refreshes the clock', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_A);
  assert.equal(env.TOKENS.writes.length, 1, 'a launch inside the window spends no write');
  // 29 days later: still fresh.
  let rec = await env.TOKENS.get(id.nodeId, 'json');
  rec.seen = dayNumber() - 29;
  env.TOKENS.map.set(id.nodeId, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  await register(env, id, TOKEN_A);
  assert.equal(env.TOKENS.writes.length, 1);
  // 31 days later: the very next launch refreshes the row and its expiry.
  rec.seen = dayNumber() - 31;
  env.TOKENS.map.set(id.nodeId, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  await register(env, id, TOKEN_A);
  assert.equal(env.TOKENS.writes.length, 2);
  const w = env.TOKENS.writes[1];
  assert.equal(w.opts.expirationTtl, TTL_120D);
  assert.equal(JSON.parse(w.v).seen, dayNumber());
  assert.equal(JSON.parse(w.v).tokens.length, 1, 'a refresh never drops a device');
  // Same for voip and owner rows.
  for (const path of ['/register-voip', '/register-owner']) {
    await register(env, id, TOKEN_A, {}, path);
    const key = path === '/register-voip' ? `voip:${id.nodeId}` : `owner:${id.nodeId}`;
    const before = env.TOKENS.writes.length;
    await register(env, id, TOKEN_A, {}, path);
    assert.equal(env.TOKENS.writes.length, before, `${path} unchanged is free`);
    const r = await env.TOKENS.get(key, 'json');
    r.seen = dayNumber() - 40;
    env.TOKENS.map.set(key, { value: JSON.stringify(r), opts: { expirationTtl: TTL_120D } });
    await register(env, id, TOKEN_A, {}, path);
    assert.equal(env.TOKENS.writes.length, before + 1, `${path} refreshes when stale`);
  }
});

test('/notify and token pruning keep the row\'s clock and never drop the live devices', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_B);
  const apns = stubApns((url) => (url.endsWith(TOKEN_A) ? 410 : 200));
  try { await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }), env); } finally { apns.restore(); }
  const last = env.TOKENS.writes.at(-1);
  assert.equal(last.opts.expirationTtl, TTL_120D);
  const rec = JSON.parse(last.v);
  assert.deepEqual(rec.tokens.map((t) => t.token), [TOKEN_B]);
  assert.equal(rec.seen, dayNumber());
});

test('the cron stamps an expiry on rows written before registrations expired, a few per run', async () => {
  const env = fakeEnv();
  const a = 'ab'.repeat(32), b = 'cd'.repeat(32), c = 'ef'.repeat(32);
  for (const k of [a, `voip:${b}`, `owner:${c}`]) env.TOKENS.map.set(k, { value: JSON.stringify({ tokens: [{ token: TOKEN_A }] }), opts: undefined });
  env.TOKENS.map.set('ledger:2026-01-01T00:00:00.000Z:aaaaaaaaaaaaaaaa', { value: '{}', opts: { expirationTtl: 90 * DAY } });
  assert.equal(await stampLegacyExpiry(env, 2), 2, 'bounded per run');
  assert.equal(await stampLegacyExpiry(env, 10), 1, 'then only what is left');
  assert.equal(await stampLegacyExpiry(env, 10), 0);
  for (const k of [a, `voip:${b}`, `owner:${c}`]) assert.equal(env.TOKENS.map.get(k).opts.expirationTtl, TTL_120D);
  assert.deepEqual(await env.TOKENS.get(a, 'json'), { tokens: [{ token: TOKEN_A }] }, 'the value is untouched');
  // scheduled() runs it too.
  env.TOKENS.map.set('ff'.repeat(32), { value: '{"tokens":[]}', opts: undefined });
  const pending = [];
  await worker.scheduled({}, env, { waitUntil: (p) => pending.push(p) });
  await Promise.all(pending);
  assert.equal(env.TOKENS.map.get('ff'.repeat(32)).opts.expirationTtl, TTL_120D);
});

test('registration shape: oversize body, bad JSON, unknown platform, wrong token format are refused before anything is written', async () => {
  const env = fakeEnv();
  const id = identity();
  const ts = now();
  const big = await worker.fetch(post('/register', 'x'.repeat(50000)), env);
  assert.equal(big.status, 413);
  assert.equal((await worker.fetch(post('/register', '{nope'), env)).status, 400);
  assert.equal((await worker.fetch(post('/register', '[]'), env)).status, 400);
  const cases = [
    { nodeId: id.nodeId, token: TOKEN_A, platform: 'plan9', ts, sig: id.sign(TOKEN_A, ts) },
    { nodeId: id.nodeId, token: 'aa'.repeat(4), ts, sig: id.sign('aa'.repeat(4), ts) },          // 8 hex: too short for a device token
    { nodeId: id.nodeId, token: 'AA'.repeat(32), ts, sig: id.sign('AA'.repeat(32), ts) },        // upper case
    { nodeId: id.nodeId, token: 'aa'.repeat(101), ts, sig: id.sign('aa'.repeat(101), ts) },      // too long
    { nodeId: id.nodeId, token: 'short_fcm', platform: 'android', ts, sig: id.sign('fcm-v1:short_fcm', ts) },
    { nodeId: id.nodeId, token: `${'A'.repeat(600)}`, platform: 'android', ts, sig: id.sign(`fcm-v1:${'A'.repeat(600)}`, ts) },
    { nodeId: id.nodeId.toUpperCase(), token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) },          // node id must be lower-case hex
    { nodeId: id.nodeId, token: { a: 1 }, ts, sig: 'x' },
  ];
  for (const body of cases) {
    for (const path of ['/register', '/register-voip', '/register-owner', '/unregister', '/unregister-voip']) {
      const res = await worker.fetch(post(path, body), env);
      assert.ok(res.status >= 400 && res.status < 500, `${path} ${JSON.stringify(body).slice(0, 60)} → ${res.status}`);
    }
  }
  assert.equal(env.TOKENS.map.size, 0);
});

test('registration routes are limited per source bucket, and the bucket is not the address', async () => {
  const env = fakeEnv();
  const limited = [];
  env.REG_LIMITER = { async limit({ key }) { limited.push(key); return { success: true }; } };
  const ip = '203.0.113.77';
  let last;
  for (let i = 0; i < 31; i++) {
    last = await worker.fetch(post('/register', { nodeId: identity().nodeId, token: TOKEN_A, ts: now(), sig: 'AA==' }, ip), env);
  }
  assert.equal(last.status, 429, 'the 31st request in a minute from one source is slowed');
  assert.equal(last.headers.get('retry-after'), '60');
  // Another source is untouched.
  const other = await worker.fetch(post('/register', { nodeId: identity().nodeId, token: TOKEN_A, ts: now(), sig: 'AA==' }, '203.0.113.78'), env);
  assert.equal(other.status, 401);
  // What the binding saw: a 32-hex bucket, never the address.
  assert.ok(limited.length >= 30);
  for (const k of limited) { assert.match(k, /^[0-9a-f]{32}$/); assert.ok(!k.includes('203.0.113')); }
  assert.equal(env.TOKENS.map.size, 0, 'nothing about the source is stored');
});

test('the Cloudflare rate-limit binding is a hard stop across isolates when it says no', async () => {
  const env = fakeEnv();
  env.REG_LIMITER = { async limit() { return { success: false }; } };
  const id = identity();
  const { res } = await register(env, id, TOKEN_A);
  assert.equal(res.status, 429);
  assert.equal(env.TOKENS.map.size, 0);
  // A limiter that errors must not take registration down: the in-memory limits already ran.
  env.REG_LIMITER = { async limit() { throw new Error('unavailable'); } };
  assert.equal((await register(env, id, TOKEN_A)).res.status, 200);
});

test('one node id cannot hammer registration from many sources (20 a minute)', async () => {
  const env = fakeEnv();
  const id = identity();
  let status;
  for (let i = 0; i < 21; i++) status = (await register(env, id, TOKEN_A)).res.status;
  assert.equal(status, 429);
});

test('a hard daily ceiling on new keys fails safe: more new keys are refused, existing devices keep working', async () => {
  const env = fakeEnv();
  env.REG_MAX_NEW_PER_DAY = '3';
  const kept = identity();
  assert.equal((await register(env, kept, TOKEN_A)).res.status, 200);
  for (let i = 0; i < 2; i++) assert.equal((await register(env, identity(), TOKEN_A)).res.status, 200);
  const refused = await register(env, identity(), TOKEN_A);
  assert.equal(refused.res.status, 503);
  assert.ok(refused.res.headers.get('retry-after'));
  assert.equal([...env.TOKENS.map.keys()].length, 3, 'no fourth key was created');
  // An existing identity can still add a device (a change, not a new key)…
  assert.equal((await register(env, kept, TOKEN_B)).res.status, 200);
  // …and an unchanged launch needs no write at all.
  assert.equal((await register(env, kept, TOKEN_B)).res.status, 200);
  // voip/owner rows are new keys too.
  assert.equal((await register(env, identity(), TOKEN_A, {}, '/register-voip')).res.status, 503);
  assert.equal((await register(env, identity(), TOKEN_A, {}, '/register-owner')).res.status, 503);
});

test('renewals have their own reserve: exhausting new keys and changes never stops them (audit F3)', async () => {
  const env = fakeEnv();
  env.REG_MAX_WRITES_PER_DAY = '3';
  env.REG_MAX_NEW_PER_SOURCE = '100'; env.REG_MAX_WRITES_PER_SOURCE = '100'; env.REG_MAX_WRITES_PER_NODE = '100';
  const kept = identity();
  await register(env, kept, TOKEN_A);
  const rec = await env.TOKENS.get(kept.nodeId, 'json');
  rec.seen = dayNumber() - 60;
  env.TOKENS.map.set(kept.nodeId, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  // Spend the rest of the day's new/changed allowance.
  await register(env, identity(), TOKEN_A);
  await register(env, identity(), TOKEN_A);
  assert.equal((await register(env, identity(), TOKEN_A)).res.status, 503, 'the allowance for new keys is spent');
  const before = env.TOKENS.writes.length;
  const { res, body } = await register(env, kept, TOKEN_A);
  assert.equal(res.status, 200);
  assert.equal(body.devices, 1);
  assert.equal(env.TOKENS.writes.length, before + 1, 'the renewal still wrote: its reserve is separate');
  assert.equal((await env.TOKENS.get(kept.nodeId, 'json')).seen, dayNumber());
});

test('when the renewal reserve itself runs out, a renewal is skipped quietly and the device keeps working', async () => {
  const env = fakeEnv();
  env.REG_MAX_RENEWALS_PER_DAY = '1';
  const ids = [identity(), identity()];
  for (const id of ids) {
    await register(env, id, TOKEN_A);
    const rec = await env.TOKENS.get(id.nodeId, 'json');
    rec.seen = dayNumber() - 60;
    env.TOKENS.map.set(id.nodeId, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  }
  const w0 = env.TOKENS.writes.length;
  assert.equal((await register(env, ids[0], TOKEN_A)).res.status, 200);
  const second = await register(env, ids[1], TOKEN_A);
  assert.equal(second.res.status, 200);
  assert.equal(second.body.devices, 1);
  assert.equal(env.TOKENS.writes.length, w0 + 1, 'only one renewal fit; the other was skipped, not failed');
});

test('one source cannot use up the day: its slice of new keys is small, other sources are unaffected (audit F3)', async () => {
  const env = fakeEnv();
  env.REG_MAX_NEW_PER_SOURCE = '3';
  const attacker = '198.51.100.20';
  const results = [];
  for (let i = 0; i < 8; i++) {
    const id = identity(), ts = now();
    results.push((await worker.fetch(post('/register', { nodeId: id.nodeId, token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) }, attacker), env)).status);
  }
  assert.deepEqual(results, [200, 200, 200, 503, 503, 503, 503, 503]);
  assert.equal(env.TOKENS.map.size, 3);
  // A different source still registers; the service-wide allowance was not exhausted.
  const id = identity(), ts = now();
  const ok = await worker.fetch(post('/register', { nodeId: id.nodeId, token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) }, '198.51.100.21'), env);
  assert.equal(ok.status, 200);
});

test('an IPv6 host is ONE source however many addresses it has: the /64 is the bucket (audit L1)', async () => {
  const env = fakeEnv();
  env.REG_MAX_NEW_PER_SOURCE = '3';
  const results = [];
  for (let i = 0; i < 8; i++) {
    const id = identity(), ts = now();
    // Eight different addresses inside the same /64.
    results.push((await worker.fetch(post('/register', { nodeId: id.nodeId, token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) }, `2001:db8:1:2:${i}:abcd::${i + 1}`), env)).status);
  }
  assert.deepEqual(results, [200, 200, 200, 503, 503, 503, 503, 503]);
  assert.equal(env.TOKENS.map.size, 3);
});

test('many /64s inside one /48 share a wider cap, and a different /48 is untouched (audit L1)', async () => {
  const env = fakeEnv();
  env.REG_MAX_NEW_PER_SOURCE = '3'; env.REG_MAX_NEW_PER_NET = '5';
  const results = [];
  for (let i = 0; i < 8; i++) {
    const id = identity(), ts = now();
    results.push((await worker.fetch(post('/register', { nodeId: id.nodeId, token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) }, `2001:db8:7:${i}::1`), env)).status);
  }
  assert.deepEqual(results, [200, 200, 200, 200, 200, 503, 503, 503], 'one /48 may take its larger slice and no more');
  const id = identity(), ts = now();
  assert.equal((await worker.fetch(post('/register', { nodeId: id.nodeId, token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) }, '2001:db8:8::1'), env)).status, 200);
});

test('sourceKeys: IPv4 as is, IPv6 by /64 (and /48), IPv4-mapped IPv6 as the IPv4 it carries', () => {
  assert.deepEqual(sourceKeys('203.0.113.7'), { src: 'v4|203.0.113.7', net: null });
  const a = sourceKeys('2001:db8:1:2:3:4:5:6');
  assert.deepEqual(a, { src: 'v6|2001:db8:1:2', net: 'v6|2001:db8:1' });
  assert.deepEqual(sourceKeys('2001:0DB8:1:2::ffff'), a);
  assert.deepEqual(sourceKeys('[2001:db8:1:2::1]'), a);
  assert.deepEqual(sourceKeys('2001:db8:1:2::1%eth0'), a);
  assert.notDeepEqual(sourceKeys('2001:db8:1:3::1'), a);
  assert.deepEqual(sourceKeys('::ffff:203.0.113.7'), { src: 'v4|203.0.113.7', net: null });
  assert.deepEqual(sourceKeys('::ffff:cb00:7107'), { src: 'v4|203.0.113.7', net: null });
  assert.deepEqual(sourceKeys('::1'), { src: 'v6|0:0:0:0', net: 'v6|0:0:0' });
  assert.equal(sourceKeys(null).src, 'v4|unknown');
  assert.equal(sourceKeys('2001:db8::1::2').src, 'v4|2001:db8::1::2', 'garbage is one verbatim source, never a crash');
});

test('a shared IPv4 address (carrier-grade NAT, an office) keeps a slice big enough for ordinary installs (audit L1)', async () => {
  const env = fakeEnv();
  const results = [];
  for (let i = 0; i < 22; i++) {
    const id = identity(), ts = now();
    results.push((await worker.fetch(post('/register', { nodeId: id.nodeId, token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) }, '100.64.9.9'), env)).status);
  }
  assert.equal(results.filter((s) => s === 200).length, 20, 'twenty new installs a day from one shared address');
  assert.deepEqual(results.slice(20), [503, 503]);
  assert.ok(20 * 10 <= 200, 'and ten such sources are what it takes to use the default day, not one');
});

test('the source tags are salted with a Worker secret, so they cannot be reversed by trying every address (audit L1)', async () => {
  const keys = async (salt) => {
    const env = fakeEnv();
    if (salt) env.SOURCE_SALT = salt;
    const seen = [];
    env.REG_LIMITER = { async limit({ key }) { seen.push(key); return { success: true }; } };
    await worker.fetch(post('/register', { nodeId: identity().nodeId, token: TOKEN_A, ts: now(), sig: 'AA==' }, '203.0.113.77'), env);
    return seen[0];
  };
  const [none, a, b, a2] = [await keys(null), await keys('secret-a'), await keys('secret-b'), await keys('secret-a')];
  assert.match(a, /^[0-9a-f]{32}$/);
  assert.equal(a, a2, 'stable within a day for one secret');
  assert.notEqual(a, b);
  assert.notEqual(a, none);
});

test('without SOURCE_SALT the salt is a random per-isolate secret, never a constant, and nothing is logged (audit C4)', async () => {
  // What the key was when the salt was a public constant: anyone could recompute it for any address.
  const constantKey = async (src) => {
    const key = await crypto.subtle.importKey('raw', new TextEncoder().encode('haven-push-no-secret'), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
    const day = new Date().toISOString().slice(0, 10);
    const salt = new Uint8Array(await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(`haven-push|${day}`)));
    const hex = [...salt].map((b) => b.toString(16).padStart(2, '0')).join('');
    const d = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(`${hex}|${src}`)));
    return [...d.slice(0, 16)].map((b) => b.toString(16).padStart(2, '0')).join('');
  };
  const logged = [];
  const saved = { log: console.log, warn: console.warn, error: console.error, info: console.info, debug: console.debug };
  for (const k of Object.keys(saved)) console[k] = (...a) => logged.push([k, ...a]);
  const seen = [];
  try {
    for (let i = 0; i < 2; i++) {
      const env = fakeEnv();
      env.REG_LIMITER = { async limit({ key }) { seen.push(key); return { success: true }; } };
      await worker.fetch(post('/register', { nodeId: identity().nodeId, token: TOKEN_A, ts: now(), sig: 'AA==' }, '203.0.113.77'), env);
    }
  } finally { Object.assign(console, saved); }
  assert.match(seen[0], /^[0-9a-f]{32}$/);
  assert.equal(seen[0], seen[1], 'stable inside one isolate for one day');
  assert.notEqual(seen[0], await constantKey('v4|203.0.113.77'), 'not what the old public constant gave');
  assert.deepEqual(logged, [], 'nothing about the salt (or anything else) is logged');
  const src = readFileSync(new URL('./worker.js', import.meta.url), 'utf8');
  assert.ok(!src.includes('haven-push-no-secret'), 'no constant salt left in the worker');
});

test('one node id cannot burn the change allowance by rotating tokens (per-node cap)', async () => {
  const env = fakeEnv();
  env.REG_MAX_WRITES_PER_NODE = '3';
  const id = identity();
  const results = [];
  for (let i = 0; i < 6; i++) results.push((await register(env, id, i % 2 ? TOKEN_A : TOKEN_B, { sandbox: i > 2 })).res.status);
  assert.deepEqual(results, [200, 200, 200, 503, 503, 503]);
});

test('the cron stamping legacy rows draws on its own allowance, not the renewals\' (audit F3)', async () => {
  const env = fakeEnv();
  env.REG_MAX_RENEWALS_PER_DAY = '2';
  env.REG_MAX_LEGACY_PER_DAY = '2';
  for (const k of ['aa', 'bb', 'cc', 'dd'].map((h) => h.repeat(32))) env.TOKENS.map.set(k, { value: JSON.stringify({ tokens: [{ token: TOKEN_A }] }), opts: undefined });
  assert.equal(await stampLegacyExpiry(env, 10), 2, 'its own allowance ends the run');
  // The renewal reserve is untouched: two renewals still go through.
  const ids = [identity(), identity()];
  for (const id of ids) {
    await register(env, id, TOKEN_A);
    const rec = await env.TOKENS.get(id.nodeId, 'json');
    rec.seen = dayNumber() - 60;
    env.TOKENS.map.set(id.nodeId, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  }
  const w0 = env.TOKENS.writes.length;
  for (const id of ids) assert.equal((await register(env, id, TOKEN_A)).res.status, 200);
  assert.equal(env.TOKENS.writes.length, w0 + 2);
});

test('budgetStep: separate allowances, per-source and per-node slices, and a fresh start on a new UTC day', () => {
  const limits = { fresh: 2, writes: 4, renew: 2, legacy: 1, srcNew: 1, srcWrites: 2, nodeWrites: 2 };
  let st = null, r;
  r = budgetStep(st, 'new', limits, 100, { src: 'aaaaaaaa', node: 'n1n1n1n1' }); assert.ok(r.ok); st = r.state;
  r = budgetStep(st, 'new', limits, 100, { src: 'aaaaaaaa', node: 'n2n2n2n2' }); assert.ok(!r.ok, 'a source gets only its slice of new keys'); st = r.state;
  r = budgetStep(st, 'new', limits, 100, { src: 'bbbbbbbb', node: 'n3n3n3n3' }); assert.ok(r.ok); st = r.state;
  r = budgetStep(st, 'new', limits, 100, { src: 'cccccccc' }); assert.ok(!r.ok, 'new-key ceiling'); st = r.state;
  r = budgetStep(st, 'change', limits, 100, { src: 'aaaaaaaa', node: 'n1n1n1n1' }); assert.ok(r.ok); st = r.state;
  r = budgetStep(st, 'change', limits, 100, { src: 'aaaaaaaa', node: 'n1n1n1n1' }); assert.ok(!r.ok, 'a source slice of writes'); st = r.state;
  r = budgetStep(st, 'change', limits, 100, { src: 'dddddddd', node: 'n3n3n3n3' }); assert.ok(r.ok); st = r.state;
  r = budgetStep(st, 'change', limits, 100, { src: 'eeeeeeee', node: 'n3n3n3n3' }); assert.ok(!r.ok, 'a node slice of writes'); st = r.state;
  r = budgetStep(st, 'change', limits, 100, {}); assert.ok(!r.ok, 'write ceiling (4 used)'); st = r.state;
  // Renewals and legacy stamping are untouched by all of that.
  for (const kind of ['renew', 'refresh']) { r = budgetStep(st, kind, limits, 100); assert.ok(r.ok, kind); st = r.state; }
  r = budgetStep(st, 'renew', limits, 100); assert.ok(!r.ok, 'renewal reserve ceiling'); st = r.state;
  r = budgetStep(st, 'legacy', limits, 100); assert.ok(r.ok); st = r.state;
  r = budgetStep(st, 'legacy', limits, 100); assert.ok(!r.ok, 'legacy allowance ceiling'); st = r.state;
  r = budgetStep(st, 'new', limits, 101, { src: 'aaaaaaaa', node: 'n1n1n1n1' }); assert.ok(r.ok, 'next day');
  r = budgetStep(null, 'new', { fresh: 9, writes: 9, netNew: 1 }, 7, { net: 'nnnnnnnn' }); assert.ok(r.ok);
  r = budgetStep(r.state, 'new', { fresh: 9, writes: 9, netNew: 1 }, 7, { net: 'nnnnnnnn' }); assert.ok(!r.ok, 'a /48 gets only its slice of new keys');
  r = budgetStep(null, 'new', limits, 101, { src: 'aaaaaaaa', node: 'n1n1n1n1' });
  assert.deepEqual(r.state, { day: 101, fresh: 1, writes: 1, renew: 0, legacy: 0, src: { aaaaaaaa: { n: 1, w: 1 } }, net: {}, node: { n1n1n1n1: 1 } });
});

function fakeBudgetNamespace({ broken = false } = {}) {
  const storage = new Map();
  const obj = new RegistrationBudget({ storage: { async get(k) { return storage.get(k); }, async put(k, v) { storage.set(k, v); } } });
  return {
    storage,
    idFromName: (n) => n,
    get: () => ({
      async fetch(url, init) {
        if (broken) throw new Error('durable object unreachable');
        return obj.fetch(new Request(url, init));
      },
    }),
  };
}

test('the Durable Object budget holds only counters, and an unreachable one fails closed', async () => {
  const env = fakeEnv();
  env.REG_BUDGET = fakeBudgetNamespace();
  env.REG_MAX_NEW_PER_DAY = '2';
  const a = identity(), b = identity();
  assert.equal((await register(env, a, TOKEN_A)).res.status, 200);
  assert.equal((await register(env, b, TOKEN_A)).res.status, 200);
  assert.equal((await register(env, identity(), TOKEN_A)).res.status, 503);
  const stored = JSON.stringify([...env.REG_BUDGET.storage.entries()]);
  assert.ok(!stored.includes(a.nodeId) && !stored.includes(TOKEN_A), 'no node id or token in the budget');
  assert.deepEqual(Object.keys(env.REG_BUDGET.storage.get('budget')).sort(), ['day', 'fresh', 'legacy', 'net', 'node', 'renew', 'src', 'writes']);
  for (const tag of [...Object.keys(env.REG_BUDGET.storage.get('budget').src), ...Object.keys(env.REG_BUDGET.storage.get('budget').node)]) assert.match(tag, /^[0-9a-f]{8}$/, 'only 32-bit slices of ephemeral hashes');
  assert.ok(!stored.includes('10.0.'), 'no address in the budget');

  const down = fakeEnv();
  down.REG_BUDGET = fakeBudgetNamespace({ broken: true });
  const r = await register(down, identity(), TOKEN_A);
  assert.equal(r.res.status, 503, 'budget unreachable → no new key');
  assert.equal(down.TOKENS.map.size, 0);
});

test('a browser registration is renewed at most weekly, and a new browser counts against the budget', async () => {
  const env = webEnv();
  env.REG_MAX_NEW_PER_DAY = '1';
  const account = edIdentity();
  const device = webDevice(account);
  assert.equal((await send(env, '/register', webReg(account, device))).res.status, 200);
  const writes = env.TOKENS.writes.length;
  assert.equal((await send(env, '/register', webReg(account, device))).res.status, 200);
  assert.equal(env.TOKENS.writes.length, writes, 'a visit inside the week costs nothing');
  assert.equal(env.TOKENS.writes[0].opts.expirationTtl, 30 * DAY, 'a browser-only row lives as long as a browser registration (audit F11)');
  const other = edIdentity();
  assert.equal((await send(env, '/register', webReg(other, webDevice(other)))).res.status, 503);
});

// ── real unregister (audit M2) ───────────────────────────────────────────────────────────────────

async function unregister(env, id, token, { voip = false, ts = now(), as = id, material } = {}) {
  const m = material ?? `${voip ? 'unregister-voip-v1' : 'unregister-v1'}:${token}`;
  const res = await worker.fetch(post(voip ? '/unregister-voip' : '/unregister', {
    nodeId: id.nodeId, token, ts, sig: as.sign(m, ts),
  }), env);
  return { res, body: await res.json() };
}

test('/unregister removes exactly the signed token and keeps the account\'s other devices', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_B, { platform: 'macos' });
  const { res, body } = await unregister(env, id, TOKEN_A);
  assert.equal(res.status, 200);
  assert.deepEqual(body, { ok: true });
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  assert.deepEqual(rec.tokens.map((t) => t.token), [TOKEN_B]);
  assert.equal(env.TOKENS.writes.at(-1).opts.expirationTtl, TTL_120D);
  // /notify now reaches only the remaining device.
  const apns = stubApns(200);
  try { await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }), env); } finally { apns.restore(); }
  assert.deepEqual(apns.calls.map((c) => c.url.split('/').pop()), [TOKEN_B]);
});

test('/unregister deletes the row when the last token goes, and the storage-owner row with it', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_A, {}, '/register-owner');
  assert.equal((await unregister(env, id, TOKEN_A)).res.status, 200);
  assert.equal(await env.TOKENS.get(id.nodeId), null);
  assert.equal(await env.TOKENS.get(`owner:${id.nodeId}`), null);
});

test('/unregister keeps the list of revoked browsers when the last token goes', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  rec.revokedWeb = ['ab'.repeat(32)];
  env.TOKENS.map.set(id.nodeId, { value: JSON.stringify(rec), opts: undefined });
  await unregister(env, id, TOKEN_A);
  assert.deepEqual((await env.TOKENS.get(id.nodeId, 'json')).revokedWeb, ['ab'.repeat(32)]);
});

test('/unregister handles an Android FCM token', async () => {
  const env = fakeEnv();
  const id = identity();
  await registerAndroid(env, id);
  await register(env, id, TOKEN_A);
  assert.equal((await unregister(env, id, FCM_TOKEN)).res.status, 200);
  assert.deepEqual((await env.TOKENS.get(id.nodeId, 'json')).tokens.map((t) => t.token), [TOKEN_A]);
});

test('/unregister-voip removes a PushKit token and leaves the regular token alone', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_A, {}, '/register-voip');
  await register(env, id, TOKEN_B, {}, '/register-voip');
  assert.equal((await unregister(env, id, TOKEN_A, { voip: true })).res.status, 200);
  assert.deepEqual((await env.TOKENS.get(`voip:${id.nodeId}`, 'json')).tokens.map((t) => t.token), [TOKEN_B]);
  assert.equal((await unregister(env, id, TOKEN_B, { voip: true })).res.status, 200);
  assert.equal(await env.TOKENS.get(`voip:${id.nodeId}`), null);
  assert.equal((await env.TOKENS.get(id.nodeId, 'json')).tokens.length, 1);
});

test('unregister needs the identity key, and no other signature can be replayed as one', async () => {
  const env = fakeEnv();
  const id = identity();
  const stranger = identity();
  await register(env, id, TOKEN_A);
  await register(env, id, TOKEN_A, {}, '/register-voip');
  // someone else's key
  assert.equal((await unregister(env, id, TOKEN_A, { as: stranger })).res.status, 401);
  // the registration's own signature, replayed as an unregister
  const ts = now();
  const replay = await worker.fetch(post('/unregister', { nodeId: id.nodeId, token: TOKEN_A, ts, sig: id.sign(TOKEN_A, ts) }), env);
  assert.equal(replay.status, 401);
  // a /unregister signature is not a /unregister-voip one, and vice versa
  assert.equal((await unregister(env, id, TOKEN_A, { voip: true, material: `unregister-v1:${TOKEN_A}` })).res.status, 401);
  assert.equal((await unregister(env, id, TOKEN_A, { material: `unregister-voip-v1:${TOKEN_A}` })).res.status, 401);
  // stale
  assert.equal((await unregister(env, id, TOKEN_A, { ts: now() - 301 })).res.status, 401);
  assert.equal((await env.TOKENS.get(id.nodeId, 'json')).tokens.length, 1);
  assert.equal((await env.TOKENS.get(`voip:${id.nodeId}`, 'json')).tokens.length, 1);
});

test('unregister is idempotent and answers the same for a token that was never registered (no oracle, no write)', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  const before = env.TOKENS.writes.length;
  const known = await unregister(env, id, TOKEN_A);
  const again = await unregister(env, id, TOKEN_A);
  const never = await unregister(env, identity(), TOKEN_B);
  assert.deepEqual([known.body, again.body, never.body], [{ ok: true }, { ok: true }, { ok: true }]);
  assert.equal(env.TOKENS.writes.length, before, 'removing a token writes nothing and an absent one changes nothing');
});

test('after unregister a push no longer reaches the token, and registering again works', async () => {
  const env = fakeEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  await unregister(env, id, TOKEN_A);
  const apns = stubApns(200);
  try { await worker.fetch(post('/notify', { nodeId: id.nodeId, ciphertext: 'AAAA' }), env); } finally { apns.restore(); }
  assert.equal(apns.calls.length, 0);
  assert.equal((await register(env, id, TOKEN_A)).res.status, 200);
  assert.equal((await env.TOKENS.get(id.nodeId, 'json')).tokens.length, 1);
});

// ── the ledger keeps nothing derived from the signature (audit L6) ───────────────────────────────

test('/flag keeps no hash or fragment of the signature — the row key is made from the row itself', async () => {
  const { createHash } = await import('node:crypto');
  resetFlagBudgets();
  const env = fakeEnv();
  const reporter = identity();
  const subject = identity().nodeId;
  const body = signedFlag(reporter, subject, 'harassment');
  await worker.fetch(post('/flag', body), env);
  const [key, { value }] = [...env.TOKENS.map.entries()].find(([k]) => k.startsWith('ledger:'));
  const sigBytes = Buffer.from(body.sig, 'base64');
  const sigTag = createHash('sha256').update(sigBytes).digest('hex').slice(0, 16);
  assert.ok(!key.includes(sigTag), 'the old 8-byte signature tag is gone');
  assert.ok(!key.includes(sigBytes.toString('hex').slice(0, 12)) && !value.includes(body.sig));
  const rowTag = createHash('sha256').update(`${subject}:report:harassment`).digest('hex').slice(0, 16);
  assert.ok(key.endsWith(`:${rowTag}`), 'tag = SHA-256(subject:action:category), all of which the row already holds');
  // A second signature over the same report (same second) is the same row: Ed25519 is deterministic
  // here, but even a re-signed copy cannot add a row.
  await worker.fetch(post('/flag', signedFlag(reporter, subject, 'harassment')), env);
  assert.equal([...env.TOKENS.map.keys()].filter((k) => k.startsWith('ledger:')).length, 1);
  resetFlagBudgets();
});


test('a browser turning notifications off removes only its own endpoint, with its own key, and may register again', async () => {
  const env = webEnv();
  const account = edIdentity();
  const d = webDevice(account), other = webDevice(account);
  const next = 'https://updates.push.services.mozilla.com/wpush/v2/other';
  await send(env, '/register', webReg(account, d));
  await send(env, '/register', webReg(account, other, { token: next }));
  const off = (dev, endpoint = ENDPOINT, over = {}) => {
    const ts = now();
    return {
      nodeId: account.hex, deviceId: dev.dev.hex, token: endpoint, ts,
      sig: dev.dev.signRaw(Buffer.from(`haven-push-register-v1:${dev.dev.hex}:webpush-off-v1:${endpoint}:${ts}`)).toString('base64'),
      cred: dev.cred, credSig: dev.credSig, ...over,
    };
  };
  // Not another browser's key, not a registration signature replayed as an "off", not another endpoint.
  assert.equal((await send(env, '/unregister-web', off(d, ENDPOINT, { sig: other.sign(ENDPOINT, now()) }))).res.status, 401);
  assert.equal((await send(env, '/unregister-web', off(d, ENDPOINT, { sig: d.sign(ENDPOINT, now()) }))).res.status, 401, 'a registration signature is not an off');
  assert.equal((await send(env, '/unregister-web', off(other, ENDPOINT))).res.status, 200, 'another browser\'s valid request about this endpoint finds nothing of its own');
  assert.equal((await send(env, '/unregister-web', off(d, ENDPOINT, { token: 'https://evil.example/x' }))).res.status, 400);
  assert.equal((await send(env, '/unregister-web', off(d, ENDPOINT, { credSig: other.credSig }))).res.status, 401);
  assert.equal((await env.TOKENS.get(account.hex, 'json')).tokens.length, 2, 'nothing was removed by a refused request');
  // The browser's own request removes its endpoint and leaves the other browser's.
  const a = await send(env, '/unregister-web', off(d));
  assert.deepEqual([a.res.status, a.body], [200, { ok: true }]);
  assert.deepEqual((await env.TOKENS.get(account.hex, 'json')).tokens.map((t) => t.token), [next]);
  // Idempotent and the same answer whether or not the row existed.
  const b = await send(env, '/unregister-web', off(d));
  assert.deepEqual([b.res.status, b.body], [200, { ok: true }]);
  // Not a revocation: the same browser can register again.
  assert.equal((await send(env, '/register', webReg(account, d))).res.status, 200);
  assert.equal((await env.TOKENS.get(account.hex, 'json')).tokens.length, 2);
  // The last endpoint going leaves no row behind.
  await send(env, '/unregister-web', off(d)); await send(env, '/unregister-web', off(other, next));
  assert.equal(await env.TOKENS.get(account.hex, 'json'), null);
});

test('a browser "off" request built by the Rust core (shared vector) verifies in the worker', async () => {
  const { readFileSync } = await import('node:fs');
  const reg = JSON.parse(readFileSync(new URL('./webpush-vector.json', import.meta.url), 'utf8'));
  const off = JSON.parse(readFileSync(new URL('./webpush-off-vector.json', import.meta.url), 'utf8'));
  const realNow = Date.now;
  Date.now = () => off.ts * 1000 + 10_000;
  try {
    const env = webEnv();
    assert.equal((await send(env, '/register', reg)).res.status, 200);
    assert.equal((await env.TOKENS.get(reg.nodeId, 'json')).tokens.length, 1);
    const bad = await send(env, '/unregister-web', { ...off, sig: reg.sig });
    assert.equal(bad.res.status, 401, 'the registration signature is not an off');
    const ok = await send(env, '/unregister-web', off);
    assert.equal(ok.res.status, 200, JSON.stringify(ok.body));
    assert.equal(await env.TOKENS.get(reg.nodeId, 'json'), null);
  } finally { Date.now = realNow; }
});

// ── wave 6: F4 (node bucket after the signature), F7 (replay), F11 (browser row TTL), F12 (legacy stamp) ──

test('junk requests naming a node cannot burn that node\'s rate bucket (audit F4)', async () => {
  const env = fakeEnv();
  const victim = identity();
  // 25 unsigned/forged requests naming the victim, from different sources.
  for (let i = 0; i < 25; i++) {
    const res = await worker.fetch(post('/register', { nodeId: victim.nodeId, token: TOKEN_A, ts: now(), sig: 'AA==' }), env);
    assert.equal(res.status, 401);
  }
  // The victim's real, signed request is not slowed.
  assert.equal((await register(env, victim, TOKEN_A)).res.status, 200);
  assert.equal((await unregister(env, victim, TOKEN_A)).res.status, 200);
  // The same holds for the other routes that check a signature.
  for (const path of ['/unregister', '/unregister-voip', '/register-voip', '/register-owner']) {
    for (let i = 0; i < 25; i++) await worker.fetch(post(path, { nodeId: victim.nodeId, token: TOKEN_A, ts: now(), sig: 'AA==' }), env);
  }
  assert.equal((await register(env, victim, TOKEN_B)).res.status, 200);
  // A node's OWN valid requests are still bounded (20 a minute) once the signature has verified.
  let last;
  for (let i = 0; i < 25; i++) last = (await register(env, victim, TOKEN_B)).res.status;
  assert.equal(last, 429);
});

async function signedUnregister(env, id, token, ts, { voip = false } = {}) {
  const body = { nodeId: id.nodeId, token, ts, sig: id.sign(`${voip ? 'unregister-voip-v1' : 'unregister-v1'}:${token}`, ts) };
  return { body, send: async () => (await worker.fetch(post(voip ? '/unregister-voip' : '/unregister', body), env)).json() };
}
async function registerAt(env, id, token, ts, path = '/register') {
  const res = await worker.fetch(post(path, { nodeId: id.nodeId, token, ts, sig: id.sign(token, ts) }), env);
  return res.status;
}

test('a captured unregister cannot remove a token that registered again afterwards (audit F7)', async () => {
  const env = fakeEnv();
  const id = identity();
  const t0 = now() - 20;
  assert.equal(await registerAt(env, id, TOKEN_A, t0), 200);
  const captured = await signedUnregister(env, id, TOKEN_A, t0 + 5);
  await captured.send();
  assert.equal((await env.TOKENS.get(id.nodeId, 'json')), null, 'the genuine removal applied');
  // The user turns notifications back on: the device files the token again, later.
  assert.equal(await registerAt(env, id, TOKEN_A, t0 + 10), 200);
  // An attacker replays the captured removal inside its 5-minute window.
  await captured.send();
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  assert.deepEqual(rec.tokens.map((t) => t.token), [TOKEN_A], 'the newer registration survives the replay');
  // A fresh removal (signed after the registration) still works.
  await (await signedUnregister(env, id, TOKEN_A, t0 + 15)).send();
  assert.equal(await env.TOKENS.get(id.nodeId, 'json'), null);
});

test('the same replay protection covers PushKit tokens and the storage-owner row', async () => {
  const env = fakeEnv();
  const id = identity();
  const t0 = now() - 20;
  assert.equal(await registerAt(env, id, TOKEN_A, t0, '/register-voip'), 200);
  assert.equal(await registerAt(env, id, TOKEN_A, t0 + 20, '/register-owner'), 200);
  const voip = await signedUnregister(env, id, TOKEN_A, t0 + 5, { voip: true });
  await voip.send();
  assert.equal(await env.TOKENS.get(`voip:${id.nodeId}`, 'json'), null);
  assert.equal(await registerAt(env, id, TOKEN_A, t0 + 10, '/register-voip'), 200);
  await voip.send();
  assert.deepEqual((await env.TOKENS.get(`voip:${id.nodeId}`, 'json')).tokens.map((t) => t.token), [TOKEN_A]);
  // Owner row (filed at t0+20): a removal signed before that does not delete it either.
  assert.equal(await registerAt(env, id, TOKEN_A, t0), 200);
  await (await signedUnregister(env, id, TOKEN_A, t0 + 2)).send();
  assert.ok(await env.TOKENS.get(`owner:${id.nodeId}`, 'json'), 'a stale removal leaves the owner row');
});

test('a renewal of a held token keeps its filing time, so an unchanged launch stays free and replay protection holds', async () => {
  const env = fakeEnv();
  const id = identity();
  const t0 = now() - 30;
  await registerAt(env, id, TOKEN_A, t0);
  const w = env.TOKENS.writes.length;
  await registerAt(env, id, TOKEN_A, now());
  assert.equal(env.TOKENS.writes.length, w, 'no write for an unchanged registration');
  assert.equal((await env.TOKENS.get(id.nodeId, 'json')).tokens[0].rts, t0);
});

test('removalApplies: replay-safe inside the grace period, tolerant of a clock that stepped back after it (audit L4)', () => {
  const entry = { rts: 1000, rseen: 995 };
  assert.ok(removalApplies(entry, 1000, 1010), 'signed no earlier than filed');
  assert.ok(!removalApplies(entry, 990, 1010), 'signed before it was filed, just received: a replay');
  assert.ok(!removalApplies(entry, 990, 995 + 700), 'still inside the grace period');
  assert.ok(removalApplies(entry, 990, 995 + 701), 'past it, a removal signed "earlier" is a clock that stepped back, not a replay');
  assert.ok(removalApplies({}, 5, 10), 'no stamp: bounded by the signature window only');
  assert.ok(!removalApplies({ rts: 1000 }, 990, 1100), 'a stamp without a receive time uses the filing time');
  assert.ok(removalApplies({ rts: 1000 }, 990, 1701), 'and the same grace period');
});

test('a device whose clock ran fast can still turn notifications off once the grace period has passed (audit L4)', async () => {
  const env = fakeEnv();
  const id = identity();
  // Filed by a clock 4 minutes fast (inside the 5-minute window).
  assert.equal(await registerAt(env, id, TOKEN_A, now() + 240), 200);
  // The clock is corrected and the user switches notifications off straight away: signed "earlier"
  // than the stored stamp, inside the grace period. Answered 200, row kept (indistinguishable from a replay).
  assert.equal((await unregister(env, id, TOKEN_A, { ts: now() })).res.status, 200);
  assert.deepEqual((await env.TOKENS.get(id.nodeId, 'json')).tokens.map((t) => t.token), [TOKEN_A]);
  // Later (the registration was received 20 minutes ago) the same request removes it.
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  rec.tokens[0].rseen -= 20 * 60;
  env.TOKENS.map.set(id.nodeId, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  assert.equal((await unregister(env, id, TOKEN_A, { ts: now() })).res.status, 200);
  assert.equal(await env.TOKENS.get(id.nodeId, 'json'), null, 'the removal is no longer ignored until the row expires');
});

test('the same tolerance covers PushKit tokens and the storage-owner row (audit L4)', async () => {
  const env = fakeEnv();
  const id = identity();
  assert.equal(await registerAt(env, id, TOKEN_A, now() + 240, '/register-voip'), 200);
  assert.equal(await registerAt(env, id, TOKEN_A, now() + 240, '/register-owner'), 200);
  await unregister(env, id, TOKEN_A, { voip: true, ts: now() });
  assert.ok(await env.TOKENS.get(`voip:${id.nodeId}`, 'json'), 'inside the grace period nothing is removed');
  for (const key of [`voip:${id.nodeId}`, `owner:${id.nodeId}`]) {
    const rec = await env.TOKENS.get(key, 'json');
    if (rec.tokens) rec.tokens[0].rseen -= 1200; else rec.rseen -= 1200;
    env.TOKENS.map.set(key, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  }
  await unregister(env, id, TOKEN_A, { voip: true, ts: now() });
  await unregister(env, id, TOKEN_A, { ts: now() });
  assert.equal(await env.TOKENS.get(`voip:${id.nodeId}`, 'json'), null);
  assert.equal(await env.TOKENS.get(`owner:${id.nodeId}`, 'json'), null);
});

test('a token held from before stamps gets one the first time its device is heard from, and a stamp is not a change (audit L4)', async () => {
  const env = fakeEnv();
  const id = identity();
  env.TOKENS.map.set(id.nodeId, { value: JSON.stringify({ tokens: [{ token: TOKEN_A, sandbox: false, platform: 'ios' }], seen: Math.floor(Date.now() / 86400000) }), opts: { expirationTtl: TTL_120D } });
  const w = env.TOKENS.writes.length;
  assert.equal(await registerAt(env, id, TOKEN_A, now()), 200);
  assert.equal(env.TOKENS.writes.length, w + 1, 'one write to add the stamp');
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  assert.ok(Math.abs(rec.tokens[0].rts - now()) <= 2 && Math.abs(rec.tokens[0].rseen - now()) <= 2);
  assert.equal(await registerAt(env, id, TOKEN_A, now()), 200);
  assert.equal(env.TOKENS.writes.length, w + 1, 'and none after that');
  // It was a renewal, not a change: it drew on the renewal reserve, not the new/changed allowance.
  env.REG_MAX_WRITES_PER_DAY = '0';
  const other = identity();
  env.TOKENS.map.set(other.nodeId, { value: JSON.stringify({ tokens: [{ token: TOKEN_B }], seen: Math.floor(Date.now() / 86400000) }), opts: { expirationTtl: TTL_120D } });
  assert.equal(await registerAt(env, other, TOKEN_B, now()), 200);
  assert.ok((await env.TOKENS.get(other.nodeId, 'json')).tokens[0].rts, 'stamped even with no change allowance left');
});

test('a renewal that rewrites a stale row refreshes the stamp (audit L4)', async () => {
  const env = fakeEnv();
  const id = identity();
  await registerAt(env, id, TOKEN_A, now() - 120);
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  rec.seen = Math.floor(Date.now() / 86400000) - 60;
  env.TOKENS.map.set(id.nodeId, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  const t1 = now();
  assert.equal(await registerAt(env, id, TOKEN_A, t1), 200);
  const after = (await env.TOKENS.get(id.nodeId, 'json')).tokens[0];
  assert.equal(after.rts, t1);
  assert.ok(Math.abs(after.rseen - now()) <= 2);
});

test('a browser-only row stores for 30 days, any other row for 120, and a revoked-browser list keeps the longer clock (audit F11)', async () => {
  const env = webEnv();
  const account = edIdentity();
  const d = webDevice(account);
  assert.equal((await send(env, '/register', webReg(account, d))).res.status, 200);
  assert.equal(env.TOKENS.writes.at(-1).opts.expirationTtl, 30 * DAY);
  // A phone joining the same account makes it a 120-day row; the browser entry keeps its own 30-day `exp`.
  const phoneAcct = identity();
  await register(env, phoneAcct, TOKEN_A);
  assert.equal(env.TOKENS.writes.at(-1).opts.expirationTtl, TTL_120D);
  // A revocation remembers the browser: that list must outlive 30 days.
  const other = webDevice(account, '🌐 Firefox');
  const ts = now();
  const sig = account.signRaw(Buffer.from(`haven-push-register-v1:${account.hex}:webpush-revoke-v1:${other.dev.hex}:${ts}`)).toString('base64');
  assert.equal((await send(env, '/unregister-web', { nodeId: account.hex, deviceId: other.dev.hex, ts, sig })).res.status, 200);
  assert.equal(env.TOKENS.writes.at(-1).opts.expirationTtl, TTL_120D);
});

test('an expired browser entry is dropped from a mixed row the next time the row is written', async () => {
  const env = webEnv();
  const id = identity();
  await register(env, id, TOKEN_A);
  const rec = await env.TOKENS.get(id.nodeId, 'json');
  rec.tokens.push({ token: ENDPOINT, platform: 'web', device: 'ee'.repeat(32), exp: now() - 10 });
  env.TOKENS.map.set(id.nodeId, { value: JSON.stringify(rec), opts: { expirationTtl: TTL_120D } });
  await register(env, id, TOKEN_B);
  const after = await env.TOKENS.get(id.nodeId, 'json');
  assert.deepEqual(after.tokens.map((t) => t.token).sort(), [TOKEN_A, TOKEN_B].sort());
});

test('stampLegacyExpiry never resurrects or overwrites a row that changed while it was stamping (audit F12)', async () => {
  const env = fakeEnv();
  const k = 'ab'.repeat(32);
  env.TOKENS.map.set(k, { value: JSON.stringify({ tokens: [{ token: TOKEN_A }] }), opts: undefined });
  // A concurrent /unregister deletes the row between the cron's first and second read.
  const realGet = env.TOKENS.get.bind(env.TOKENS);
  let reads = 0;
  env.TOKENS.get = async (key, type) => { const v = await realGet(key, type); if (key === k && ++reads === 1) env.TOKENS.map.delete(k); return v; };
  assert.equal(await stampLegacyExpiry(env, 10), 0, 'the row was gone: nothing is written back');
  assert.equal(env.TOKENS.map.has(k), false);
  assert.equal(env.TOKENS.writes.length, 0);
  // A concurrent registration changes it: the newer value is not replaced by the stale one.
  env.TOKENS.map.set(k, { value: JSON.stringify({ tokens: [{ token: TOKEN_A }] }), opts: undefined });
  reads = 0;
  env.TOKENS.get = async (key, type) => {
    const v = await realGet(key, type);
    if (key === k && ++reads === 1) env.TOKENS.map.set(k, { value: JSON.stringify({ tokens: [{ token: TOKEN_B }] }), opts: undefined });
    return v;
  };
  assert.equal(await stampLegacyExpiry(env, 10), 0);
  assert.deepEqual(await realGet(k, 'json'), { tokens: [{ token: TOKEN_B }] });
  // Undisturbed, it is stamped.
  env.TOKENS.get = realGet;
  assert.equal(await stampLegacyExpiry(env, 10), 1);
});

test('no registration-family route writes a row without spending the budget (audit F2)', async () => {
  const env = webEnv();
  env.REG_BUDGET = (() => {
    const calls = [];
    return { calls, idFromName: (n) => n, get: () => ({ async fetch(_u, init) { calls.push(JSON.parse(init.body).kind); return new Response(JSON.stringify({ ok: false })); } }) };
  })();
  const id = identity();
  const acct = edIdentity();
  const d = webDevice(acct);
  const attempts = [
    ['/register', { nodeId: id.nodeId, token: TOKEN_A, ts: now(), sig: id.sign(TOKEN_A, now()) }],
    ['/register-voip', { nodeId: id.nodeId, token: TOKEN_A, ts: now(), sig: id.sign(TOKEN_A, now()) }],
    ['/register-owner', { nodeId: id.nodeId, token: TOKEN_A, ts: now(), sig: id.sign(TOKEN_A, now()) }],
    ['/register', webReg(acct, d)],
    ['/unregister-web', revokeBody(acct, d)],
    ['/unregister', { nodeId: id.nodeId, token: TOKEN_A, ts: now(), sig: id.sign(`unregister-v1:${TOKEN_A}`, now()) }],
    ['/unregister-voip', { nodeId: id.nodeId, token: TOKEN_A, ts: now(), sig: id.sign(`unregister-voip-v1:${TOKEN_A}`, now()) }],
  ];
  for (const [path, body] of attempts) await worker.fetch(post(path, body), env);
  assert.equal(env.TOKENS.writes.length, 0, 'with the budget refusing everything, no route wrote');
  assert.equal(env.TOKENS.map.size, 0);
});
