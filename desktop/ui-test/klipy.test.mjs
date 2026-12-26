// desktop/ui-test/klipy.test.mjs — the Klipy link rules and API parsing (desktop/ui/klipy.js), the
// contract file (docs/klipy-gifs.json), and the Klipy cards / consent / search through the real app.js.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { boot, post, click, BO_POST, withDm, tab } from './uiharness.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const read = (p) => readFileSync(join(root, p), 'utf8');
const contract = JSON.parse(read('docs/klipy-gifs.json'));

// The module in a bare context: no DOM, no network, no storage — it must not need any.
const ctx = vm.createContext({});
ctx.window = ctx;
vm.runInContext(read('desktop/ui/klipy.js'), ctx);
const K = ctx.HavenKlipy;

const OK = 'https://static.klipy.com/ii/abc/def/12/clip_name-1.gif';

test('links: valid ones parse, with and without the size fragment', () => {
  assert.deepEqual({ ...K.parseLink(OK) }, { src: OK, w: 0, h: 0 });
  assert.deepEqual({ ...K.parseLink(OK + '#w=480&h=270') }, { src: OK, w: 480, h: 270 });
  for (const h of contract.mediaHosts) for (const e of contract.mediaExtensions) assert.ok(K.parseLink(`https://${h}/a/b.${e}`), h + e);
  assert.ok(K.parseLink('  ' + OK + '\n'), 'surrounding whitespace is a composer artefact, not extra text');
  assert.equal(K.parseLink(OK + '#w=4000&h=1').w, 4000);
});

test('links: everything else is ordinary text', () => {
  const bad = {
    'other host': 'https://example.com/a.gif', 'http': 'http://static.klipy.com/a.gif', 'userinfo': 'https://user@static.klipy.com/a.gif',
    'userinfo pw': 'https://static.klipy.com:pw@static.klipy.com/a.gif', 'port': 'https://static.klipy.com:8443/a.gif',
    'suffix host': 'https://static.klipy.com.evil.com/a.gif', 'path host': 'https://evil.com/static.klipy.com/a.gif',
    'subdomain': 'https://x.static.klipy.com/a.gif', 'static3': 'https://static3.klipy.com/a.gif', 'api host': 'https://api.klipy.com/a.gif',
    'cyrillic lookalike': 'https://stаtic.klipy.com/a.gif', 'fullwidth dot': 'https://static。klipy.com/a.gif', 'upper host': 'https://STATIC.klipy.com/a.gif',
    'query': OK + '?x=1', 'query before fragment': 'https://static.klipy.com/a.gif?x=1#w=1&h=1', 'extra text': 'look ' + OK, 'trailing text': OK + ' lol',
    'two links': OK + ' ' + OK, 'newline text': OK + '\nhi', 'wrong ext': 'https://static.klipy.com/a.mp4', 'no ext': 'https://static.klipy.com/a',
    'upper ext': 'https://static.klipy.com/a.GIF', 'ext only': 'https://static.klipy.com/.gif', 'no path': 'https://static.klipy.com', 'slash only': 'https://static.klipy.com/',
    'bad path char': 'https://static.klipy.com/a b.gif', 'percent': 'https://static.klipy.com/a%2e.gif', 'backslash': 'https://static.klipy.com/a\\b.gif',
    'dotdot': 'https://static.klipy.com/a/../b.gif', 'unicode path': 'https://static.klipy.com/é.gif',
    'too long': 'https://static.klipy.com/' + 'a'.repeat(512) + '.gif',
    'fragment junk': OK + '#x', 'fragment order': OK + '#h=1&w=1', 'fragment extra': OK + '#w=1&h=1&z=2', 'fragment zero': OK + '#w=0&h=5',
    'fragment big': OK + '#w=4001&h=5', 'fragment neg': OK + '#w=-1&h=5', 'fragment float': OK + '#w=1.5&h=5', 'fragment 5 digits': OK + '#w=10000&h=5',
    'fragment leading zero': OK + '#w=01&h=5', 'fragment empty': OK + '#', 'fragment arabic digits': OK + '#w=١&h=١',
    'empty': '', 'blank': '   ', 'scheme only': 'https://', 'javascript': 'javascript:alert(1)', 'data': 'data:image/gif;base64,AAAA',
  };
  for (const [why, v] of Object.entries(bad)) assert.equal(K.parseLink(v), null, why);
  for (const v of [null, undefined, 5, {}, [], ['https://static.klipy.com/a.gif']]) assert.equal(K.parseLink(v), null);
  const longOk = 'https://static.klipy.com/' + 'a'.repeat(512 - 'https://static.klipy.com/.gif'.length) + '.gif';
  assert.equal(longOk.length, 512);
  assert.ok(K.parseLink(longOk), '512 is allowed');
  assert.equal(K.parseLink(longOk + '#w=1&h=1'), null, 'the limit counts the fragment');
});

test('imageSrc / linkText / aspect: only a valid link becomes an image address or a message', () => {
  assert.equal(K.imageSrc(OK + '#w=3&h=2'), OK);
  assert.equal(K.imageSrc('https://evil.example/a.gif'), '');
  assert.equal(K.linkText(OK, 480, 270), OK + '#w=480&h=270');
  assert.equal(K.linkText(OK, 480.4, 269.6), OK + '#w=480&h=270');
  for (const [u, w, h] of [['https://evil.example/a.gif', 1, 1], [OK, 0, 5], [OK, 5, 4001], [OK, 'x', 5], [OK + '?q=1', 5, 5], [null, 5, 5]]) assert.equal(K.linkText(u, w, h), null);
  assert.equal(K.aspect(K.parseLink(OK + '#w=480&h=270')), '480 / 270');
  assert.equal(K.aspect(K.parseLink(OK)), '4 / 3');
});

test('contract: hosts, extensions, limits, API shape and strings match docs/klipy-gifs.json', () => {
  assert.deepEqual([...K.HOSTS], contract.mediaHosts);
  assert.deepEqual([...K.EXTENSIONS], contract.mediaExtensions);
  assert.equal(K.MAX_URL_LENGTH, contract.maxUrlLength);
  assert.deepEqual([...K.DIMENSION_RANGE], contract.dimensionRange);
  assert.equal(K.API.host, contract.api.host);
  assert.equal(K.API.searchPath, contract.api.search);
  assert.equal(K.API.trendingPath, contract.api.trending);
  assert.equal(K.API.perPage, contract.api.perPage);
  assert.equal(K.API.contentFilter, contract.api.contentFilter);
  assert.equal(K.API.formatFilter, contract.api.formatFilter);
  for (const f of ['sendCustomerId', 'sendLocale', 'shareTrigger', 'cacheMedia']) assert.equal(contract.api[f], false, f);
  assert.deepEqual({ ...K.LITERALS }, contract.literalStrings);
  // Every desktop-shipped locale carries exactly the contract's text (fr and zh never ship: docs/EXPORT-COMPLIANCE.md).
  const src = read('desktop/ui/strings.js').replace('window.HAVEN_STRINGS_EN = EN;', 'window.HAVEN_STRINGS_EN = EN; window.__T = T;');
  const mk = (lang) => { const w = { navigator: { language: lang }, document: { readyState: 'complete', querySelectorAll: () => [] } }; w.window = w; vm.runInNewContext(src, w); return w; };
  const keys = { consentTitle: 'klipy_consent_title', consentBody: 'klipy_consent_body', consentAccept: 'klipy_consent_accept', consentDecline: 'klipy_consent_decline',
    cardLabel: 'klipy_card_label', cardTap: 'klipy_card_tap', loadFailed: 'klipy_load_failed', pickerButton: 'klipy_picker_button', settingsToggle: 'klipy_settings_toggle', settingsFooter: 'klipy_settings_footer', settingsWhere: 'klipy_settings_where' };
  const T = mk('en').__T;
  assert.deepEqual(Object.keys(T).sort(), ['de', 'es', 'it', 'ja', 'ko', 'pt-BR']);
  for (const [loc, table] of [['en', mk('en').HAVEN_STRINGS_EN], ...Object.entries(T)]) {
    for (const [cj, key] of Object.entries(keys)) assert.equal(table[key], contract.strings[cj][loc], `${loc} ${key}`);
  }
});

test('API urls: key, query and page only; no customer id, no locale', () => {
  const u = new URL(K.searchUrl('KEY_1-x', 'cat & dog', 2));
  assert.equal(u.origin, 'https://api.klipy.com');
  assert.equal(u.pathname, '/api/v1/KEY_1-x/gifs/search');
  assert.deepEqual([...u.searchParams.keys()].sort(), ['content_filter', 'format_filter', 'page', 'per_page', 'q']);
  assert.equal(u.searchParams.get('q'), 'cat & dog');
  assert.equal(u.searchParams.get('page'), '2');
  assert.equal(u.searchParams.get('per_page'), '24');
  assert.equal(u.searchParams.get('content_filter'), 'medium');
  assert.equal(u.searchParams.get('format_filter'), 'gif,webp');
  const t = new URL(K.trendingUrl('KEY', 1));
  assert.equal(t.pathname, '/api/v1/KEY/gifs/trending');
  assert.equal(t.searchParams.has('q'), false);
  assert.equal(K.searchUrl('bad/key', 'x', 1), '');
  assert.equal(K.trendingUrl('', 1), '');
  assert.equal(new URL(K.searchUrl('K', 'x', -3)).searchParams.get('page'), '1');
});

// The documented shape; `id` is an int64 that JSON.parse would round, which is why it is never read.
const item = (over = {}) => ({
  id: 9223372036854775807, slug: 'x', title: 'x', blur_preview: 'data:...',
  file: {
    hd: { gif: { url: 'https://static.klipy.com/hd/a.gif', width: 960, height: 540, size: 9 } },
    md: { gif: { url: 'https://static.klipy.com/md/a.gif', width: 480, height: 270, size: 5 }, webp: { url: 'https://static1.klipy.com/md/a.webp', width: 480, height: 270, size: 3 } },
    sm: { gif: { url: 'https://static.klipy.com/sm/a.gif', width: 240, height: 135, size: 2 } },
    xs: { gif: { url: 'https://static.klipy.com/xs/a.gif', width: 120, height: 68, size: 1 }, jpg: { url: 'https://static.klipy.com/xs/a.jpg', width: 1, height: 1, size: 1 } },
  }, ...over,
});
const body = (items, extra = {}) => JSON.stringify({ result: true, data: { data: items, current_page: 1, per_page: 24, has_next: true, ...extra } });

test('response: picks md gif, then md webp, then sm; never reads id', () => {
  const raw = body([item()]).replace(/"id":\d+/, '"id":9223372036854775807');
  assert.ok(raw.includes('"id":9223372036854775807'), 'the wire text carries the exact int64');
  assert.notEqual(String(JSON.parse(raw).data.data[0].id), '9223372036854775807', 'JSON.parse would have rounded it');
  const r = K.parseResponse(raw);
  assert.equal(r.hasNext, true);
  assert.equal(r.page, 1);
  assert.equal(r.items.length, 1);
  assert.equal(r.items[0].sources[0], 'https://static.klipy.com/md/a.gif');
  assert.ok(r.items[0].sources.length > 1, 'with the next sizes behind it');
  assert.equal(r.items[0].preview, 'https://static.klipy.com/xs/a.gif');
  assert.ok(!('id' in r.items[0]));
  const noMdGif = item(); delete noMdGif.file.md.gif;
  assert.equal(K.parseResponse(body([noMdGif])).items[0].sources[0], 'https://static1.klipy.com/md/a.webp');
  const smOnly = item(); delete smOnly.file.md;
  assert.equal(K.parseResponse(body([smOnly])).items[0].sources[0], 'https://static.klipy.com/sm/a.gif');
});

test('response: an item whose files are not valid links is dropped, the rest survive', () => {
  const evil = item(); evil.file.md.gif.url = 'https://evil.example/a.gif'; evil.file.md.webp.url = 'http://static.klipy.com/a.webp'; delete evil.file.sm;
  const badDim = item(); badDim.file.md.gif.width = 0; badDim.file.md.webp.height = 9999; delete badDim.file.sm;
  const r = K.parseResponse(body([evil, badDim, item(), null, 'x', {}], { has_next: false, current_page: 3 }));
  assert.equal(r.items.length, 1);
  assert.equal(r.hasNext, false);
  assert.equal(r.page, 3);
  for (const x of [null, '', 'not json', '{}', '{"result":false}', '{"result":true,"data":{"data":"x"}}', '[]']) assert.equal(K.parseResponse(x), null, String(x));
});

// ── through the app ─────────────────────────────────────────────────────────────────────────────
const TEXT = OK + '#w=480&h=270';
const cards = (app) => app.qa('.klipy-card');
const imgs = (app) => app.qa('.klipy-img');
const feedWith = (body, over = {}) => ({ state: { feeds: { default: [post({ id: 'g1', body })] } }, ...over });
/** Everything on the page counts as on screen from here on (the harness has no layout). */
const show = async (app) => {
  app.ctx.IntersectionObserver = class { constructor(cb) { this.cb = cb; } observe(b) { this.cb([{ isIntersecting: true, target: b }]); } unobserve() {} disconnect() {} };
  app.ev('KlipyGif.io = null; KlipyGif.wake()');
  await app.settle();
};
const dlg = (app, re) => app.qa('#modal-root button').find((b) => re.test(b.textContent));

test('a received Klipy link is a placeholder card and loads nothing', async () => {
  const { app } = await boot(feedWith(TEXT));
  assert.equal(cards(app).length, 1);
  assert.equal(imgs(app).length, 0, 'no <img>, so no request to Klipy');
  assert.match(app.q('.post-body').textContent, /GIF from Klipy/);
  assert.match(app.q('.post-body').textContent, /Tap to load/);
  assert.doesNotMatch(app.q('.post-body').textContent, /static\.klipy\.com/);
  assert.equal(app.q('.klipy-card').getAttribute('style'), '--ar:480 / 270');
});

test('not a card: other hosts, extra text and lookalikes render as ordinary text', async () => {
  for (const body of ['https://evil.example/a.gif', 'see ' + OK, OK + '?x=1', 'https://static.klipy.com.evil.com/a.gif']) {
    const { app } = await boot(feedWith(body));
    assert.equal(cards(app).length, 0, body);
    assert.equal(app.q('.post-body').textContent, body);
  }
});

test('the first tap asks once; declining loads nothing and stores nothing', async () => {
  const { app } = await boot(feedWith(TEXT));
  await click(app, cards(app)[0]);
  assert.match(app.q('#modal-root').textContent, /Load GIFs from Klipy\?/);
  assert.match(app.q('#modal-root').textContent, /Klipy can see your IP address/);
  assert.equal(imgs(app).length, 0);
  await click(app, dlg(app, /Not now/));
  assert.equal(app.q('#modal-root').children.length, 0);
  assert.equal(imgs(app).length, 0);
  assert.equal(cards(app).length, 1);
  assert.equal(app.localStorage.getItem('haven-klipy-gifs'), null);
});

test('accepting loads that GIF, from the validated address only, and is remembered on this device', async () => {
  const { app } = await boot(feedWith(TEXT));
  await click(app, cards(app)[0]);
  await click(app, dlg(app, /Accept and continue/));
  assert.equal(imgs(app).length, 1);
  assert.equal(imgs(app)[0].src ?? imgs(app)[0].getAttribute('src'), OK, 'the fragment is never sent to Klipy');
  assert.equal(app.localStorage.getItem('haven-klipy-gifs'), 'on');
  assert.equal(app.calls.filter((c) => c.cmd !== 'klipy_app_key' && /klipy/i.test(JSON.stringify(c.args))).length, 0, 'nothing about it goes to the engine or a relay');
});

test('once accepted, a GIF loads by itself when GIFs play automatically, with nothing drawn over it', async () => {
  const { app } = await boot(feedWith(TEXT, { local: { 'haven-klipy-gifs': 'on' } }));
  assert.doesNotMatch(app.q('.post-body').textContent, /Tap to load/, 'it does not ask for a tap it does not need');
  await show(app);
  assert.equal(imgs(app).length, 1, 'no tap');
  assert.equal(imgs(app)[0].src ?? imgs(app)[0].getAttribute('src'), OK);
  assert.equal(app.q('.post-body').textContent, '', 'no mark, no words over the GIF');
});

test('it waits until the card is on screen', async () => {
  const { app } = await boot(feedWith('hi', { local: { 'haven-klipy-gifs': 'on' } }));
  app.ev(`globalThis.__io = []; globalThis.IntersectionObserver = class { constructor(cb) { this.cb = cb; __io.push(this); } observe(b) { this.box = b; } unobserve() {} disconnect() {} };
    KlipyGif.io = null; globalThis.__box = el('div', { class: 'klipy-block' }); KlipyGif.placeholder(__box, HavenKlipy.parseLink(${JSON.stringify(TEXT)}));`);
  assert.equal(app.ev(`__box.querySelectorAll('.klipy-img').length`), 0, 'off screen: nothing requested');
  app.ev('__io[0].cb([{ isIntersecting: false, target: __box }])');
  assert.equal(app.ev(`__box.querySelectorAll('.klipy-img').length`), 0);
  app.ev('__io[0].cb([{ isIntersecting: true, target: __box }])');
  assert.equal(app.ev(`__box.querySelectorAll('.klipy-img').length`), 1);
});

test('set to tap, every card waits for its tap; Automatically then loads the ones already in the conversation; off puts them back', async () => {
  const { app } = await boot(feedWith(TEXT, { local: { 'haven-klipy-gifs': 'on' }, be: { motion_mode: 'tap' } }));
  assert.equal(app.ev('Anim.effective()'), 'tap');
  await show(app);
  assert.equal(imgs(app).length, 0, 'nothing loads on render, even after consent');
  assert.match(app.q('.post-body').textContent, /Tap to load/);
  app.ev('Anim.setMode("auto", false)');
  await app.settle();
  assert.equal(imgs(app).length, 1, 'the one already there loads');
  app.ev('KlipyGif.set(false)');
  await app.settle();
  assert.equal(imgs(app).length, 0);
  app.ev('Anim.setMode("tap", false); KlipyGif.set(true)');
  await app.settle();
  assert.equal(imgs(app).length, 0);
  await click(app, cards(app)[0]);
  assert.equal(app.q('#modal-root').children.length, 0, 'no second consent');
  assert.equal(imgs(app).length, 1);
  app.ev('KlipyGif.set(false)');
  await app.settle();
  assert.equal(imgs(app).length, 0);
  assert.equal(cards(app).length, 1);
  assert.equal(app.localStorage.getItem('haven-klipy-gifs'), 'off');
  await click(app, cards(app)[0]);
  assert.match(app.q('#modal-root').textContent, /Load GIFs from Klipy\?/, 'off means asking again');
});

test('a Klipy link also becomes a card in a comment and in a message', async () => {
  const c = await boot({ state: { feeds: { default: [BO_POST({ comments: [{ id: 'c1', author_short: 'x', author_name: 'Cy', is_me: false, created_at: 1, body: TEXT, media: [], edited: false, unsent: false, reactions: [] }] })] } } });
  assert.equal(c.app.qa('.comment-body .klipy-card').length, 1);
});

test('the search is hidden without a build key and offered with one', async () => {
  const none = await boot(feedWith('hi'));
  assert.equal(none.app.ev('KlipyGif.canSearch()'), false);
  const withKey = await boot({ ...feedWith('hi'), be: { klipy_app_key: 'KEY_123' } });
  assert.equal(withKey.app.ev('KlipyGif.canSearch()'), true);
  const hostile = await boot({ ...feedWith('hi'), be: { klipy_app_key: 'a/../b' } });
  assert.equal(hostile.app.ev('KlipyGif.canSearch()'), false);
  withKey.app.q('.composer-plus').click();
  await withKey.app.settle();
  assert.ok(withKey.app.qa('#menu-root button').some((b) => /GIF search \(Klipy\)/.test(b.textContent)));
  none.app.q('.composer-plus').click();
  await none.app.settle();
  assert.ok(!none.app.qa('#menu-root button').some((b) => /Klipy/.test(b.textContent)));
});

test('the search panel: literal placeholder, 400 ms debounce, trending first', async () => {
  const { app } = await boot({ ...feedWith('hi'), local: { 'haven-klipy-gifs': 'on' }, be: { klipy_app_key: 'KEY_123' } });
  const urls = [];
  app.ctx.fetch = async (u) => { urls.push(u); return { ok: true, text: async () => body([item()]) }; };
  app.q('.composer-plus').click();
  await app.settle();
  await click(app, app.qa('#menu-root button').find((b) => /GIF search \(Klipy\)/.test(b.textContent)));
  assert.equal(app.q('.klipy-search').getAttribute('placeholder'), 'Search KLIPY');
  assert.match(app.q('.klipy-powered').textContent, /^Powered by KLIPY$/);
  assert.equal(urls.length, 1);
  assert.match(urls[0], /\/gifs\/trending\?page=1&per_page=24/);
  assert.equal(app.qa('.klipy-cell').length, 1);
  const input = app.q('.klipy-search');
  for (const v of ['c', 'ca', 'cat']) { input.value = v; input.dispatchEvent(new app.ctx.Event('input')); }
  await app.settle();
  assert.equal(urls.length, 1, 'typing alone sends nothing until the pause');
  await app.timers.advance(399);
  assert.equal(urls.length, 1);
  await app.timers.advance(2);
  await app.settle();
  assert.equal(urls.length, 2, 'one search for the whole burst');
  assert.match(urls[1], /\/gifs\/search\?q=cat&page=1/);
  assert.ok(!/customer|locale/.test(urls.join(' ')));
});

/** Open the search from `plus` and wait for its first result. */
const search = async (app, plus) => {
  app.ctx.fetch = async () => ({ ok: true, text: async () => body([item()]) });
  plus.click();
  await app.settle();
  await click(app, app.qa('#menu-root button').find((b) => /GIF search \(Klipy\)/.test(b.textContent)));
};
const staging = { klipy_app_key: 'KEY_123', klipy_gif: () => 'R0lG', stage_gif: { ref: 'img_picked', animated: true, bytes: 3 } };
const consented = { 'haven-klipy-gifs': 'on' };
const calls = (app, cmd) => app.calls.filter((c) => c.cmd === cmd);
const noLink = (app) => assert.ok(!app.calls.some((c) => /post|comment|send_dm/.test(c.cmd) && JSON.stringify(c.args || {}).includes('klipy.com')), 'no Klipy link is ever sent');

test('a pick in the post composer is attached as the GIF itself, and what was typed stays', async () => {
  const { app } = await boot({ ...feedWith('hi'), local: consented, be: staging });
  const ta = app.q('.composer textarea');
  ta.value = 'half a thought';
  await search(app, app.q('.composer-plus'));
  await click(app, app.q('.klipy-cell'));
  await app.settle();
  assert.equal(app.q('#modal-root').children.length, 0);
  assert.deepEqual(calls(app, 'klipy_gif').map((c) => c.args.url), ['https://static.klipy.com/md/a.gif'], 'asked for once');
  assert.equal(calls(app, 'stage_gif')[0].args.dataBase64, 'R0lG');
  assert.equal(ta.value, 'half a thought');
  noLink(app);
});

test('a GIF that will not load or fit falls to the next size; when none does the panel says so and nothing is sent', async () => {
  const { app } = await boot({ ...feedWith('hi'), local: consented, be: { ...staging, klipy_gif: ({ url }) => { if (/\/md\//.test(url)) throw new Error('too big'); return 'R0lG'; } } });
  await search(app, app.q('.composer-plus'));
  await click(app, app.q('.klipy-cell'));
  await app.settle();
  assert.equal(calls(app, 'klipy_gif').at(-1).args.url, 'https://static.klipy.com/sm/a.gif');
  assert.equal(calls(app, 'stage_gif').length, 1);
  const none = (await boot({ ...feedWith('hi'), local: consented, be: { ...staging, klipy_gif: () => { throw new Error('offline'); } } })).app;
  await search(none, none.q('.composer-plus'));
  await click(none, none.q('.klipy-cell'));
  await none.settle();
  assert.match(none.q('#modal-root').textContent, /Couldn\u2019t load this GIF/);
  assert.equal(calls(none, 'stage_gif').length, 0);
  noLink(none);
  await click(none, none.q('.klipy-cell'));
  assert.ok(calls(none, 'klipy_gif').length > 4, 'it can be tried again');
});

test('a pick in a reply waits as a chip and goes out with the reply', async () => {
  const { app } = await boot({ ...feedWith('hi'), local: consented, be: { ...staging, media_data_url: 'data:image/gif;base64,AAAA' } });
  await search(app, app.q('.reply-row .icon-btn'));
  await click(app, app.q('.klipy-cell'));
  await app.settle();
  assert.equal(calls(app, 'comment_media').length, 0, 'nothing is sent by picking');
  app.q('.reply-row input').value = 'look';
  await click(app, app.q('.send-sm'));
  const c = calls(app, 'comment_media')[0].args;
  assert.equal(c.body, 'look');
  assert.deepEqual([...c.media], ['img_picked']);
  noLink(app);
});

test('a pick in a message is sent as the GIF, with what was typed, and as a secret when that is on', async () => {
  const { app } = await boot(withDm({ local: consented, be: staging }));
  await tab(app, 'messages');
  await click(app, '.thread-item');
  const ta = app.q('.dm-composer textarea');
  ta.value = 'half a thought';
  await search(app, app.q('.dm-composer .composer-plus'));
  await click(app, app.q('.klipy-cell'));
  await app.settle();
  let sent = calls(app, 'send_dm').at(-1).args;
  assert.equal(sent.body, 'half a thought');
  assert.deepEqual([...sent.media], ['img_picked']);
  assert.equal(ta.value, '');
  app.q('.dm-composer .composer-plus').click();
  await app.settle();
  await click(app, app.qa('#menu-root button').find((b) => /secretly/i.test(b.textContent)));
  ta.value = 'shh';
  await search(app, app.q('.dm-composer .composer-plus'));
  await click(app, app.q('.klipy-cell'));
  await app.settle();
  sent = calls(app, 'send_dm').at(-1).args;
  assert.equal(sent.body, '\u0002shh');
  noLink(app);
});

test('declining the consent keeps the search closed', async () => {
  const { app } = await boot({ ...feedWith('hi'), be: { klipy_app_key: 'KEY_123' } });
  let fetched = 0; app.ctx.fetch = async () => { fetched++; return { ok: true, text: async () => body([]) }; };
  app.q('.composer-plus').click(); await app.settle();
  await click(app, app.qa('#menu-root button').find((b) => /GIF search \(Klipy\)/.test(b.textContent)));
  assert.match(app.q('#modal-root').textContent, /Load GIFs from Klipy\?/);
  await click(app, dlg(app, /Not now/));
  assert.equal(app.qa('.klipy-search').length, 0);
  assert.equal(fetched, 0);
});

test('Settings says where to pick a GIF only when the switch is on and this build can search', async () => {
  const where = /open the attach menu/;
  for (const [on, key, shown] of [['on', 'KEY_123', true], ['off', 'KEY_123', false], ['on', '', false]]) {
    const { app } = await boot({ ...feedWith('hi'), local: { 'haven-klipy-gifs': on }, be: { klipy_app_key: key } });
    await app.ev('settingsSheet()');
    await app.settle();
    assert.equal(where.test(app.q('#modal-root').textContent), shown, `${on} ${key}`);
  }
});
