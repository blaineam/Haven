// desktop/ui/ui.test.mjs — tests for the desktop web UI's pure logic, run with `node --test`.
//
// app.js and strings.js are plain browser scripts (no modules, no build step), so this file loads
// the REAL source text and evaluates it in a node:vm sandbox with the few browser globals they
// touch stubbed. Individual pure functions are lifted out of app.js by name (brace-matched), so the
// code under test is byte-for-byte what ships — nothing is re-implemented here.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = dirname(fileURLToPath(import.meta.url));
const appSrc = readFileSync(join(here, 'app.js'), 'utf8');
const stringsSrc = readFileSync(join(here, 'strings.js'), 'utf8');
const indexHtml = readFileSync(join(here, 'index.html'), 'utf8');

// ── strings.js ───────────────────────────────────────────────────────────────────────────────────

/** Evaluate strings.js as the given browser language; returns its window globals (+ T, test-only). */
function loadStrings(lang = 'en-US') {
  const win = {};
  const ctx = vm.createContext({
    window: win,
    navigator: { language: lang },
    document: { readyState: 'complete', querySelectorAll: () => [] },
  });
  // Expose the per-language tables to the test (the shipped file only exports EN).
  const src = stringsSrc.replace('window.HAVEN_STRINGS_EN = EN;', 'window.HAVEN_STRINGS_EN = EN; window.__T = T;');
  assert.notEqual(src, stringsSrc, 'strings.js export line moved — update this test');
  vm.runInContext(src, ctx);
  return win;
}

const LANGS = { ja: 'ja-JP', de: 'de-DE', es: 'es-ES', ko: 'ko-KR', 'pt-BR': 'pt-BR', it: 'it-IT' };
const placeholders = (s) => [...String(s).matchAll(/\{(\d+)\}/g)].map((m) => m[1]).sort().join(',');

test('strings: exactly the six export-compliant languages ship (never fr / zh)', () => {
  const T = loadStrings().__T;
  assert.deepEqual(Object.keys(T).sort(), Object.keys(LANGS).sort());
  for (const [code, nav] of [['fr', 'fr-FR'], ['zh', 'zh-CN'], ['pt', 'pt-PT']]) {
    assert.equal(loadStrings(nav).HAVEN_LANG, 'en', `${code} must fall back to English`);
  }
  for (const [code, nav] of Object.entries(LANGS)) assert.equal(loadStrings(nav).HAVEN_LANG, code);
});

test('strings: t() substitutes positional args and falls back EN → key', () => {
  const w = loadStrings('en-US');
  assert.equal(w.t('post_to_everyone_in', 'Family'), 'Post to everyone in Family');
  assert.equal(w.t('definitely_not_a_key_xyz'), 'definitely_not_a_key_xyz');
  assert.equal(w.t('post_to_everyone_in'), 'Post to everyone in {0}', 'missing args leave the slot visible, not "undefined"');
  const ja = loadStrings('ja-JP');
  assert.notEqual(ja.t('cancel'), 'Cancel', 'Japanese table is active');
  assert.equal(ja.tEn('cancel'), 'Cancel', 'tEn is always English (wire values)');
});

test('strings: every translation keeps exactly the placeholders of its English source', () => {
  const w = loadStrings();
  const EN = w.HAVEN_STRINGS_EN;
  const bad = [];
  for (const [lang, table] of Object.entries(w.__T)) {
    for (const [k, v] of Object.entries(table)) {
      if (!(k in EN)) continue;   // orphans are reported by the next test
      if (placeholders(v) !== placeholders(EN[k])) bad.push(`${lang}:${k} has {${placeholders(v)}} vs en {${placeholders(EN[k])}}`);
    }
  }
  assert.deepEqual(bad, [], 'a dropped {0} silently loses a name/count in that language');
});

test('strings: translation tables carry no keys the English source lacks', () => {
  const w = loadStrings();
  const EN = w.HAVEN_STRINGS_EN;
  const orphans = [];
  for (const [lang, table] of Object.entries(w.__T)) {
    for (const k of Object.keys(table)) if (!(k in EN)) orphans.push(`${lang}:${k}`);
  }
  assert.deepEqual(orphans, []);
});

function usedKeys() {
  const used = new Set();
  for (const m of appSrc.matchAll(/\bt(?:En)?\(\s*"([a-z0-9_]+)"/g)) used.add(m[1]);
  for (const m of indexHtml.matchAll(/data-i18n(?:-title|-aria|-placeholder)?="([a-z0-9_]+)"/g)) used.add(m[1]);
  return used;
}

test('strings: every literal t("key") in app.js and data-i18n key in index.html exists in English', () => {
  const EN = loadStrings().HAVEN_STRINGS_EN;
  const used = usedKeys();
  assert.ok(used.size > 100, `expected to find many keys, found ${used.size}`);
  const missing = [...used].filter((k) => !(k in EN)).sort();
  assert.deepEqual(missing, [], 'a missing key renders as its raw identifier in the UI');
});

// ── app.js pure helpers ─────────────────────────────────────────────────────────────────────────

/** Source text of a top-level `function name(...) { ... }` in app.js (brace-matched). */
function fnSource(name) {
  const start = appSrc.search(new RegExp(`^function ${name}\\(`, 'm'));
  assert.ok(start >= 0, `function ${name} not found in app.js`);
  let depth = 0;
  for (let i = appSrc.indexOf('{', start); i < appSrc.length; i++) {
    const c = appSrc[i];
    if (c === '{') depth++;
    else if (c === '}' && --depth === 0) return appSrc.slice(start, i + 1);
  }
  throw new Error(`unbalanced braces in ${name}`);
}

/** Source text of a top-level `const name = ...;` one-liner in app.js. */
function constSource(name) {
  const m = appSrc.match(new RegExp(`^const ${name} = .*;$`, 'm'));
  assert.ok(m, `const ${name} not found in app.js`);
  return m[0];
}

function lift(names, consts = [], extra = {}) {
  const ctx = vm.createContext({ t: (k) => (k === 'just_now' ? 'just now' : k), ...extra });
  vm.runInContext([...consts.map(constSource), ...names.map(fnSource)].join('\n') +
    `\n;({ ${[...names, ...consts].join(', ')} })`, ctx);
  return vm.runInContext(`({ ${[...names, ...consts].join(', ')} })`, ctx);
}

test('app: esc() neutralises HTML in user-controlled text', () => {
  const { esc } = lift([], ['esc']);
  assert.equal(esc('<img src=x onerror="alert(1)">&'), '&lt;img src=x onerror=&quot;alert(1)&quot;&gt;&amp;');
  assert.equal(esc(null), '');
});

test('app: secret-message marker is STX, wire-compatible with iOS/Android', () => {
  const ctx = vm.createContext({});
  const marker = appSrc.match(/^const SECRET_MARKER = (.*);$/m);
  assert.ok(marker, 'SECRET_MARKER not found');
  vm.runInContext(`const SECRET_MARKER = ${marker[1]};\n${constSource('isSecret')}\n${constSource('secretText')}\n` +
    'globalThis.r = { SECRET_MARKER, isSecret, secretText };', ctx);
  const { SECRET_MARKER, isSecret, secretText } = ctx.r;
  assert.equal(SECRET_MARKER, '\u0002');
  assert.ok(isSecret('\u0002psst'));
  assert.equal(secretText('\u0002psst'), 'psst');
  assert.equal(secretText('plain'), 'plain');
  assert.ok(!isSecret(undefined));
});

test('app: parseGeo reads location refs and rejects junk', () => {
  const { parseGeo } = lift(['parseGeo']);
  assert.deepEqual({ ...parseGeo('geo:37.5,-122.25,Golden Gate, SF') }, { lat: 37.5, lon: -122.25, label: 'Golden Gate, SF' });
  assert.deepEqual({ ...parseGeo('geo:1,2') }, { lat: 1, lon: 2, label: '' });
  for (const bad of ['geo:', 'geo:abc,def', 'geo:12', 'img_123', null, 42]) assert.equal(parseGeo(bad), null, String(bad));
});

test('app: cappedReactions keeps the top N but never hides my own reaction', () => {
  const { cappedReactions } = lift(['cappedReactions']);
  const rs = [
    { emoji: 'a', count: 5 }, { emoji: 'b', count: 4 }, { emoji: 'c', count: 3 }, { emoji: 'mine', count: 1, mine: true },
  ];
  const emojis = (xs) => JSON.parse(JSON.stringify(xs.map((r) => r.emoji)));   // vm arrays are cross-realm
  assert.deepEqual(emojis(cappedReactions(rs, 3)), ['a', 'b', 'mine']);
  assert.deepEqual(emojis(cappedReactions(rs, 10)), ['a', 'b', 'c', 'mine']);
  assert.equal(cappedReactions(undefined, 3).length, 0);
});

test('app: hostLooksPrivate classifies turn:/stun: hosts for the Haven-first ICE policy', () => {
  const { hostLooksPrivate } = lift(['hostLooksPrivate']);
  for (const u of ['turn:10.0.0.1:3478', 'turn:192.168.1.5:3478?transport=udp', 'stun:127.0.0.1:3478',
                   'turn:169.254.1.1', 'turn:172.16.0.1:3478', 'turn:172.31.9.9']) {
    assert.ok(hostLooksPrivate(u), u);
  }
  for (const u of ['turn:turn.example.com:3478', 'stun:1.1.1.1:3478', 'turn:172.32.0.1:3478', 'turn:172.15.0.1']) {
    assert.ok(!hostLooksPrivate(u), u);
  }
});

test('app: fmtBytes / base64ByteLength', () => {
  const { fmtBytes, base64ByteLength } = lift(['fmtBytes', 'base64ByteLength']);
  assert.equal(fmtBytes(0), '0 B');
  assert.equal(fmtBytes(512), '512 B');
  assert.equal(fmtBytes(1536), '1.5 KB');
  assert.equal(fmtBytes(20 * 1024 * 1024), '20 MB');
  assert.equal(fmtBytes(3 * 1024 ** 4), '3.0 TB');
  for (const s of ['', 'a', 'ab', 'abc', 'abcd', 'hello world!!']) {
    assert.equal(base64ByteLength(Buffer.from(s).toString('base64')), Buffer.byteLength(s), s);
  }
  assert.equal(base64ByteLength(null), 0);
});

test('app: relTime buckets and initials', () => {
  const { relTime, initials } = lift(['relTime', 'initials']);
  const now = Date.now();
  assert.equal(relTime(0), '');
  assert.equal(relTime(now - 5_000), 'just now');
  assert.equal(relTime(now - 5 * 60_000), '5m');
  assert.equal(relTime(now - 3 * 3_600_000), '3h');
  assert.equal(relTime(now - 2 * 86_400_000), '2d');
  assert.equal(relTime(now - 14 * 86_400_000), '2w');
  assert.equal(relTime(now - 60 * 86_400_000), '2mo');
  assert.equal(relTime(now - 800 * 86_400_000), '2y');
  assert.equal(initials('ada lovelace'), 'AL');
  assert.equal(initials('  cher '), 'C');
  assert.equal(initials(''), '·');
});

test('app: carouselAspect is uniform only once every item reported, else clamped', () => {
  const limits = appSrc.match(/^const PAGE_ASPECT_MIN = .*, PAGE_ASPECT_MAX = .*;$/m);
  assert.ok(limits, 'PAGE_ASPECT_MIN/MAX not found');
  const ctx = vm.createContext({});
  vm.runInContext(`${limits[0]}\n${fnSource('carouselAspect')}\nglobalThis.r = { carouselAspect, PAGE_ASPECT_MIN, PAGE_ASPECT_MAX };`, ctx);
  const { carouselAspect, PAGE_ASPECT_MIN, PAGE_ASPECT_MAX } = ctx.r;
  assert.equal(carouselAspect([]), 4 / 3);
  assert.equal(carouselAspect([0, 0]), 4 / 3);
  // All square: uniform → exactly 1 even if outside the clamp.
  assert.equal(carouselAspect([1, 1, 1]), 1);
  // Mixed: tallest (smallest w/h), clamped into the page range.
  const mixed = carouselAspect([1.5, 0.2]);
  assert.equal(mixed, Math.min(PAGE_ASPECT_MAX, Math.max(PAGE_ASPECT_MIN, 0.2)));
  // One still decoding (0): not yet known to be uniform → clamped path.
  assert.equal(carouselAspect([3, 0]), Math.min(PAGE_ASPECT_MAX, Math.max(PAGE_ASPECT_MIN, 3)));
});

test('app: stories older than 24h are past their window', () => {
  const ctx = vm.createContext({});
  vm.runInContext(`${constSource('STORY_LIFETIME_MS')}\n${fnSource('isPastStoryWindow')}\nglobalThis.r = isPastStoryWindow;`, ctx);
  const past = ctx.r;
  const now = Date.now();
  assert.equal(past(now - 23 * 3_600_000), false);
  assert.equal(past(now - 25 * 3_600_000), true);
  assert.equal(past(String(now - 1000)), false, 'engine timestamps arrive as strings/u64');
});

test('app: story tray groups by author, oldest-first within, most recent author first', () => {
  const { groupStoriesFlat } = lift(['groupStoriesFlat']);
  const s = (author_name, created_at) => ({ author_name, created_at, id: `${author_name}${created_at}` });
  const { flat, starts } = groupStoriesFlat([s('ann', 5), s('bob', 9), s('ann', 1), s('bob', 3), s('cy', 7)]);
  assert.deepEqual(JSON.parse(JSON.stringify(flat.map((x) => x.id))), ['bob3', 'bob9', 'cy7', 'ann1', 'ann5']);
  assert.equal(starts.get('bob'), 0);
  assert.equal(starts.get('cy'), 2);
  assert.equal(starts.get('ann'), 3);
});

test('app: composer audience names the circle only when it fits (Apple ComposerAudience parity)', () => {
  const start = appSrc.indexOf('const Audience = {');
  assert.ok(start >= 0, 'Audience not found');
  let depth = 0, end = -1;
  for (let i = appSrc.indexOf('{', start); i < appSrc.length; i++) {
    if (appSrc[i] === '{') depth++;
    else if (appSrc[i] === '}' && --depth === 0) { end = i + 1; break; }
  }
  const w = loadStrings('en-US');
  const ctx = vm.createContext({ t: w.t });
  vm.runInContext(`${appSrc.slice(start, end)};\nglobalThis.r = Audience;`, ctx);
  const A = ctx.r;
  assert.equal(A.placeholder('Family'), 'Post to everyone in Family');
  assert.equal(A.placeholder('a'.repeat(14)), `Post to everyone in ${'a'.repeat(14)}`);
  assert.equal(A.placeholder('a'.repeat(15)), 'Post to everyone…');
  assert.equal(A.placeholder(''), 'Post to everyone…');
  assert.equal(A.placeholder(undefined), 'Post to everyone…');
});

// ── QR codes are drawn to be scanned ─────────────────────────────────────────────────────────
// styles.css sizes every bare <svg> as a 16px icon. A QR is an <svg> too, and from 1.5.0 to 2.2.1
// each one in the app (invite, link a device, the browser's own code) was drawn 16px square.
test('a QR code is not sized as an icon', () => {
  const css = readFileSync(join(here, 'styles.css'), 'utf8');
  assert.match(css, /^svg \{ width: 16px; height: 16px; \}$/m, 'the icon rule this test guards against is gone; revisit');
  const rule = css.match(/^\.qr-box svg \{([^}]*)\}$/m);
  assert.ok(rule, 'no .qr-box svg rule: the icon rule shrinks every QR to 16px');
  const px = Number((rule[1].match(/width:\s*min\((\d+)px/) || rule[1].match(/width:\s*(\d+)px/) || [])[1]);
  assert.ok(px >= 240, `a QR ${px}px wide is too small to scan`);
});

// ── Avatars from a phone are bare base64, not a data: URL ────────────────────────────────────
test('an avatar is always something an <img> can show, never a path', () => {
  const { avatarSrc } = lift(['avatarSrc']);
  assert.equal(avatarSrc('/9j/4AAQSkZJRg=='), 'data:image/jpeg;base64,/9j/4AAQSkZJRg==');
  assert.equal(avatarSrc('iVBORw0KGgo='), 'data:image/png;base64,iVBORw0KGgo=');
  assert.equal(avatarSrc('data:image/jpeg;base64,/9j/x'), 'data:image/jpeg;base64,/9j/x');
  assert.equal(avatarSrc('blob:https://x/1'), 'blob:https://x/1');
  assert.equal(avatarSrc(''), '');
  assert.equal(avatarSrc(null), '');
  // No <img> takes an avatar raw: every one goes through avatarSrc.
  const raw = appSrc.match(/el\("img", \{ src: (?:\w+\.)?avatar\b[^)]/g) || [];
  assert.deepEqual(raw, [], `an <img> uses an avatar without avatarSrc: ${raw.join(' ; ')}`);
});

// ── Haven Plus gates (docs/PAID-TIER.md, docs/paid-tier.json) ───────────────────────────────────
const tierSpec = JSON.parse(readFileSync(join(here, '..', '..', 'docs', 'paid-tier.json'), 'utf8'));

/** The pure gate block of app.js (between its markers), evaluated with a chosen entitlement. */
function loadGates(entitled, HOST_WEB = false) {
  const a = appSrc.indexOf('// plus-gates:begin');
  const b = appSrc.indexOf('// plus-gates:end');
  assert.ok(a > 0 && b > a, 'plus-gates block moved in app.js');
  const ctx = vm.createContext({ HOST_WEB });
  vm.runInContext(appSrc.slice(a, b) + '\n' + (entitled === null ? '' : 'plusState.entitled = ' + entitled + ';') + '\n' +
    'globalThis.o = { PLUS_FREE_EMOJI_GROUPS, PLUS_FREE_PALETTES, PLUS_FREE_MEDIA_SEC, PLUS_PAID_MEDIA_SEC, ' +
    'plusEntitled, emojiGroupLocked, paletteLocked, mediaCapSec, splitEmojiGroups, plusState, plusUsed, ' +
    'PLUS_FREE_MEDIA_PER_POST, PLUS_PAID_MEDIA_PER_POST, PLUS_FREE_CALL_PARTICIPANTS, PLUS_HQ_STILL_LONG_EDGE, ' +
    'mediaPerPostLimit, mediaSlotsLeft, mediaCountBlocksSend, customEmojiSendAllowed, gifSendAllowed, highQualityAllowed, sendOriginalAllowed, callSizeAllowed };', ctx);
  return ctx.o;
}

test('plus: app.js tables match docs/paid-tier.json', () => {
  const g = loadGates(false);
  assert.deepEqual([...g.PLUS_FREE_EMOJI_GROUPS], tierSpec.freeEmojiGroups);
  assert.deepEqual([...g.PLUS_FREE_PALETTES], tierSpec.freePalettes);
  assert.equal(g.PLUS_FREE_MEDIA_SEC, tierSpec.limits.freeVideoSeconds);
  assert.equal(g.PLUS_FREE_MEDIA_SEC, tierSpec.limits.freeVoiceSeconds);
  assert.equal(g.PLUS_PAID_MEDIA_SEC, tierSpec.limits.paidVideoSeconds);
  assert.equal(g.PLUS_PAID_MEDIA_SEC, tierSpec.limits.paidVoiceSeconds);
  // The palette table is exactly free + paid.
  const ids = [...appSrc.match(/const PALETTES = \{([\s\S]*?)\n\};/)[1].matchAll(/^\s+(\w+): \[/gm)].map((m) => m[1]).sort();
  assert.deepEqual(ids, [...tierSpec.freePalettes, ...tierSpec.paidPalettes].sort());
  // The paid ceiling is today's cap, untouched.
  assert.match(appSrc, /MAX_DURATION_SEC: 900,/);
});

test('plus: free tier locks groups beyond the two free ones, paid palettes and media over 3 minutes', () => {
  const g = loadGates(false);
  assert.equal(g.emojiGroupLocked('Smileys & Emotion'), false);
  assert.equal(g.emojiGroupLocked('People & Body'), false);
  for (const n of ['Animals & Nature', 'Food & Drink', 'Flags']) assert.equal(g.emojiGroupLocked(n), true, n);
  for (const id of tierSpec.freePalettes) assert.equal(g.paletteLocked(id), false, id);
  for (const id of tierSpec.paidPalettes) assert.equal(g.paletteLocked(id), true, id);
  assert.equal(g.mediaCapSec(), 180);
  const split = g.splitEmojiGroups([['Smileys & Emotion', [1]], ['Animals & Nature', [2]], ['People & Body', [3]], ['Flags', [4]]]);
  assert.deepEqual([...split.open.map((x) => x[0])], ['Smileys & Emotion', 'People & Body']);
  assert.deepEqual([...split.locked], ['Animals & Nature', 'Flags']);
});

test('plus: entitled (Plus, grandfathered or license) unlocks everything and the 15-minute cap', () => {
  const g = loadGates(true);
  assert.equal(g.emojiGroupLocked('Flags'), false);
  for (const id of tierSpec.paidPalettes) assert.equal(g.paletteLocked(id), false, id);
  assert.equal(g.mediaCapSec(), 900);
  assert.equal(g.splitEmojiGroups([['Flags', [1]]]).locked.length, 0);
});

test('plus: a browser build holds the same free limits as every other platform; entitlement is only a strict true', () => {
  const web = loadGates(null, true);
  assert.equal(web.plusEntitled(), false);
  assert.equal(web.mediaCapSec(), tierSpec.limits.freeVideoSeconds);
  assert.equal(web.mediaPerPostLimit(), tierSpec.limits.freeMediaPerPost);
  assert.equal(web.callSizeAllowed(tierSpec.limits.freeCallParticipants + 1), false);
  assert.equal(web.emojiGroupLocked('Flags'), true);
  for (const id of tierSpec.paidPalettes) assert.equal(web.paletteLocked(id), true, id);
  for (const allowed of ['customEmojiSendAllowed', 'gifSendAllowed', 'highQualityAllowed', 'sendOriginalAllowed']) assert.equal(web[allowed](), false, allowed);
  const g = loadGates(false);
  g.plusState.entitled = 'yes';
  assert.equal(g.plusEntitled(), false);
  g.plusState.entitled = undefined;
  assert.equal(g.plusEntitled(), false);
});

test('plus: limits for media per post, calls and quality match docs/paid-tier.json', () => {
  const g = loadGates(false);
  assert.equal(g.PLUS_FREE_MEDIA_PER_POST, tierSpec.limits.freeMediaPerPost);
  assert.equal(g.PLUS_PAID_MEDIA_PER_POST, tierSpec.limits.paidMediaPerPost);
  assert.equal(g.PLUS_FREE_CALL_PARTICIPANTS, tierSpec.limits.freeCallParticipants);
  assert.equal(g.PLUS_HQ_STILL_LONG_EDGE, tierSpec.limits.highQualityImageMaxDimension);
});

test('plus: media per post is 10 free / 30 Plus, counted only when ADDING, and an over-cap draft still sends', () => {
  const free = loadGates(false), paid = loadGates(true);
  assert.equal(free.mediaPerPostLimit(), 10);
  assert.equal(paid.mediaPerPostLimit(), 30);
  assert.equal(free.mediaSlotsLeft(0), 10);
  assert.equal(free.mediaSlotsLeft(9), 1);
  assert.equal(free.mediaSlotsLeft(10), 0);
  assert.equal(free.mediaSlotsLeft(25), 0);          // an existing over-cap draft: no negative slots, nothing trimmed
  assert.equal(free.mediaCountBlocksSend(25), false); // and it is never a reason to refuse sending
  assert.equal(paid.mediaSlotsLeft(29), 1);
  assert.equal(paid.mediaCountBlocksSend(60), false);
});

test('plus: custom emoji and GIF sending need Plus unless this install already used them (local flag only)', () => {
  const g = loadGates(false);
  assert.equal(g.customEmojiSendAllowed(), false);
  assert.equal(g.gifSendAllowed(), false);
  g.plusUsed.emoji = true;
  assert.equal(g.customEmojiSendAllowed(), true);
  assert.equal(g.gifSendAllowed(), false);
  g.plusUsed.gif = true;
  assert.equal(g.gifSendAllowed(), true);
  const p = loadGates(true);
  assert.equal(p.customEmojiSendAllowed(), true);
  assert.equal(p.gifSendAllowed(), true);
});

test('plus: higher-quality photos and Also send original are Plus only', () => {
  const free = loadGates(false), paid = loadGates(true);
  assert.equal(free.highQualityAllowed(), false);
  assert.equal(free.sendOriginalAllowed(), false);
  assert.equal(paid.highQualityAllowed(), true);
  assert.equal(paid.sendOriginalAllowed(), true);
});

test('plus: a free device holds up to three people in a call; Plus holds more; nothing is sent about it', () => {
  const free = loadGates(false), paid = loadGates(true);
  assert.equal(free.callSizeAllowed(3), true);
  assert.equal(free.callSizeAllowed(4), false);
  assert.equal(paid.callSizeAllowed(12), true);
  const a = appSrc.indexOf('async function callStart'), b = appSrc.indexOf('async function callHangup');
  assert.ok(a > 0 && b > a);
  // The check reads the local entitlement only; no call frame or invite carries a Plus field.
  assert.doesNotMatch(appSrc.slice(a, b), /plus_status|entitled:/);
});

test('plus: receiving is never gated (rendering custom emoji and Klipy cards has no entitlement check)', () => {
  const a = appSrc.indexOf('function emojiImage'), b = appSrc.indexOf('const EmojiSets');
  if (a > 0 && b > a) assert.doesNotMatch(appSrc.slice(a, b), /plusEntitled|customEmojiSendAllowed|gifSendAllowed|plusGate/);
});

test('plus: entitlement is read only by composer/picker/chooser code, never by receive or display code', () => {
  const readers = [...appSrc.matchAll(/\b(plusEntitled|mediaCapSec|emojiGroupLocked|paletteLocked|splitEmojiGroups)\(/g)].map((m) => m.index);
  const fnAt = (i) => { const pre = appSrc.slice(0, i); const m = [...pre.matchAll(/^(?:async )?function (\w+)/gm)].pop(); return m ? m[1] : '(top)'; };
  const allowed = new Set(['plusEntitled', 'emojiGroupLocked', 'paletteLocked', 'mediaCapSec', 'splitEmojiGroups', 'plusSheet',
    'paletteGroup', 'settingsSheet', 'emojiPicker', 'stopAndSeal', 'voiceNote', 'recordClip', 'optimizeVideoStrippingMetadata']);
  const outside = [...new Set(readers.map(fnAt))].filter((n) => !allowed.has(n));
  // Anything else reading entitlement must be a composer entry point; list it so a new reader is a conscious choice.
  assert.deepEqual(outside.filter((n) => /receive|decode|render|display|wire|sync|relay|push|profile|backup/i.test(n)), []);
});

test('plus: the optional-support note exists, in English and in every locale the file ships', () => {
  const w = loadStrings();
  const en = w.HAVEN_STRINGS_EN.paywall_support_note;
  assert.match(en, /^Haven Plus is completely optional\. Haven is one of more than 24 apps that one person makes as a hobby project, not as a full-time job\. Your support funds new features and the fixes each new device and software update requires\. If you find Haven useful, it is appreciated, and the free app stays free either way\.$/);
  const langs = Object.keys(w.__T);
  assert.equal(langs.length, 6, 'the file ships six translations plus English (export compliance: never fr/zh)');
  for (const lang of langs) assert.ok(w.__T[lang].paywall_support_note && w.__T[lang].paywall_support_note !== en, `${lang} note translated`);
  assert.match(appSrc, /function plusSupportNote\(\)/);
});

test('plus: every new plus_* / paywall string exists in English and every locale', () => {
  const w = loadStrings();
  const keys = Object.keys(w.HAVEN_STRINGS_EN).filter((k) => k.startsWith('plus_') || k.startsWith('paywall_'));
  assert.ok(keys.length >= 30);
  for (const lang of Object.keys(w.__T)) {
    const missing = keys.filter((k) => !(k in w.__T[lang]));
    assert.deepEqual(missing, [], `${lang} lacks plus strings`);
  }
});
