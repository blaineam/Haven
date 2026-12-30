// desktop/ui-test/app.regressions.test.mjs — bugs the DOM harness found in app.js. Each test failed
// against the app.js that shipped in 2.0.x and passes with its fix; the fix commit carries them.
import test from 'node:test';
import assert from 'node:assert/strict';
import { boot, post, NOW, HEX, J, click, tab, lastCall, BO, DM, withDm, BO_POST, menuBtn } from './uiharness.mjs';

test('leaving the Circle tab and coming back restores the composer (an unchanged feed must not skip it)', async () => {
  const { app } = await boot();
  assert.ok(app.q('#composer-slot').children.length > 0);
  await tab(app, 'messages');
  assert.equal(app.q('#composer-slot').children.length, 0, 'the composer belongs to the Circle feed only');
  await tab(app, 'circle');
  assert.ok(app.q('#composer-slot').children.length > 0, 'the composer comes back with the feed');
  await tab(app, 'you');
  await tab(app, 'circle');
  assert.ok(app.q('textarea.composer-field'), 'and still works after a second round trip');
});

test('activity: a group-DM row reads "messaged the group", not "sent you a message" (rows are snake_case)', async () => {
  const group = `dm:${HEX('a')}-${HEX('b')}-${HEX('c')}`;
  const rows = [
    { id: 'g', kind: 'dm', circle_id: group, actor_name: 'Cy', snippet: 'hello team', created_at: NOW - 2000, emoji: null, link: null },
    { id: 'o', kind: 'dm', circle_id: DM, actor_name: 'Bo', snippet: 'psst', created_at: NOW - 3000, emoji: null, link: null },
  ];
  const { app } = await boot({ ...withDm(), be: { activity: { rows, seen_at: 0 } } });
  await click(app, '#bell-btn');
  const names = app.qa('#modal-root .thread-item .name').map((n) => n.textContent);
  assert.ok(names.some((n) => /Cy · messaged the group/i.test(n)), names.join(' | '));
  assert.ok(names.some((n) => /Bo · sent you a message/i.test(n)), names.join(' | '));
});

test('reaching the end of the feed asks the authors for the page before it (lazy history)', async () => {
  const feed = [post({ id: 'n', created_at: NOW - 1_000 }), post({ id: 'm', created_at: NOW - 50_000 }), post({ id: 'o', created_at: NOW - 900_000 })];
  const { app } = await boot({ state: { feeds: { default: feed } } });
  const ask = lastCall(app, 'request_older_history');
  assert.ok(ask, 'the end of the list triggers a history request');
  assert.equal(ask.args.circleId, 'default');
  assert.equal(ask.args.oldestCreatedAt, NOW - 900_000, 'the cursor is the OLDEST post held');
});


test("feed: if the DM can't be opened the user is told instead of the handler crashing", async () => {
  const errors = [];
  const onRej = (e) => errors.push(e);
  process.on('unhandledRejection', onRej);
  const { app } = await boot({ state: { ...withDm().state, feeds: { default: [BO_POST()] } }, be: { message_author: () => null } });
  await click(app, '.card[data-post="bp1"] .kebab');
  await click(app, menuBtn(app, /Message Bo/i));
  await app.settle();
  process.off('unhandledRejection', onRej);
  assert.deepEqual(errors.map(String), [], 'the failure path must not throw');
  assert.match(app.q('#toast').textContent, /open/i, 'a toast explains it');
});


test('deep links: haven://m/<dm> opens the thread, or says it is not on this device', async () => {
  const { app } = await boot(withDm());
  assert.equal(await app.ev(`routeDeepLink("haven://m/${encodeURIComponent(DM)}")`), 'dm');
  await app.settle();
  assert.ok(app.q('.thread-wrap'));
  const errors = []; const on = (e) => errors.push(String(e)); process.on('unhandledRejection', on);
  await app.ev('routeDeepLink("haven://m/dm%3Aunknown")');
  await app.settle(); process.off('unhandledRejection', on);
  assert.deepEqual(errors, [], 'the not-on-this-device path must not throw');
  assert.ok(app.q('#toast').textContent.length > 0);
});


test('story captions: a caption anchored at the left or top edge stays there', async () => {
  const { app } = await boot();
  const d = J(app.ev('StoryCaptions.decode("\\u00010,0,1,0.000,0.000,1.000,1.000,0.0000,0.0000,0.0000\\u0001edge")'));
  assert.equal(d.spec.x, 0, 'x = 0 is a valid position, not "missing"');
  assert.equal(d.spec.y, 0);
});


test('a post with more than ten photos renders every tile in the masonry grid (it rendered nothing)', async () => {
  const refs = Array.from({ length: 12 }, (_, i) => `img_${i}`);
  const { app } = await boot({ state: { feeds: { default: [post({ media: refs })] } }, be: { media_data_url: 'data:image/jpeg;base64,AA' } });
  const grid = app.q('.card[data-post="p1"] .post-media.masonry');
  assert.ok(grid, 'the grid is present');
  assert.equal(grid.querySelectorAll('img').length, 12, 'one tile per photo');
});

test('Advanced > Re-optimize media is drawn: the row was empty because its first paint was skipped while detached', async () => {
  const { app } = await boot();
  await tab(app, 'you');
  await click(app, '#tb-right button.icon-btn');
  await click(app, app.qa('#modal-root .set-row').find((r) => /Advanced/.test(r.textContent)));
  const btn = [...app.qa('#modal-root button')].find((b) => /Re-?optimi/i.test(b.textContent));
  assert.ok(btn, 'the Re-optimize button is present');
  assert.ok(!btn.disabled, 'and usable');
});

test('a video gets its bits by length: five minutes under 200 MB, the longest under 300 MB, a short clip more than a long one', async () => {
  const { readFileSync } = await import('node:fs');
  const src = readFileSync(new URL('../ui/app.js', import.meta.url), 'utf8');
  const cut = (from, to) => { const i = src.indexOf(from), j = src.indexOf(to, i); assert.ok(i >= 0 && j > i, from); return src.slice(i, j); };
  const [ceiling, rate] = new Function(cut('const MEDIA_TARGETS = {', '/** Human-readable size') + 'return [videoCeilingFor, videoRateFor];')();
  const MB = (sec) => ceiling(sec) * sec / 8e6;
  assert.ok(MB(300) <= 200 && MB(300) > 180, `${MB(300)} MB`);
  assert.ok(MB(900) <= 300, `${MB(900)} MB`);
  assert.equal(ceiling(10), 5_200_000);
  assert.ok(ceiling(900, true) * 900 / 8e6 < 400, 'higher quality: 15 minutes under 400 MB');
  for (const s of [1, 60, 300, 450, 900]) assert.ok(rate(s, true) > rate(s), `higher quality gets more at ${s} s`);
  assert.equal(ceiling(NaN), 2_650_000, 'a length nobody knows');
  assert.equal(ceiling(Infinity), 2_650_000);
  for (const s of [1, 60, 300, 450, 900]) assert.ok(rate(s) + 128_000 < ceiling(s), 'room for the sound');
});
