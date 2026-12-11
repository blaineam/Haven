// desktop/ui-test/app.security.test.mjs — what the page hands to the OS or loads from elsewhere:
// external links, song artwork, invite links, and what a browser session leaves behind.
import test from 'node:test';
import assert from 'node:assert/strict';
import { boot, tab, click } from './uiharness.mjs';

test('links: only https, mailto and loopback http are handed to the OS', async () => {
  const { app } = await boot();
  const ok = (u) => app.ev(`safeExternalUrl(${JSON.stringify(u)})`);
  assert.equal(ok('https://example.com/x'), 'https://example.com/x');
  assert.equal(ok('example.com/x'), 'https://example.com/x', 'a bare host reads as https');
  assert.equal(ok('mailto:someone@example.com'), 'mailto:someone@example.com');
  assert.equal(ok('http://127.0.0.1:8674/app/'), 'http://127.0.0.1:8674/app/');
  for (const bad of ['javascript:alert(1)', 'JaVaScRiPt:alert(1)', 'file:///etc/passwd', 'data:text/html,x', 'http://example.com/',
    'smb://host/share', 'ms-settings:', 'vbscript:x', ' javascript:x', 'https://ex\nample.com', '', null]) {
    assert.equal(ok(bad), null, String(bad));
  }
  const before = app.opened.length;
  app.ev('openExternal("javascript:alert(1)")');
  app.ev('openExternal("file:///etc/passwd")');
  assert.equal(app.opened.length, before, 'a refused link opens nothing');
  app.ev('openExternal("https://example.com/")');
  assert.equal(app.opened.at(-1), 'https://example.com/');
});

test('profile: a link that is not a web address is shown as text, not as a button', async () => {
  const { app } = await boot({ state: { profile: { name: 'Ada', bio: '', link: 'javascript:alert(1)', emoji: '', avatar: '' } } });
  await tab(app, 'you');
  assert.equal(app.q('#view-you .profile-link'), null);
  assert.match(app.q('#view-you').textContent, /javascript:alert\(1\)/);
  const good = await boot({ state: { profile: { name: 'Ada', bio: '', link: 'ada.example', emoji: '', avatar: '' } } });
  await tab(good.app, 'you');
  good.app.q('#view-you .profile-link').click();
  await good.app.settle();
  assert.equal(good.app.opened.at(-1), 'https://ada.example');
});

test('songs: artwork loads only from Apple\'s catalog image hosts over https', async () => {
  const { app } = await boot();
  const art = (u) => app.ev(`musicArtwork({ artwork_url: ${JSON.stringify(u)} })`);
  assert.equal(art('https://is1-ssl.mzstatic.com/image/a.jpg'), 'https://is1-ssl.mzstatic.com/image/a.jpg');
  for (const bad of ['http://is1-ssl.mzstatic.com/a.jpg', 'https://mzstatic.com.evil.example/a.jpg', 'https://evil.example/a.jpg',
    'https://user@is1.mzstatic.com/a.jpg', 'https://is1.mzstatic.com:8443/a.jpg', 'data:image/png;base64,AA', 'start:1;https://evil.example/a.jpg']) {
    assert.equal(art(bad), '', bad);
  }
});

test('web, public computer: personal notes stay in this tab\'s sessionStorage, not localStorage', async () => {
  const { app } = await boot({ host: { web: true, site: '' } });
  app.ev('Pins.toggle("dm:x-y"); CircleNick.set("c1", "Family"); Hidden.hide("p1"); EmojiStore.record("🙂")');
  for (const k of ['haven-dm-pinned', 'haven-circle-nick', 'haven-hidden', 'haven-emoji-freq']) {
    assert.equal(app.localStorage.getItem(k), null, `${k} not in localStorage`);
    assert.ok(app.sessionStorage.getItem(k), `${k} in sessionStorage`);
  }
});

test('web, "my computer" and desktop: personal notes stay in localStorage', async () => {
  const web = await boot({ host: { web: true, site: '' }, local: { 'haven.web.mode': 'persist' } });
  web.app.ev('Hidden.hide("p1")');
  assert.ok(web.app.localStorage.getItem('haven-hidden'));
  const desk = await boot();
  desk.app.ev('Hidden.hide("p2")');
  assert.ok(desk.app.localStorage.getItem('haven-hidden'));
  assert.equal(desk.app.sessionStorage.getItem('haven-hidden'), null);
});

// ── haven:// invite links: nothing happens until the person confirms ─────────────────────────
const PEER = 'c'.repeat(64);
const pv = (over = {}) => ({ id_hex: PEER, verification_hex: 'ab', safety_words: ['fox', 'moss', 'tide', 'wren'], display_name: null,
  is_self: false, is_contact: false, is_blocked: false, is_removed: false, is_removed_or_blocked: false, has_invite_ticket: false, ...over });
const sheetBtn = (app, re) => [...app.qa('#modal-root .modal-foot button')].find((b) => re.test(b.textContent));
const inviteApp = (preview) => boot({ be: {
  preview_link: ({ uri }) => (uri.startsWith('haven://invite') ? preview : null),
  connect_by_link: ({ confirmed }) => !!confirmed,
  take_deep_links: ['haven://invite#abc.def'],
} });

test('an invite link from the OS opens a confirm sheet and connects nothing by itself', async () => {
  const { app } = await inviteApp(pv({ display_name: 'Bo' }));
  const text = app.q('#modal-root').textContent;
  assert.match(text, /Connect with Bo\?/);
  assert.match(text, /fox.*moss.*tide.*wren/s, 'the safety words to compare');
  assert.match(text, /safety words/i);
  assert.equal(app.calls.filter((c) => c.cmd === 'connect_by_link').length, 0, 'no side effect before Connect');
  await click(app, sheetBtn(app, /^Connect$/));
  const call = app.calls.filter((c) => c.cmd === 'connect_by_link');
  assert.equal(call.length, 1);
  assert.equal(call[0].args.confirmed, true);
  assert.equal(call[0].args.uri, 'haven://invite#abc.def');
});

test('Cancel, Esc or the close button connect nothing', async () => {
  const a = await inviteApp(pv());
  assert.match(a.app.q('#modal-root').textContent, /Connect with this person\?/);
  await click(a.app, sheetBtn(a.app, /^Cancel$/));
  assert.equal(a.app.q('#modal-root').children.length, 0);
  const b = await inviteApp(pv());
  await b.app.winEvent('keydown', { key: 'Escape' });
  assert.equal(b.app.q('#modal-root').children.length, 0);
  const c = await inviteApp(pv());
  await click(c.app, '#modal-root .modal-head button');
  for (const { app } of [a, b, c]) assert.equal(app.calls.filter((x) => x.cmd === 'connect_by_link').length, 0);
});

test('someone removed before is named as such; connecting is still the person\'s choice', async () => {
  const { app } = await inviteApp(pv({ is_removed: true, is_removed_or_blocked: true }));
  assert.match(app.q('#modal-root [role="alert"]').textContent, /removed this person before/);
  await click(app, sheetBtn(app, /^Connect$/));
  assert.equal(lastCallOf(app, 'connect_by_link').args.confirmed, true);
});

test('a blocked person is named as such, and connecting means unblocking first', async () => {
  const { app } = await inviteApp(pv({ is_blocked: true, is_removed_or_blocked: true }));
  assert.match(app.q('#modal-root [role="alert"]').textContent, /blocked this person/);
  assert.equal(sheetBtn(app, /^Connect$/), undefined, 'no plain Connect for a blocked person');
  await click(app, sheetBtn(app, /Unblock and connect/));
  const cmds = app.calls.map((c) => c.cmd).filter((c) => c === 'unblock' || c === 'connect_by_link');
  assert.deepEqual(cmds, ['unblock', 'connect_by_link'], 'unblock, then connect');
});

test('your own link says so and opens nothing', async () => {
  const { app } = await inviteApp(pv({ is_self: true }));
  assert.equal(app.q('#modal-root').children.length, 0);
  assert.match(app.q('#toast').textContent, /your own link/);
});

function lastCallOf(app, cmd) { return app.calls.filter((c) => c.cmd === cmd).at(-1); }

test('songs: a song link opens only a music service over https, never a local or look-alike address', async () => {
  const { app } = await boot();
  const link = (id) => app.ev(`musicLink({ catalog_id: ${JSON.stringify(id)}, title: "Hello", artist: "Adele" })`);
  assert.equal(link('https://music.apple.com/us/song/x/1'), 'https://music.apple.com/us/song/x/1');
  assert.equal(link('https://open.spotify.com/track/abc'), 'https://open.spotify.com/track/abc');
  for (const bad of ['http://localhost:8080/admin', 'http://127.0.0.1:8674/x', 'https://evil.example/phish',
    'https://music.apple.com.evil.example/x', 'https://user@music.apple.com/x', 'https://music.apple.com:8443/x',
    'http://music.apple.com/x', 'javascript:alert(1)']) {
    assert.equal(link(bad), 'https://music.apple.com/search?term=Hello%20Adele', bad);
  }
});

test('relays: an announced endpoint is https and never loopback or link-local', async () => {
  const { app } = await boot();
  const ok = (u) => app.ev(`isAnnouncedRelayUrl(${JSON.stringify(u)})`);
  assert.equal(ok('https://relay.example.org:8443'), true);
  for (const bad of ['http://relay.example.org', 'http://192.168.1.5:8674', 'ftp://x.example', 'https://127.0.0.1:1', 'https://localhost/',
    'https://[::1]:1', 'https://169.254.1.1/', 'https://[fe80::1]/', 'not a url', '']) {
    assert.equal(ok(bad), false, bad);
  }
  app.ev('window.__havenFabricDerp = ["http://derp.example.org"]');
  assert.equal(app.ev('fabricPublicBase()'), '');
  app.ev('window.__havenFabricDerp = ["https://derp.example.org/"]');
  assert.equal(app.ev('fabricPublicBase()'), 'https://derp.example.org');
});

// ── the content-security policy: what it allows, pinned ──────────────────────────────────────────
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
const repo = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const directives = (csp) => Object.fromEntries(csp.split(';').map((d) => d.trim()).filter(Boolean).map((d) => { const [k, ...v] = d.split(/\s+/); return [k, v]; }));
const KLIPY_IMG = ['https://static.klipy.com', 'https://static1.klipy.com', 'https://static2.klipy.com'];

test('CSP: the desktop policy is the old one plus exactly the Klipy hosts (img-src: 3 static hosts, connect-src: the API)', () => {
  const conf = JSON.parse(readFileSync(join(repo, 'desktop/src-tauri/tauri.conf.json'), 'utf8'));
  const csp = directives(conf.app.security.csp);
  // Why these and nothing else: a Klipy GIF is an <img> pointed at the sender's link (validated to the
  // three static hosts by ui/klipy.js) and the search is a client-side fetch to Klipy's API (docs/KLIPY-GIFS.md).
  // Anything broader (a wildcard, https:, another host, script/frame/media) would be a loosening.
  assert.deepEqual(csp['img-src'], ["'self'", 'asset:', 'http://asset.localhost', 'data:', 'blob:', 'https://*.mzstatic.com', ...KLIPY_IMG]);
  assert.deepEqual(csp['connect-src'], ["'self'", 'ipc:', 'http://ipc.localhost', 'wss:', 'https://api.klipy.com']);
  // Everything else is untouched.
  assert.deepEqual(csp['default-src'], ["'self'"]);
  assert.deepEqual(csp['script-src'], ["'self'"]);
  assert.deepEqual(csp['style-src'], ["'self'", "'unsafe-inline'"]);
  assert.deepEqual(csp['media-src'], ["'self'", 'data:', 'blob:', 'mediastream:', 'https://*.itunes.apple.com', 'https://*.mzstatic.com']);
  for (const d of ['object-src', 'base-uri', 'form-action', 'frame-src']) assert.deepEqual(csp[d], ["'none'"], d);
  assert.deepEqual(Object.keys(csp).sort(), ['base-uri', 'connect-src', 'default-src', 'form-action', 'frame-src', 'img-src', 'media-src', 'object-src', 'script-src', 'style-src']);
  assert.ok(![...csp['img-src'], ...csp['connect-src']].some((s) => /klipy/.test(s) && !(KLIPY_IMG.includes(s) || s === 'https://api.klipy.com')));
});

test('CSP: the browser client allows the same three image hosts and nothing more for images', () => {
  const csp = directives(readFileSync(join(repo, 'web-client/csp.txt'), 'utf8').trim());
  assert.deepEqual(csp['img-src'], ["'self'", 'blob:', 'data:', 'https://*.mzstatic.com', ...KLIPY_IMG]);
  assert.deepEqual(csp['script-src'], ["'self'", "'wasm-unsafe-eval'"]);
});

test('klipy.js is pure: no network, storage, DOM or eval', () => {
  const src = readFileSync(join(repo, 'desktop/ui/klipy.js'), 'utf8').replace(/\/\/.*$/gm, '');
  assert.doesNotMatch(src, /\b(fetch|XMLHttpRequest|WebSocket|localStorage|sessionStorage|document|eval|Function|innerHTML|import)\b\s*[(.\[]?/);
});
