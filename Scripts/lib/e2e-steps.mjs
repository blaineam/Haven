// Pure helpers for the newer qa-e2e-full.mjs steps (relayfirst, screenshare, callgate, launch,
// responsive). Everything here is a decision over data the harness already read — no I/O — so it is
// unit-tested (e2e-steps.test.mjs, soren suite `qa-harness`) instead of being trusted.

/** A numeric counter from a dump section (missing / non-numeric → 0). */
export function num(v) {
  return typeof v === 'number' && Number.isFinite(v) ? v : 0;
}

/** after[key] - before[key] for two snapshots of the same counter section. */
export function delta(before, after, key) {
  return num(after?.[key]) - num(before?.[key]);
}

// ── Android system UI (uiautomator dump) ────────────────────────────────────────────────────

/** Parse `uiautomator dump` XML into flat nodes: {text, desc, id, cls, clickable, bounds}. */
export function parseUiNodes(xml) {
  const out = [];
  const re = /<node\b([^>]*?)\/?>/g;
  const attr = (s, name) => {
    const m = s.match(new RegExp(`\\s${name}="([^"]*)"`));
    return m ? m[1].replace(/&quot;/g, '"').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&#39;/g, "'").replace(/&amp;/g, '&') : '';
  };
  for (let m; (m = re.exec(String(xml || ''))); ) {
    const a = m[1];
    const b = attr(a, 'bounds').match(/\[(\d+),(\d+)\]\[(\d+),(\d+)\]/);
    out.push({
      text: attr(a, 'text'),
      desc: attr(a, 'content-desc'),
      id: attr(a, 'resource-id'),
      cls: attr(a, 'class'),
      clickable: attr(a, 'clickable') === 'true',
      bounds: b ? b.slice(1).map(Number) : null,
    });
  }
  return out;
}

/** First node whose text or content-desc matches `re` (and has bounds). */
export function findNode(nodes, re) {
  return nodes.find((n) => n.bounds && (re.test(n.text) || re.test(n.desc))) || null;
}

/** Tap point for a node's bounds. */
export function center(node) {
  const [x1, y1, x2, y2] = node.bounds;
  return [Math.round((x1 + x2) / 2), Math.round((y1 + y2) / 2)];
}

/** The MediaProjection consent vocabulary across Android 10–15 (AOSP + Pixel system UI). */
export const CONSENT = {
  entire: /^(share )?(the )?entire screen$|^full screen$/i,
  single: /^(share )?(a single|one) app$/i,
  confirm: /^(start|start now|share screen|share|next|start recording|start casting)$/i,
  cancel: /^(cancel|don.t allow|deny)$/i,
  // Anything that says we are looking at the consent surface at all.
  surface: /share your screen|start recording or casting|start casting|will have access to all of the information|screen sharing|share screen with|recording or casting/i,
};

/** Is the consent dialog (or the app chooser that follows "single app") on screen? */
export function isConsentSurface(nodes) {
  return nodes.some((n) => CONSENT.surface.test(n.text) || CONSENT.surface.test(n.desc)
    || CONSENT.entire.test(n.text) || CONSENT.single.test(n.text));
}

/**
 * Foreground service types held by a package, from `dumpsys activity services <pkg>`.
 * Returns the OR of every `foregroundServiceType=0x…` seen (0 when none).
 */
export function fgsTypes(dumpsys) {
  let t = 0;
  for (const m of String(dumpsys || '').matchAll(/foregroundServiceType=0x([0-9a-fA-F]+)/g)) t |= parseInt(m[1], 16);
  return t;
}

/** ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION. */
export const FGS_MEDIA_PROJECTION = 0x20;

export function holdsMediaProjection(dumpsys) {
  return (fgsTypes(dumpsys) & FGS_MEDIA_PROJECTION) !== 0 || /types=[^\n]*mediaProjection/i.test(String(dumpsys || ''));
}

/**
 * HavenScreenShare logcat audit: every "capture started" must be preceded (since the previous
 * capture) by "FGS mediaProjection ready=true", and nothing may say the start failed.
 * Returns {captures, ordered, failures:[lines]}.
 */
export function auditShareLog(text) {
  const lines = String(text || '').split('\n');
  let readySinceLastCapture = false;
  let captures = 0;
  let ordered = true;
  const failures = [];
  for (const l of lines) {
    if (/FGS mediaProjection ready=true/.test(l)) readySinceLastCapture = true;
    if (/capture started/.test(l)) {
      captures++;
      if (!readySinceLastCapture) ordered = false;
      readySinceLastCapture = false;
    }
    if (/screen share start failed|SecurityException/.test(l)) failures.push(l.trim());
  }
  return { captures, ordered, failures };
}

/** Longest side of a frame (0 when unknown). */
export function longSide(w, h) {
  return Math.max(num(w), num(h));
}

/** Every remote track slot on an Apple dump's call.remote_tracks, flattened. */
export function remoteSlots(call) {
  const out = [];
  for (const [peer, slots] of Object.entries(call?.remote_tracks || {})) {
    out.push({ peer, camera: slots?.camera || null, screen: slots?.screen || null });
  }
  return out;
}

/** The slots of whichever peer is sharing its screen (first one found), or null. */
export function sharedScreen(call) {
  return remoteSlots(call).find((s) => s.screen) || null;
}

// ── heavy-work gate ─────────────────────────────────────────────────────────────────────────

/** The gate is closed FOR THE GIVEN REASON (e.g. "haven-call", "forced=qa"). */
export function suspendedFor(hw, reasonPart) {
  return hw?.suspended === true && String(hw?.reason || '').includes(reasonPart);
}

/**
 * The gate has let go of `reasonPart`. A simulator's thermal state mirrors the HOST Mac, which may
 * be hot during a QA run, so "suspended=false" alone would be a flaky proxy: the gate may stay
 * closed for heat after the call ends. What must go is the reason the step introduced.
 */
export function liftedFrom(hw, reasonPart) {
  return hw != null && (hw.suspended !== true || !String(hw.reason || '').includes(reasonPart));
}

// ── responsiveness (fix/responsiveness dump fields) ────────────────────────────────────────

export const PERF_FIELDS = [
  'mainStallCount', 'mainStallMaxMs', 'engineUserWaitP95Ms', 'engineUserWaitMaxMs',
  'persistExportCount', 'lastPersistExportAtMs', 'refreshCount', 'mediaStoreOnMainCount', 'heldRefSetSize',
];

/** Which of the responsiveness fields a dump's `perf` section is missing. */
export function missingPerfFields(perf) {
  if (!perf || typeof perf !== 'object') return [...PERF_FIELDS];
  return PERF_FIELDS.filter((k) => typeof perf[k] !== 'number');
}

/**
 * Persist-export allowance during a burst: the network-driven cadence at most once per 2.5 s of
 * burst, PLUS one per user action taken meanwhile (reactions and other authored events export at
 * once by design — a kill right after the tap must not undo it), plus slack of 2. Without the
 * user-action term the step's own 5 reactions ate the slack and the score flapped 12–14 on timing.
 */
export function persistExportAllowance(burstMs, userActions = 0) {
  return Math.floor(Math.max(0, burstMs) / 2500) + Math.max(0, userActions | 0) + 2;
}

/**
 * The local latency the last `react` op reported (`react_latency`, Apple): ms from the tap to the
 * feed publishing it. `publishedMs: -1` means nothing published within 5 s — that is a failure, so
 * it reads as Infinity rather than as a fast -1. null when no react has been measured.
 */
export function reactLatency(dump) {
  const r = dump?.react_latency || {};
  if (typeof r.publishedMs === 'number') return r.publishedMs < 0 ? Infinity : r.publishedMs;
  if (typeof r.engineAppliedMs === 'number') return r.engineAppliedMs;
  return null;
}

// ── progress (docs/QA.md "Progress fields") ────────────────────────────────────────────────

/** Is a `got` series monotonically non-decreasing? */
export function nonDecreasing(series) {
  for (let i = 1; i < series.length; i++) if (series[i] < series[i - 1]) return false;
  return true;
}

/**
 * Read the pill's transition log (`sync_badge_history`, newest last) for one circle since `sinceMs`:
 * did it go synced → syncing/retrying (≥1 pending) → synced (0 pending)? Sampling the live pill raced
 * the upload — a small post starts and finishes between two dumps — so the step asserts on the log
 * the app keeps instead. `settled` = the LAST entry after the first send is synced with 0 pending.
 */
export function badgeTransitions(history, { sinceMs = 0, circle } = {}) {
  const rows = (Array.isArray(history) ? history : [])
    .filter((e) => num(e?.atMs) >= sinceMs && (!circle || e?.circle === circle));
  const seq = rows.map((e) => `${e.state}:${num(e.pending)}${e.detail && e.detail !== e.state ? `(${e.detail})` : ''}`);
  const firstSend = rows.findIndex((e) => (e.state === 'syncing' || e.state === 'retrying') && num(e.pending) >= 1);
  const sawSending = firstSend >= 0;
  const last = rows[rows.length - 1];
  const settled = sawSending && rows.length > firstSend + 1 && last?.state === 'synced' && num(last?.pending) === 0;
  return { sawSending, settled, seq };
}

/**
 * Fold one dump's progress fields into a per-ref record for the refs we watch:
 * rec[ref] = {got: [..], total, lanes: Set, present, gaveUpWhileReceiving}.
 */
export function recordProgress(rec, dump, refs, presentOf) {
  const gaveUp = new Set(dump?.media_gave_up || []);
  for (const ref of refs) {
    const r = (rec[ref] ??= { got: [], total: 0, lanes: [], present: false, gaveUpWhileReceiving: false, gaveUp: false });
    const t = (dump?.media_transfers || []).find((x) => x.ref === ref);
    if (t) {
      r.got.push(num(t.got));
      r.total = Math.max(r.total, num(t.total));
      if (!r.lanes.includes(t.lane)) r.lanes.push(t.lane);
    }
    if (gaveUp.has(ref)) {
      r.gaveUp = true;
      // Given up while the series was still climbing = the placeholder lied mid-transfer.
      if (r.got.length >= 2 && r.got[r.got.length - 1] > r.got[r.got.length - 2]) r.gaveUpWhileReceiving = true;
    }
    if (presentOf(ref)) r.present = true;
  }
  return rec;
}

// ── launch ──────────────────────────────────────────────────────────────────────────────────

/** Did `circle` get its first content ingest no later than every other circle that got one? */
export function ingestedFirst(circleFirstIngest, circle) {
  const m = circleFirstIngest || {};
  if (typeof m[circle] !== 'number') return false;
  return Object.entries(m).every(([c, t]) => c === circle || typeof t !== 'number' || m[circle] <= t);
}

/** The first feed paint did not wait on the DM warm (null warm = not gating). */
export function feedNotGatedOnDmWarm(launch) {
  const f = launch?.first_feed_rendered_ms;
  const w = launch?.dm_warmup_done_ms;
  if (typeof f !== 'number') return false;
  return typeof w !== 'number' || f <= w;
}

// ── android emulator health ─────────────────────────────────────────────────────────────────
//
// The 2026-09-30 gate lost its android leg MID-RUN: qemu-system-aarch64 (emulator 36.6.11) aborted
// in its own gRPC server (`__throw_bad_function_call` under `CallbackWithSuccessTag::StaticRun`)
// 5h20m after boot, and the guest had stopped acking network frames minutes before. The harness then
// scored every android-authored satellite lane "never", waited out a 900 s budget on content whose
// author no longer existed, and diagnosed the corpse as "app process GONE". The same host abort is
// on record five times in a week, each 2h49m–6h30m into an emulator's life — an EMULATOR failure,
// not a product one, and it must read as one.

/** adb stderr that means the device itself is gone (not a failing command on a live device). */
export function adbDeviceGone(text) {
  return /no devices\/emulators found|device offline|device '[^']*' not found|device not found/i.test(String(text || ''));
}

/** The qemu host crash report written during this run, if any: newest `qemu-system-*.ips` whose
 *  mtime is at/after `sinceMs`. `reports` = [{ name, mtimeMs }]. */
export function qemuCrashSince(reports, sinceMs) {
  const hits = (reports || [])
    .filter((r) => /^qemu-system-.*\.ips$/.test(r?.name || '') && num(r.mtimeMs) >= num(sinceMs))
    .sort((a, b) => b.mtimeMs - a.mtimeMs);
  return hits[0]?.name || null;
}

/**
 * The relay-hosting stub's self-push rate over a window of its stdout (`[haven.call] push /notify …`
 * — every PushManager /notify sender funnels through one log line) plus its own-relay poll tallies.
 * Release gate 2026-09-30: an idle stub fired ~200–580 /notify a minute because each poll's re-offered
 * (already-seen) device rosters were fanned out and pushed again. Lines are `YYYY-MM-DD HH:MM:SS.mmm`
 * in local time; lines outside [sinceMs, untilMs] (or without a timestamp) are ignored.
 */
export function stubIdleRates(text, sinceMs, untilMs) {
  let notify = 0, polls = 0, pollsWithNew = 0;
  for (const line of String(text || '').split('\n')) {
    const m = line.match(/^(\d{4}-\d{2}-\d{2}) (\d{2}:\d{2}:\d{2}\.\d{3})/);
    if (!m) continue;
    const t = new Date(`${m[1]}T${m[2]}`).getTime();
    if (!(t >= sinceMs && t <= untilMs)) continue;
    if (line.includes('push /notify')) notify++;
    const p = line.match(/poll OWN relay .*?: \d+ keys, (\d+) new/);
    if (p) { polls++; if (+p[1] > 0) pollsWithNew++; }
  }
  const minutes = Math.max(untilMs - sinceMs, 1) / 60_000;
  return { notify, perMin: notify / minutes, polls, pollsWithNew };
}

/** "<ms> <text>" ring entries (perf.recentExports / perf.recentChanged) → [{at, what}], oldest first. */
function stampedRing(ring) {
  const out = [];
  for (const e of Array.isArray(ring) ? ring : []) {
    const m = String(e).match(/^(\d+)\s*(.*)$/);
    if (m) out.push({ at: +m[1], what: m[2] });
  }
  return out.sort((a, b) => a.at - b.at);
}

export const IDLE_EXPORT = { slackMs: 10_000, graceMs: 1_500 };

/**
 * The `responsive` idle window: may a persist export happen while nobody is posting? Only when a
 * REAL inbound engine change asked for it — a receive whose outcome was `.changed`, a hello that
 * added a member, a roster announce that changed, a self-sync apply that moved the engine
 * (perf.recentChanged). A linked device legitimately delivering one inside the window is not churn.
 * Anything else — a roster repeat, a duplicate, a re-offered key, a timer — is red.
 *
 * Each export (perf.recentExports, stamped when it STARTED) must pair with at least one not-yet-used
 * change in [start - slackMs, start + graceMs] (the grace covers a change the export captured while
 * the receive's own bookkeeping was still returning); pairing consumes those changes, so one change
 * never excuses two exports. Exports the ring no longer holds (count delta > window entries) are
 * unattributed. A dump without the rings (an older build) falls back to "no exports at all".
 */
export function judgeIdleExports(before, after, { sinceMs, untilMs, slackMs = IDLE_EXPORT.slackMs, graceMs = IDLE_EXPORT.graceMs } = {}) {
  const delta = num(after?.persistExportCount) - num(before?.persistExportCount);
  if (delta <= 0) return { ok: true, delta: 0, attributed: [], unattributed: [], legacy: false };
  if (!Array.isArray(after?.recentExports) || !Array.isArray(after?.recentChanged)) {
    return { ok: false, delta, attributed: [], unattributed: [], legacy: true };
  }
  const exports = stampedRing(after.recentExports).filter((e) => e.at >= sinceMs && e.at <= untilMs);
  const changes = stampedRing(after.recentChanged).map((c) => ({ ...c, used: false }));
  const attributed = [], unattributed = [];
  for (const e of exports) {
    const cause = changes.filter((c) => !c.used && c.at >= e.at - slackMs && c.at <= e.at + graceMs);
    for (const c of cause) c.used = true;
    (cause.length ? attributed : unattributed).push({ ...e, cause: cause.map((c) => c.what) });
  }
  const missing = Math.max(0, delta - exports.length);
  for (let i = 0; i < missing; i++) unattributed.push({ at: -1, what: '(export no longer in the ring)', cause: [] });
  return { ok: unattributed.length === 0, delta, attributed, unattributed, legacy: false };
}

// ── custom emoji / GIFs (docs/GIFS-AND-CUSTOM-EMOJI.md ▸ "Soren QA coverage") ───────────────────
// The dump's `emoji` section is the only thing the harness trusts: it reads what each client says it
// holds and rendered, and these functions only DECIDE over that — no I/O, unit-tested.

import { deflateSync } from 'node:zlib';

/** CRC-32 for PNG chunks. */
const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) { let c = n; for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1; t[n] = c >>> 0; }
  return t;
})();
const crc32 = (buf) => { let c = 0xffffffff; for (const b of buf) c = CRC_TABLE[(c ^ b) & 0xff] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };

function pngChunk(type, data) {
  const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
  const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
  const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(body));
  return Buffer.concat([len, body, crc]);
}

/** A real, decodable solid-colour PNG (`rgb` = [r,g,b]). `pad` adds an ancillary chunk of that many
 *  bytes, to build a deliberately over-cap image without changing its dimensions. */
export function makePng(w = 64, h = 64, rgb = [220, 40, 90], pad = 0) {
  const ihdr = Buffer.alloc(13); ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr.set([8, 2, 0, 0, 0], 8);
  const row = Buffer.concat([Buffer.from([0]), Buffer.from(Array.from({ length: w }, () => rgb).flat())]);
  const raw = Buffer.concat(Array.from({ length: h }, () => row));
  const parts = [Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), pngChunk('IHDR', ihdr)];
  if (pad > 0) parts.push(pngChunk('tEXt', Buffer.concat([Buffer.from('pad\0'), Buffer.alloc(pad, 0x61)])));
  parts.push(pngChunk('IDAT', deflateSync(raw)), pngChunk('IEND', Buffer.alloc(0)));
  return Buffer.concat(parts);
}

/** LZW-encode palette indices with min code size 8, clearing before the code width can grow. */
function lzw8(indices) {
  const out = []; let acc = 0, bits = 0;
  const put = (code) => { acc |= code << bits; bits += 9; while (bits >= 8) { out.push(acc & 255); acc >>>= 8; bits -= 8; } };
  put(256);
  let n = 0;
  for (const px of indices) { put(px); if (++n % 250 === 0) put(256); }
  put(257);
  if (bits > 0) out.push(acc & 255);
  const blocks = [];
  for (let i = 0; i < out.length; i += 255) { const c = out.slice(i, i + 255); blocks.push(c.length, ...c); }
  return Buffer.from([...blocks, 0]);
}

/** A real, decodable animated GIF: `colors.length` solid frames of w×h looping forever, 100 ms each. */
export function makeGif(w = 32, h = 32, colors = [[220, 40, 90], [40, 120, 220]]) {
  const palette = Buffer.alloc(256 * 3);
  colors.forEach((c, i) => palette.set(c, i * 3));
  const head = Buffer.alloc(13);
  head.write('GIF89a'); head.writeUInt16LE(w, 6); head.writeUInt16LE(h, 8); head[10] = 0xf7;
  const parts = [head, palette, Buffer.from([0x21, 0xff, 0x0b, ...Buffer.from('NETSCAPE2.0'), 3, 1, 0, 0, 0])];
  colors.forEach((_, i) => {
    parts.push(Buffer.from([0x21, 0xf9, 4, 0x04, 10, 0, 0, 0]));
    const d = Buffer.alloc(10); d[0] = 0x2c; d.writeUInt16LE(w, 5); d.writeUInt16LE(h, 7);
    parts.push(d, Buffer.from([8]), lzw8(new Array(w * h).fill(i)));
  });
  parts.push(Buffer.from([0x3b]));
  return Buffer.concat(parts);
}

/** Caps from the client contract (bytes). */
export const EMOJI_CAPS = { staticEmoji: 256 * 1024, animatedEmoji: 2 * 1024 * 1024, gifReaction: 2 * 1024 * 1024, gifPost: 16 * 1024 * 1024 };

const section = (d) => (d && typeof d.emoji === 'object' && d.emoji) || {};
const setOf = (d) => (Array.isArray(section(d).circle_set) ? section(d).circle_set : []);

/** `name:ref` keys of a dump's circle emoji set, sorted. */
export function emojiSetKeys(dump) {
  return setOf(dump).map((e) => `${e.name}:${e.ref}`).sort();
}

/** The dump holds every named emoji (and, when `animated` is given, with that flag). */
export function hasEmoji(dump, name, animated) {
  const e = setOf(dump).find((x) => x.name === name);
  return !!e && (animated === undefined || !!e.animated === animated);
}

/** Every dump shows the SAME set (names + refs) — convergence, not just "contains". */
export function setsAgree(dumps) {
  const keys = dumps.filter(Boolean).map((d) => JSON.stringify(emojiSetKeys(d)));
  return keys.length > 0 && keys.every((k) => k === keys[0]);
}

/** Inline token resolution moved the right way: `resolved` rose by at least `min`, and `unresolved`
 *  did not rise (an unresolved token is a broken emoji on screen). */
export function inlineResolved(before, after, min = 1) {
  const b = section(before).inline || {}, a = section(after).inline || {};
  const dr = num(a.resolved) - num(b.resolved), du = num(a.unresolved) - num(b.unresolved);
  return { ok: dr >= min && du <= 0, resolved: dr, unresolved: du };
}

/** Reaction chips of each kind rose by at least the given counts. */
export function chipsRose(before, after, want = {}) {
  const b = section(before).reaction_chips || {}, a = section(after).reaction_chips || {};
  const got = { emoji: delta(b, a, 'emoji'), custom: delta(b, a, 'custom'), gif: delta(b, a, 'gif') };
  return { ok: Object.entries(want).every(([k, v]) => got[k] >= v), got };
}

/** What the motion policy must look like in a dump for a given Settings → Motion mode.
 *  tap / never: nothing may be animating on its own. auto: never more than one large GIF at a time. */
export function motionVerdict(dump, mode) {
  const m = section(dump).motion || {};
  if (m.mode !== mode) return { ok: false, reason: `mode is ${JSON.stringify(m.mode)}, expected ${mode}` };
  if (mode !== 'auto' && num(m.playing) !== 0) return { ok: false, reason: `${num(m.playing)} animating under ${mode}` };
  if (num(m.max_playing_large) > 1) return { ok: false, reason: `${num(m.max_playing_large)} large GIFs played at once` };
  return { ok: true, reason: '' };
}

/** Auto mode's life cycle: it did animate at some point and then came to rest (finite play). */
export function settledToRest(dump) {
  const m = section(dump).motion || {};
  return num(m.playing) === 0 && num(m.resting) >= 1;
}

/** The staged/sent GIF kept its animation, and respected the cap. */
export function gifVerdict(dump, cap = EMOJI_CAPS.gifPost) {
  const g = section(dump).last_gif || {};
  if (!g.attached) return { ok: false, reason: 'no GIF attached' };
  if (!g.animated) return { ok: false, reason: 'GIF lost its animation' };
  if (num(g.bytes) <= 0 || num(g.bytes) > cap) return { ok: false, reason: `${num(g.bytes)} bytes vs cap ${cap}` };
  return { ok: true, reason: '' };
}

/** A rejected op must name an error and leave every set exactly as it was. */
export function rejectedCleanly(beforeDumps, afterDumps, lastOp) {
  const sameSets = beforeDumps.length === afterDumps.length
    && beforeDumps.every((b, i) => JSON.stringify(emojiSetKeys(b)) === JSON.stringify(emojiSetKeys(afterDumps[i])));
  return { ok: !!(lastOp && lastOp.error) && sameSets, hasError: !!(lastOp && lastOp.error), sameSets };
}

/** The relay served what `haven-relay emoji add` published: manifest verifies, image hash matches. */
export function relayPackServed(listing, name) {
  const e = (listing?.entries || []).find((x) => x.name === name);
  return !!e && listing.verified === true && e.image_ok === true;
}

/** The `:name#ref8:` reaction/inline token a client derives for an emoji — the same rule as
 *  `haven_p2p::emoji::custom_reaction` (first 8 hex digits of the ref, lowercased). */
export function emojiToken(name, ref) {
  const hex = String(ref || '').replace(/[^0-9a-fA-F]/g, '').slice(0, 8).toLowerCase();
  return /^[a-z0-9_-]{1,32}$/.test(name) && hex.length === 8 ? `:${name}#${hex}:` : null;
}

/** A name the harness can use for a given run: lowercase, within the name grammar. */
export function emojiName(tag, kind) {
  return `${String(tag).toLowerCase().replace(/[^a-z0-9]/g, '').slice(-8)}${kind}`.slice(0, 32);
}

// ── relay emoji packs (the multirelay step) ─────────────────────────────────────────────────────
// A client's dump lists `emoji.relay_packs: [{relay, id, name, rev, verified, rejected, entries:
// [{name, ref, animated, image_ok}]}]` — what it fetched from each relay's `haven/emoji/` and what
// its own signature + image-hash checks concluded. The harness proves the SERVER side itself (it
// fetches the same URLs) and judges the CLIENT side from the dump.

const packsOf = (d) => (Array.isArray(section(d).relay_packs) ? section(d).relay_packs : []);

/** The row for pack `id` as reported for one relay (`relay` = its node hex); with no `relay`, the first
 *  row for the id. A client lists a pack once PER RELAY it was fetched from, so judging "the pack" by id
 *  alone can land on another relay's copy. */
export function relayPackOf(dump, id, relay) {
  const want = relay ? String(relay).toLowerCase() : null;
  return packsOf(dump).find((p) => p.id === id && (!want || String(p.relay || '').toLowerCase() === want));
}

/** The client fetched pack `id` from `relay`, its manifest verified, and each named entry's image matched its ref. */
export function relayPackAccepted(dump, id, names, relay) {
  const p = relayPackOf(dump, id, relay);
  if (!p || p.verified !== true) return { ok: false, reason: p ? 'manifest not verified' : 'pack not fetched' };
  const missing = names.filter((n) => !(p.entries || []).some((e) => e.name === n && e.image_ok === true));
  return { ok: missing.length === 0, reason: missing.length ? `missing or unverified: ${missing.join(', ')}` : '' };
}

/** A tampered manifest was refused: the rejection counter rose and the entries still shown are the last good ones. */
export function tamperHeld(before, after, id, relay) {
  const b = relayPackOf(before, id, relay), a = relayPackOf(after, id, relay);
  if (!b || !a) return { ok: false, reason: 'pack missing from a dump' };
  const keys = (p) => JSON.stringify((p.entries || []).map((e) => `${e.name}:${e.ref}`).sort());
  if (num(a.rejected) <= num(b.rejected)) return { ok: false, reason: 'tampered manifest was not counted as rejected' };
  if (keys(a) !== keys(b)) return { ok: false, reason: 'the shown entries changed after a tampered manifest' };
  if (num(a.rev) !== num(b.rev)) return { ok: false, reason: 'rev moved after a tampered manifest' };
  return { ok: true, reason: '' };
}

/** An entry whose image bytes do not hash to its ref must never be drawable. */
export function imageRefused(dump, id, name, relay) {
  const e = (relayPackOf(dump, id, relay)?.entries || []).find((x) => x.name === name);
  return !e || e.image_ok !== true;
}

/** The entry is gone after the operator removed it. */
export function entryGone(dump, id, name, relay) {
  return !(relayPackOf(dump, id, relay)?.entries || []).some((e) => e.name === name);
}

/** No key of a relay's emoji pack sits on any OTHER relay's store (an operator's pack is never mesh-replicated). */
export function packNotReplicated(storeKeyLists) {
  const leaked = storeKeyLists.flatMap((keys) => keys.filter((k) => k.startsWith('haven/emoji/')));
  return { ok: leaked.length === 0, leaked };
}
