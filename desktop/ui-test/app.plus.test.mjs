// desktop/ui-test/app.plus.test.mjs — buying and unlocking Haven Plus on Windows and Linux (docs/PAID-TIER.md),
// against the REAL app.js. The host's side (src-tauri/src/plus.rs) has its own tests.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { boot, click, tab } from './uiharness.mjs';

const FREE = { entitled: false, source: 'none', kind: null, expires: null, holder: null, license_error: null, checkout: false };
const ON = { ...FREE, entitled: true, source: 'license', kind: 'lifetime' };
const PAGE = 'https://checkout.stripe.com/c/pay/cs_1';

/** Open Settings ▸ Haven Plus with a host whose answers the test controls. */
async function openPlus(be) {
  const { app } = await boot({ be });
  const opened = [];
  app.ctx.__TAURI__.opener = { openUrl: (u) => { opened.push(u); } };
  await tab(app, 'you');
  await click(app, '#tb-right button.icon-btn');
  await click(app, app.qa('#modal-root .set-row').find((r) => /Haven Plus/.test(r.textContent)));
  return { app, opened, button: (label) => app.qa('#modal-root button').find((b) => b.textContent.trim() === label) };
}
const shown = (app, id) => { const n = app.q(id); return !!n && !n.hidden; };

test('plus sheet: a free install can pay yearly or once, on Stripe\'s page in the browser', async () => {
  let st = FREE;
  const plans = [];
  const { app, opened, button } = await openPlus({
    plus_status: () => st,
    plus_checkout: ({ plan }) => { plans.push(plan); st = { ...FREE, checkout: true }; return PAGE; },
  });
  assert.ok(shown(app, '#plus-buy') && shown(app, '#plus-code'));
  assert.ok(!shown(app, '#plus-claim'), 'nothing to pick up before a purchase was started');
  await click(app, button('Pay once'));
  assert.deepEqual([plans, opened], [['once'], [PAGE]]);
  assert.ok(shown(app, '#plus-claim'), 'now the purchase can be picked up');
  await click(app, button('Pay yearly'));
  assert.deepEqual(plans, ['once', 'yearly']);
});

test('plus sheet: picking up a paid purchase turns Plus on and takes the ways to buy away', async () => {
  let paid = false;
  const { app } = await openPlus({
    plus_status: () => ({ ...FREE, checkout: true }),
    plus_sync: () => ({ ...FREE, checkout: true }),
    plus_claim: () => { if (!paid) throw 'pending'; return ON; },
  });
  await click(app, '#plus-claim');
  assert.match(app.q('body').textContent, /payment isn’t confirmed yet/);
  assert.ok(shown(app, '#plus-buy') && shown(app, '#plus-claim'), 'still there to try again');
  paid = true;
  await click(app, '#plus-claim');
  assert.match(app.q('#modal-root').textContent, /Haven Plus is active/);
  assert.ok(!shown(app, '#plus-buy') && !shown(app, '#plus-code') && shown(app, '#plus-remove'));
});

test('plus sheet: a code or key unlocks; a refusal says why and changes nothing', async () => {
  const seen = [];
  const { app, button } = await openPlus({
    plus_status: () => FREE,
    plus_apply: ({ key }) => { seen.push(key); if (key !== 'ABCD-EFGH') throw 'install_limit'; return ON; },
  });
  const box = app.q('#plus-code input');
  box.value = ' ZZZZ-ZZZZ ';
  await click(app, button('Apply'));
  assert.match(app.q('body').textContent, /limit of devices/);
  assert.ok(shown(app, '#plus-buy'));
  box.value = 'ABCD-EFGH';
  await click(app, button('Apply'));
  assert.deepEqual(seen, ['ZZZZ-ZZZZ', 'ABCD-EFGH']);
  assert.match(app.q('#modal-root').textContent, /Haven Plus is active/);
});

test('plus sheet: when the purchase cannot start, nothing opens and it says so', async () => {
  const { app, opened, button } = await openPlus({ plus_status: () => FREE, plus_checkout: () => { throw 'boom'; } });
  await click(app, button('Pay yearly'));
  assert.deepEqual(opened, []);
  assert.match(app.q('body').textContent, /Couldn’t start the purchase/);
});

test('plus: start picks up a purchase finished while the app was closed, and stays off the network otherwise', async () => {
  let synced = 0;
  const sync = () => { synced += 1; return ON; };
  await boot({ be: { plus_status: () => FREE, plus_sync: sync } });
  assert.equal(synced, 0, 'nothing bought: no call');
  await boot({ be: { plus_status: () => ({ ...FREE, checkout: true }), plus_sync: sync } });
  await boot({ be: { plus_status: () => ({ ...ON, kind: 'yearly', expires: 4102444800 }), plus_sync: sync } });
  await boot({ be: { plus_status: () => ON, plus_sync: sync } });
  await boot({ be: { plus_status: () => ({ ...FREE, license_error: 'expired' }), plus_sync: sync } });
  assert.equal(synced, 4, 'a purchase to pick up, or a licence to look after, also a lapsed one');
});

test('plus sheet: coming back from the browser picks the purchase up without a button', async () => {
  let st = FREE, synced = 0;
  const { app, button } = await openPlus({
    plus_status: () => st,
    plus_checkout: () => { st = { ...FREE, checkout: true }; return PAGE; },
    plus_sync: () => { synced += 1; st = ON; return ON; },
  });
  await click(app, button('Pay once'));
  assert.ok(shown(app, '#plus-claim'));
  app.ctx.plusReturned();
  await app.settle();
  assert.equal(synced, 1);
  assert.ok(!shown(app, '#plus-buy') && shown(app, '#plus-remove'), 'the open sheet shows it');
  app.ctx.plusReturned();
  await app.settle();
  assert.equal(synced, 1, 'and does not ask again right away');
});

test('plus sheet: an earlier purchase that was paid after all is used instead of a second one', async () => {
  let st = { ...FREE, checkout: true };
  const { app, opened, button } = await openPlus({
    plus_status: () => st,
    plus_sync: () => st,
    plus_checkout: () => { st = ON; return null; },
  });
  await click(app, button('Pay once'));
  assert.deepEqual(opened, []);
  assert.match(app.q('body').textContent, /Haven Plus is on/);
  assert.ok(!shown(app, '#plus-buy'));
});

test('plus sheet: hidden parts are really hidden (an author display would outrank the attribute)', () => {
  const css = readFileSync(new URL('../ui/styles.css', import.meta.url), 'utf8');
  for (const id of ['#plus-buy', '#plus-code', '#plus-claim', '#plus-remove']) assert.ok(css.includes(`${id}[hidden]`), id);
});

// ── in a browser (web-client/): the same free limits, and no way to buy or unlock ───────────────
const WEB = { web: true, site: 'example.test' };

test('plus in a browser: the sheet says where Plus is, offers nothing to buy, and never asks the host about a licence', async () => {
  const { app } = await boot({ host: WEB });
  await app.ev('plusSheet()');
  assert.match(app.q('#plus-web-note').textContent, /can’t be bought or used in a browser/);
  assert.match(app.q('#modal-root').textContent, /using the free Haven/);
  for (const id of ['#plus-buy', '#plus-code', '#plus-claim', '#plus-remove']) assert.ok(!app.q(id), id);
  assert.deepEqual(app.commands().filter((c) => c.startsWith('plus_')), []);
});

test('plus in a browser: settings lock the paid palettes, and one already chosen stays', async () => {
  const { app } = await boot({ host: WEB, local: { 'haven-palette': 'ocean' } });
  await app.ev('settingsSheet()');
  await app.settle();
  assert.equal(app.qa('.palette-row .swatch.locked').length, 6, 'the six paid palettes are locked');
  assert.equal(app.q('.palette-row .swatch.on').dataset.palette, 'ocean', 'the one in use keeps showing');
  assert.match(app.q('#modal-root').textContent, /Haven Plus/);
});

test('plus in a browser: someone who already sent GIFs there keeps sending them', async () => {
  const kept = await boot({ host: WEB, local: { 'haven.web.mode': 'persist', 'haven-klipy-gifs': 'on' } });
  assert.deepEqual(JSON.parse(await kept.app.ev('JSON.stringify([plusUsed.decided, gifSendAllowed()])')), [true, true]);
  const fresh = await boot({ host: WEB });
  assert.deepEqual(JSON.parse(await fresh.app.ev('JSON.stringify([plusUsed.decided, gifSendAllowed(), customEmojiSendAllowed()])')), [true, false, false]);
});

test('plus in a browser: looking for GIFs kept there before never makes the GIF database', async () => {
  const { app } = await boot({ host: WEB, local: { 'haven.web.mode': 'persist' } });
  const seen = await app.ev(`(async () => {
    const opened = [];
    globalThis.indexedDB = { databases: async () => [{ name: 'haven' }], open: (n) => { opened.push(n); return {}; } };
    MyGifs.dbp = null; plusUsed.decided = false;
    await plusDecideUsedBefore();
    globalThis.indexedDB.databases = async () => [{ name: 'haven-my-gifs' }];
    return JSON.stringify([opened, plusUsed.gif, await MyGifs.exists()]);
  })()`);
  assert.deepEqual(JSON.parse(seen), [[], false, true]);
});
