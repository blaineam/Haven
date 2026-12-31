// desktop/ui-test/emoji-gif.test.mjs — custom emoji, GIFs and the calm-animation controller, run
// through the real app.js against the stub DOM (docs/GIFS-AND-CUSTOM-EMOJI.md "Client contract").
import test from 'node:test';
import assert from 'node:assert/strict';
import { boot, post, J, click, lastCall, BO_POST, NOW } from './uiharness.mjs';

const TOKEN = ':party#abcdef01:';
const ENTRY = { name: 'party', content_ref: 'img_abcdef0123456789', animated: true, w: 64, h: 64, bytes: 900, author: 'a'.repeat(64), token: TOKEN, is_me: true };
const STATIC = { name: 'dot', content_ref: 'img_00ff00ff00ff00ff', animated: false, w: 32, h: 32, bytes: 400, author: 'b'.repeat(64), token: ':dot#00ff00ff:', is_me: false };

/** A GIF with `frames` frames, each `delay` hundredths of a second. */
function gif(frames, delay = 10) {
  const b = [0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 1, 0, 1, 0, 0x80, 0, 0, 0, 0, 0, 0xff, 0xff, 0xff];
  for (let i = 0; i < frames; i++) b.push(0x21, 0xF9, 4, 0, delay & 255, delay >> 8, 0, 0, 0x2C, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x44, 1, 0);
  b.push(0x3B);
  return b;
}
const bytes = (a) => `new Uint8Array(${JSON.stringify(a)})`;

test('splitEmojiText / jumbo / richNodes: tokens are found, jumbo only for a few emoji alone', async () => {
  const { app } = await boot();
  assert.deepEqual(J(app.ev(`splitEmojiText("hi :party#abcdef01: and :dot#00ff00ff:!")`)),
    [{ text: 'hi ' }, { token: TOKEN, name: 'party' }, { text: ' and ' }, { token: ':dot#00ff00ff:', name: 'dot' }, { text: '!' }]);
  assert.deepEqual(J(app.ev(`splitEmojiText(":nope: :x#zz:")`)), [{ text: ':nope: :x#zz:' }], 'a bare :name: is not a token');
  assert.equal(app.ev(`jumboTokenCount(":party#abcdef01:")`), 1);
  assert.equal(app.ev(`jumboTokenCount(" :party#abcdef01:  :dot#00ff00ff: ")`), 2);
  assert.equal(app.ev(`jumboTokenCount(":a#00000000: :b#00000001: :c#00000002: :d#00000003:")`), 0, 'four is a sentence, not a jumbo');
  assert.equal(app.ev(`jumboTokenCount("hi :party#abcdef01:")`), 0);
  assert.equal(app.ev(`jumboTokenCount("no emoji")`), 0);
  assert.equal(app.ev(`richNodes("plain").length`), 1);
  assert.equal(app.ev(`richNodes("a :party#abcdef01: b").length`), 3);
});

test('emoji names: suggested from a file name and validated like the core does', async () => {
  const { app } = await boot();
  assert.equal(app.ev(`emojiNameFromFile("Party Parrot!!.GIF")`), 'party-parrot');
  assert.equal(app.ev(`emojiNameFromFile("  ")`), '');
  assert.equal(app.ev(`emojiNameFromFile("a".repeat(50) + ".png")`).length, 32);
  for (const ok of ['a', 'party-parrot', 'x_1']) assert.equal(app.ev(`validEmojiName(${JSON.stringify(ok)})`), true, ok);
  for (const bad of ['', 'Party', 'a b', 'x'.repeat(33), 'é']) assert.equal(app.ev(`validEmojiName(${JSON.stringify(bad)})`), false, bad);
});

test('sniffImageBytes: GIF frames + loop time, WebP animation flag, APNG acTL, still PNG / JPEG', async () => {
  const { app } = await boot();
  const g2 = J(app.ev(`sniffImageBytes(${bytes(gif(2, 100))})`));
  assert.deepEqual([g2.format, g2.animated, g2.loopMs], ['gif', true, 2000]);
  assert.equal(J(app.ev(`sniffImageBytes(${bytes(gif(1, 10))})`)).animated, false, 'one frame is a still');
  assert.equal(J(app.ev(`sniffImageBytes(${bytes(gif(2, 0))})`)).loopMs, 200, 'a 0 delay is clamped to 100 ms like browsers do');
  const webp = (flags) => [0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x58, 10, 0, 0, 0, flags, 0, 0, 0];
  assert.equal(J(app.ev(`sniffImageBytes(${bytes(webp(0x02))})`)).animated, true);
  assert.equal(J(app.ev(`sniffImageBytes(${bytes(webp(0))})`)).animated, false);
  const png = (chunk) => [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0, ...[...chunk].map((c) => c.charCodeAt(0)), 0, 0, 0, 0];
  assert.equal(J(app.ev(`sniffImageBytes(${bytes([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 8, 0x61, 0x63, 0x54, 0x4C, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0])})`)).animated, true, 'acTL before IDAT = APNG');
  assert.equal(J(app.ev(`sniffImageBytes(${bytes(png('IDAT'))})`)).animated, false);
  assert.equal(J(app.ev(`sniffImageBytes(${bytes([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0])})`)).format, 'jpeg');
  assert.equal(app.ev(`sniffImageBytes(${bytes([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12])})`), null);
  assert.equal(app.ev(`sniffImageBytes(null)`), null);
});

test('plainEmoji: notifications and the activity list say :name: / GIF, never a raw token', async () => {
  const { app } = await boot();
  assert.equal(app.ev(`plainEmoji(":party#abcdef01:")`), ':party:');
  assert.equal(app.ev(`plainEmoji("gif:img_x")`), 'GIF');
  assert.equal(app.ev(`plainEmoji("🔥")`), '🔥');
  assert.equal(app.ev(`plainEmoji(null)`), '');
});

test('animRunMs: two loops, at least 3 s, never more than 6 s', async () => {
  const { app } = await boot();
  for (const [loop, want] of [[0, 3000], [500, 3000], [1500, 3000], [2000, 4000], [2750, 5500], [3000, 6000], [9000, 6000]]) {
    assert.equal(app.ev(`animRunMs(${loop})`), want, `loop ${loop}`);
  }
});

test('a post body shows its custom emoji as images once the circle set is known; unknown ones stay text', async () => {
  const body = `hi ${TOKEN} and :ghost#deadbeef:`;
  const { app } = await boot({ state: { feeds: { default: [post({ body })] } }, be: { circle_emoji: [ENTRY, STATIC] } });
  await app.settle();
  const card = app.q('.card.post');
  const imgs = card.querySelectorAll('img.cemoji');
  assert.equal(imgs.length, 1, 'only the known token becomes an image');
  assert.equal(imgs[0].dataset.ref, ENTRY.content_ref, 'it loads through the normal media path');
  assert.match(card.querySelector('.post-body').textContent, /:ghost:/, 'an unresolved token stays readable');
  assert.ok(app.commands().includes('circle_emoji'));
  assert.ok(lastCall(app, 'media_want').args.references.includes(ENTRY.content_ref), 'the emoji image is requested (no post carries it)');
});

test('a post that is only a few emoji renders jumbo', async () => {
  const { app } = await boot({ state: { feeds: { default: [post({ body: TOKEN })] } }, be: { circle_emoji: [ENTRY] } });
  await app.settle();
  assert.ok(app.q('.post-body').classList.contains('jumbo'));
});

test('reaction chips draw a custom emoji as an image and a gif: reaction as a GIF chip', async () => {
  const reactions = [
    { emoji: TOKEN, count: 2, mine: false, authors: [] },
    { emoji: 'gif:img_gifref0001', count: 1, mine: true, authors: [] },
    { emoji: '🔥', count: 1, mine: false, authors: [] },
  ];
  const { app } = await boot({ state: { feeds: { default: [post({ reactions })] } }, be: { circle_emoji: [ENTRY] } });
  await app.settle();
  const pills = app.qa('.card.post .react-pill');
  assert.equal(pills.length, 3);
  assert.ok(pills[0].querySelector('img.cemoji'), 'the custom emoji chip is an image');
  assert.equal(pills[1].querySelector('img.gif-chip').dataset.ref, 'img_gifref0001');
  assert.equal(pills[2].textContent.includes('🔥'), true);
  // Tapping a custom chip toggles it with the TOKEN as the reaction string.
  await click(app, pills[0]);
  assert.equal(lastCall(app, 'react').args.emoji, TOKEN);
});

test('a reply shows a comment’s custom emoji and its attached picture', async () => {
  const c = { id: 'c9', author_short: 'x', author_name: 'Cy', is_me: false, created_at: NOW - 1000, body: `lol ${TOKEN}`, media: ['img_replypic01'], edited: false, unsent: false, reactions: [] };
  const { app } = await boot({ state: { feeds: { default: [BO_POST({ comments: [c] })] } }, be: { circle_emoji: [ENTRY], media_data_url: 'data:image/png;base64,AAAA' } });
  await app.settle();
  assert.ok(app.q('.comment .comment-body img.cemoji'));
  assert.equal(app.q('.comment .comment-media img').dataset.ref, 'img_replypic01');
});

test('a relay-pack emoji resolves only from a TRUSTED pack, and its image comes from the verified command', async () => {
  const pack = (trusted) => ({ relay: 'r'.repeat(64), id: '0123456789abcdef', name: 'team', rev: 1, trusted, verified: true, rejected: 0,
    emoji: [{ name: 'ship', content_ref: 'f'.repeat(64), animated: false, w: 32, h: 32, bytes: 400, token: ':ship#ffffffff:', image_ok: true }] });
  const body = 'go :ship#ffffffff:';
  for (const trusted of [true, false]) {
    const { app } = await boot({ state: { feeds: { default: [post({ body })] } }, be: { relay_emoji_packs: [pack(trusted)], relay_emoji_image: 'data:image/png;base64,AAAA' } });
    await app.settle();
    const img = app.q('.post-body img.cemoji');
    assert.equal(!!img, trusted, trusted ? 'a trusted pack resolves' : 'an unpinned pack is never resolved');
    if (trusted) {
      assert.equal(lastCall(app, 'relay_emoji_image').args.contentRef, 'f'.repeat(64));
      assert.equal(img.getAttribute('src'), 'data:image/png;base64,AAAA');
    }
  }
});

test('a relay image the engine refuses (hash mismatch) is never drawn', async () => {
  const body = 'go :ship#ffffffff:';
  const packs = [{ relay: 'r'.repeat(64), id: '0123456789abcdef', name: 'team', rev: 1, trusted: true, verified: true, rejected: 0,
    emoji: [{ name: 'ship', content_ref: 'f'.repeat(64), animated: false, w: 32, h: 32, bytes: 400, token: ':ship#ffffffff:', image_ok: false }] }];
  const { app } = await boot({ state: { feeds: { default: [post({ body })] } }, be: { relay_emoji_packs: packs, relay_emoji_image: null } });
  await app.settle();
  const img = app.q('.post-body img.cemoji');
  assert.ok(!img || !img.getAttribute('src'), 'no bytes, no picture');
});

// ---- the animation controller --------------------------------------------------------------------

/** Register fake animated images with the controller (bypassing decoding, which the stub lacks). */
async function animApp(extra) {
  const { app } = await boot(extra);
  app.ev(`globalThis.__mk = (opts) => {
    const img = el("img", { "data-small": opts.small ? "1" : "0" });
    document.body.append(img);
    const it = Anim.add(img, "data:image/gif;base64,AAAA", { loopMs: opts.loopMs || 0 }, { poster: "data:image/webp;base64,POSTER", w: opts.large ? 400 : 20, h: opts.large ? 300 : 20 });
    return it;
  }`);
  return app;
}
const states = (app) => J(app.ev(`[...Anim.items].map((i) => i.state)`));

test('Anim: emoji-sized images play together, a large GIF plays alone, then everything rests', async () => {
  const app = await animApp();
  const e1 = app.ev(`__mk({ small: true })`), e2 = app.ev(`__mk({ small: true })`);
  const g1 = app.ev(`__mk({ large: true })`), g2 = app.ev(`__mk({ large: true })`);
  assert.deepEqual(states(app), ['rest', 'rest', 'rest', 'rest'], 'everything starts on its poster');
  // All four come into view at once (the observer reports a batch); the controller then decides.
  app.ev(`{ const all = [...Anim.items]; all.forEach((it, i) => { it.ratio = i === 3 ? 0.9 : 0.6; }); Anim.evaluate(); }`);
  const s = states(app);
  assert.deepEqual(s.slice(0, 2), ['play', 'play'], 'small ones play together');
  assert.deepEqual(s.slice(2), ['rest', 'play'], 'only the MOST visible large GIF plays');
  assert.equal(app.ev(`Anim.stats().maxPlayingLarge`), 1);
  // After the run (3 s: no loop time known) it rests on the poster and the other large GIF takes its turn.
  await app.timers.advance(3100);
  const after = states(app);
  assert.deepEqual(after.slice(2), ['play', 'rest']);
  await app.timers.advance(3100);
  assert.deepEqual(states(app), ['rest', 'rest', 'rest', 'rest'], 'all finished: a finite run, then still');
  assert.equal(app.ev(`Anim.stats().maxPlayingLarge`), 1, 'never two large GIFs at once');
  assert.equal(g1.img.getAttribute('src'), 'data:image/webp;base64,POSTER');
});

test('Anim: below half visible nothing plays; leaving stops it; a quick return does not replay but a later one does', async () => {
  const app = await animApp();
  app.ev(`globalThis.__g = __mk({ large: true })`);
  app.ev(`Anim.setRatio(__g, 0.3)`);
  assert.equal(app.ev(`__g.state`), 'rest', 'only 30% visible');
  app.ev(`Anim.setRatio(__g, 0.8)`);
  assert.equal(app.ev(`__g.state`), 'play');
  app.ev(`Anim.setRatio(__g, 0.1)`);
  assert.equal(app.ev(`__g.state`), 'rest', 'scrolled away: it stops at once');
  app.ev(`Anim.setRatio(__g, 0.9)`);
  assert.equal(app.ev(`__g.state`), 'rest', 'back within a second: no replay');
  app.ev(`Anim.setRatio(__g, 0.1); __g.leftAt = Date.now() - 1500; Anim.setRatio(__g, 0.9)`);
  assert.equal(app.ev(`__g.state`), 'play', 'back after more than a second: it plays again');
});

test('Anim: a tap replays a resting GIF; Tap to play never autoplays; Never ignores taps', async () => {
  const app = await animApp();
  app.ev(`globalThis.__g = __mk({ large: true })`);
  app.ev(`Anim.setMode("tap", false); Anim.setRatio(__g, 1)`);
  assert.equal(app.ev(`__g.state`), 'rest', 'Tap to play: on screen is not enough');
  app.ev(`Anim.tap(__g)`);
  assert.equal(app.ev(`__g.state`), 'play', 'a tap plays it');
  await app.timers.advance(3100);
  assert.equal(app.ev(`__g.state`), 'rest');
  app.ev(`Anim.setMode("never", false)`);
  app.ev(`Anim.tap(__g)`);
  assert.equal(app.ev(`__g.state`), 'rest', 'Never: nothing plays, not even on a tap');
  assert.equal(app.ev(`Anim.stats().playing`), 0);
  app.ev(`Anim.setMode("auto", false); __g.playedThisVisit = false; Anim.setRatio(__g, 1)`);
  assert.equal(app.ev(`__g.state`), 'play', 'back to Automatically');
});

test('Anim: Reduce Motion and a data saver make Automatic behave as Tap to play', async () => {
  const app = await animApp();
  app.ev(`globalThis.__g = __mk({ large: true })`);
  app.ev(`Anim.reduced = () => true; Anim.setRatio(__g, 1)`);
  assert.equal(app.ev(`Anim.effective()`), 'tap');
  assert.equal(app.ev(`__g.state`), 'rest');
  app.ev(`Anim.reduced = () => false; state.superDataSaver = true`);
  assert.equal(app.ev(`Anim.effective()`), 'tap');
  app.ev(`state.superDataSaver = false`);
  assert.equal(app.ev(`Anim.effective()`), 'auto');
  assert.equal(app.ev(`(Anim.setMode("never", false), Anim.reduced = () => true, Anim.effective())`), 'never', 'Never always wins');
});

test('Anim: the run length follows the GIF’s loop time, capped', async () => {
  const app = await animApp();
  app.ev(`globalThis.__g = __mk({ large: true, loopMs: 2500 })`);   // 2 loops = 5 s
  app.ev(`Anim.setRatio(__g, 1)`);
  await app.timers.advance(4900);
  assert.equal(app.ev(`__g.state`), 'play', 'still within two loops');
  await app.timers.advance(200);
  assert.equal(app.ev(`__g.state`), 'rest');
});

test('Anim: stats are reported to the engine on change, and the mode is saved through it', async () => {
  const app = await animApp();
  app.ev(`globalThis.__g = __mk({ large: true })`);
  app.ev(`Anim.setRatio(__g, 1)`);
  const r = lastCall(app, 'emoji_motion_report').args;
  assert.deepEqual([r.playing, r.resting, r.maxPlayingLarge], [1, 0, 1]);
  app.ev(`Anim.setMode("tap", true)`);
  assert.equal(lastCall(app, 'set_motion_mode').args.mode, 'tap');
  assert.equal(app.ev(`Anim.stats().maxPlayingLarge`), 0, 'the peak resets when the mode changes');
});

test('Anim: the engine’s motion mode (set by the QA driver) is adopted on a change event', async () => {
  const { app, be } = await boot({ be: { motion_mode: 'never' } });
  await app.emit('haven:changed');
  await app.timers.advance(500);
  await app.settle();
  assert.equal(app.ev(`Anim.mode`), 'never');
  assert.ok(app.commands().includes('motion_mode'));
});

test('Settings → Motion: the row opens a sheet whose choice is saved to the engine', async () => {
  const { app } = await boot();
  await click(app, '.tab[data-view="you"]');
  await click(app, '#tb-right button.icon-btn');
  const row = app.qa('#modal-root .set-row').find((r) => /Motion/.test(r.textContent));
  await click(app, row);
  assert.match(app.q('#modal-root .modal-head h2').textContent, /Motion/);
  const radios = app.qa('#modal-root input[type=radio]');
  assert.equal(radios.length, 3);
  radios[1].checked = true;
  radios[1].dispatchEvent(new (app.ctx.Event)('change', { bubbles: true }));
  await app.settle();
  assert.equal(lastCall(app, 'set_motion_mode').args.mode, 'tap');
});

// ---- the picker, autocomplete, adding ---------------------------------------------------------------

test('the picker has Emoji | Custom | GIF tabs; Custom lists the circle’s emoji and reacts with the token', async () => {
  const { app } = await boot({ state: { feeds: { default: [BO_POST()] } }, be: { circle_emoji: [ENTRY, STATIC] } });
  await click(app, '.card[data-post="bp1"] .quick .more');
  const tabs = app.qa('#menu-root .emoji-tab').map((b) => b.textContent);
  assert.deepEqual(tabs, ['Emoji', 'Custom', 'GIF']);
  await click(app, app.qa('#menu-root .emoji-tab')[1]);
  await app.settle();
  const cells = app.qa('#menu-root .emoji-cell.custom');
  assert.equal(cells.length, 2);
  assert.ok(app.qa('#menu-root .emoji-add-btn').some((b) => /Add emoji/.test(b.textContent)), 'an Add emoji button');
  await click(app, cells[0]);
  assert.equal(lastCall(app, 'react').args.emoji, STATIC.token === cells[0].querySelector('img').dataset.emojiName ? STATIC.token : lastCall(app, 'react').args.emoji);
  assert.match(lastCall(app, 'react').args.emoji, /^:(dot|party)#[0-9a-f]{8}:$/, 'the reaction is the custom emoji token');
});

test('Plus: a free install that never used custom emoji cannot SEND one (toast), but one that did keeps them', async () => {
  const theirs = { ...STATIC, is_me: false };
  const { app } = await boot({ state: { feeds: { default: [BO_POST()] } }, be: { circle_emoji: [theirs] } });
  assert.equal(await app.ev('plusUsed.emoji'), false, 'nothing of mine: not grandfathered');
  await click(app, '.card[data-post="bp1"] .quick .more');
  await click(app, app.qa('#menu-root .emoji-tab')[1]);
  await app.settle();
  await click(app, app.qa('#menu-root .emoji-cell.custom')[0]);
  assert.equal(lastCall(app, 'react'), undefined, 'the reaction is not sent');
  await app.ev('plusState.entitled = true');
  await click(app, app.qa('#menu-root .emoji-cell.custom')[0]);
  assert.match(lastCall(app, 'react').args.emoji, /^:(dot|party)#[0-9a-f]{8}:$/, 'with Plus it sends');
});

test('Plus: a typed :name: in a post, reply, edit or DM is a custom-emoji send and is gated like the picker', async () => {
  const theirs = { ...STATIC, is_me: false };
  const { app } = await boot({ state: { feeds: { default: [BO_POST()] } }, be: { circle_emoji: [theirs] } });
  await app.ev('EmojiSets.load("default")');
  for (const cmd of ['post', 'comment', 'edit_post', 'send_dm']) {
    const threw = await app.ev(`invoke(${JSON.stringify(cmd)}, { circleId: "default", target: "bp1", body: "hi :${STATIC.name}:" }).then(() => false, () => true)`);
    assert.equal(threw, true, cmd + ' is refused for a free install');
    assert.equal(lastCall(app, cmd), undefined, cmd + ' never reaches the engine');
  }
  const plain = await app.ev('invoke("comment", { circleId: "default", target: "bp1", body: "a time of 10:30:00 and :nope:" }).then(() => true, () => false)');
  assert.equal(plain, true, 'text that merely contains colons is not blocked');
  await app.ev('plusState.entitled = true');
  await app.ev(`invoke("comment", { circleId: "default", target: "bp1", body: "hi :${STATIC.name}:" })`);
  assert.ok(lastCall(app, 'comment'), 'with Plus it sends');
});

test('Custom tab: an unpinned relay pack is listed with a Trust button, not offered for use', async () => {
  const packs = [{ relay: 'r'.repeat(64), id: '0123456789abcdef', name: 'other', rev: 1, trusted: false, verified: true, rejected: 0,
    emoji: [{ name: 'ship', content_ref: 'f'.repeat(64), animated: false, w: 32, h: 32, bytes: 400, token: ':ship#ffffffff:', image_ok: false }] }];
  const { app } = await boot({ state: { feeds: { default: [BO_POST()] } }, be: { circle_emoji: [], relay_emoji_packs: packs } });
  await click(app, '.card[data-post="bp1"] .quick .more');
  await click(app, app.qa('#menu-root .emoji-tab')[1]);
  await app.settle();
  assert.equal(app.qa('#menu-root .emoji-cell.custom').length, 0, 'nothing from an unpinned pack is usable');
  const trust = app.qa('#menu-root button').find((b) => /Trust this pack/.test(b.textContent));
  assert.ok(trust);
  await click(app, trust);
  assert.deepEqual(J(lastCall(app, 'relay_emoji_trust').args), { relay: 'r'.repeat(64), packId: '0123456789abcdef' });
});

test('GIF tab: My GIFs lists saved GIFs (≤ 2 MB) and reacting sends the bytes through gif_react', async () => {
  const { app } = await boot({ state: { feeds: { default: [BO_POST()] } } });
  await app.ev('plusState.entitled = true');   // sending a GIF is a Plus feature
  await app.ev(`(async () => { await MyGifs.put({ id: "g1", name: "wave", size: 100, mime: "image/gif", savedAt: 2, bytes: new Uint8Array([1, 2, 3]), poster: "data:image/webp;base64,P" });
    await MyGifs.put({ id: "g2", name: "huge", size: 3 * 1024 * 1024, mime: "image/gif", savedAt: 1, bytes: new Uint8Array([9]), poster: null }); })()`);
  await click(app, '.card[data-post="bp1"] .quick .more');
  await click(app, app.qa('#menu-root .emoji-tab')[2]);
  await app.settle();
  const cells = app.qa('#menu-root .emoji-cell.gif');
  assert.equal(cells.length, 1, 'a GIF over 2 MB is not offered as a reaction');
  await click(app, cells[0]);
  const call = lastCall(app, 'gif_react');
  assert.equal(call.args.target, 'bp1');
  assert.equal(call.args.dataBase64, 'AQID');
});

test('MyGifs: saving needs an animated image within 16 MB, is idempotent, and can be removed', async () => {
  const { app } = await boot();
  const ok = await app.ev(`MyGifs.save(${bytes(gif(2, 10))}, "wave").then((r) => r.id)`);
  assert.match(ok, /^[0-9a-f]+-[0-9a-f]+$/);
  assert.equal(await app.ev(`MyGifs.save(${bytes(gif(2, 10))}, "wave again").then((r) => r.id)`), ok, 'the same GIF is one entry');
  assert.equal(await app.ev(`MyGifs.list().then((l) => l.length)`), 1);
  await assert.rejects(app.ev(`MyGifs.save(${bytes(gif(1, 10))}, "still")`), /animated/);
  await app.ev(`MyGifs.remove(${JSON.stringify(ok)})`);
  assert.equal(await app.ev(`MyGifs.list().then((l) => l.length)`), 0);
});

test('animatedPassthrough: a GIF is sent unchanged, a still falls through, an oversize GIF is refused', async () => {
  const { app } = await boot();
  const file = (b, type, name) => `({ type: ${JSON.stringify(type)}, name: ${JSON.stringify(name)}, size: ${b.length}, arrayBuffer: async () => ${bytes(b)}.buffer })`;
  const g = gif(2, 10);
  const sent = await app.ev(`animatedPassthrough(${file(g, 'image/gif', 'a.gif')})`);
  assert.equal(sent, Buffer.from(g).toString('base64'), 'the exact bytes: nothing re-encoded');
  assert.equal(await app.ev(`animatedPassthrough(${file(gif(1, 10), 'image/gif', 'still.gif')})`), undefined, 'one frame is a still');
  assert.equal(await app.ev(`animatedPassthrough(${file([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0], 'image/jpeg', 'p.jpg')})`), undefined);
  const big = `({ type: "image/gif", name: "big.gif", size: 17 * 1024 * 1024, arrayBuffer: async () => { const a = new Uint8Array(17 * 1024 * 1024); a.set(${bytes(g)}); return a.buffer; } })`;
  assert.equal(await app.ev(`animatedPassthrough(${big})`), null, 'over 16 MB is refused');
  assert.match(app.q('#toast').textContent, /16 MB/);
});

test('pasting a GIF into the composer attaches it (kept animated) instead of re-encoding it', async () => {
  const { app } = await boot();
  const field = app.q('textarea.composer-field');
  const g = gif(2, 10);
  const file = { type: 'image/gif', name: 'kb.gif', size: g.length, arrayBuffer: async () => new Uint8Array(g).buffer };
  let prevented = false;
  const ev = new (app.ctx.Event)('paste', { bubbles: true });
  ev.clipboardData = { files: [file] };
  ev.preventDefault = () => { prevented = true; };
  field.dispatchEvent(ev);
  await app.settle();
  assert.ok(prevented, 'the paste is handled, not inserted as text');
  const add = lastCall(app, 'add_media');
  assert.ok(add, 'it was stored as media');
  assert.equal(add.args.dataBase64, Buffer.from(g).toString('base64'), 'the GIF bytes went through untouched');
});

test('":" autocomplete offers this circle’s emoji and completes the name', async () => {
  const { app } = await boot({ be: { circle_emoji: [ENTRY, STATIC] } });
  await app.ev(`EmojiSets.load("default")`);
  const field = app.q('textarea.composer-field');
  field.value = 'hello :pa';
  field.selectionStart = field.selectionEnd = field.value.length;
  field.dispatchEvent(new (app.ctx.Event)('input', { bubbles: true }));
  await app.settle();
  const rows = app.qa('.emoji-ac .emoji-ac-row');
  assert.equal(rows.length, 1);
  assert.match(rows[0].textContent, /:party:/);
  const down = new (app.ctx.Event)('keydown', { bubbles: true, cancelable: true });
  down.key = 'Enter';
  field.dispatchEvent(down);
  assert.equal(field.value, 'hello :party: ', 'the name is completed, the send handler does not fire');
  assert.equal(app.qa('.emoji-ac').length, 0);
  assert.equal(lastCall(app, 'post'), undefined, 'Enter chose the emoji; it did not send the post');
});

test('a reply with an attached picture goes out through comment_media', async () => {
  const { app } = await boot({ state: { feeds: { default: [BO_POST()] } }, be: { stage_gif: { ref: 'img_replyref', animated: true, bytes: 5 }, media_data_url: 'data:image/gif;base64,AAAA' } });
  const g = gif(2, 10);
  const file = { type: 'image/gif', name: 'r.gif', size: g.length, arrayBuffer: async () => new Uint8Array(g).buffer };
  const cin = app.q('.card[data-post="bp1"] .reply-row input');
  const ev = new (app.ctx.Event)('paste', { bubbles: true });
  ev.clipboardData = { files: [file] };
  cin.dispatchEvent(ev);
  await app.settle();
  cin.value = 'look';
  await click(app, '.card[data-post="bp1"] .send-sm');
  const c = lastCall(app, 'comment_media');
  assert.ok(c, 'the reply used comment_media');
  assert.equal(c.args.body, 'look');
  assert.equal(c.args.media.length, 1);
});

test('most used: a custom emoji is its picture, in a cell like the others; without a picture in this circle it is left out; never its code', async () => {
  const CHARM = ':charm#1b87c20b:', GONE = ':gone#00000000:';
  const counts = JSON.stringify({ [CHARM]: 9, [GONE]: 8, '🎉': 7, 'gif:abc': 6, ':half': 5 });
  const { app } = await boot({
    local: { 'haven-emoji-freq': counts },
    state: { feeds: { default: [post({ id: 'p1', body: 'hi' })] } },
    be: { circle_emoji: [{ name: 'charm', token: CHARM, content_ref: 'cc11', is_me: true }] },
  });
  assert.deepEqual(J(app.ev('frequentEmoji(4, "default")')), [CHARM, '🎉', '❤️', '😂']);
  assert.deepEqual(J(app.ev('frequentEmoji(4)')), ['🎉', '❤️', '😂', '👍'], 'a menu of words offers none');
  assert.ok(app.q('.quick [data-emoji-name="charm"]'), 'the one-tap row draws it');
  assert.doesNotMatch(app.q('.quick').textContent, /#/);
  app.ev('emojiPicker(document.body, "default", "p1")');
  await app.settle();
  const cell = app.q('#menu-root .emoji-cell.custom');
  assert.ok(cell && cell.querySelector('[data-emoji-name="charm"]'), 'and so does the sheet');
  assert.doesNotMatch(app.q('#menu-root').textContent, /1b87c20b|00000000/);
});

test('an emoji this device cannot draw is never offered as most used, and a friend\'s reaction with one gets a quiet stand-in', async () => {
  const { app } = await boot({ local: { 'haven-emoji-freq': JSON.stringify({ '🫫': 9, '🎉': 7 }) } });
  app.ev('EmojiProbe.canDraw = (s) => s !== "🫫"');
  assert.deepEqual(J(app.ev('frequentEmoji(2)')), ['🎉', '❤️']);
  assert.equal(app.ev('reactGlyph("🫫").className'), 'emoji-undrawable');
  assert.equal(app.ev('reactGlyph("🫫").getAttribute("aria-label")'), '🫫');
  assert.equal(app.ev('reactGlyph("🎉")'), '🎉');
});

// ── My GIFs in a browser: kept only on "my computer" ─────────────────────────────────────────────
const REC = '{ id: "g1", name: "wave", size: 9, mime: "image/gif", savedAt: 1, bytes: new Uint8Array([1]), poster: null }';
const OPENS = 'globalThis.opened = []; globalThis.indexedDB = { open: (n) => { opened.push(n); const rq = {}; queueMicrotask(() => rq.onerror?.()); return rq; }, databases: async () => [] };';

test('my GIFs in a browser: on a shared computer they stay in the page and never touch its disk', async () => {
  const { app } = await boot({ host: { web: true, site: 'example.test' } });
  const seen = await app.ev(`(async () => { ${OPENS} MyGifs.dbp = null; await MyGifs.put(${REC});
    return JSON.stringify([opened, (await MyGifs.list()).length, await MyGifs.exists()]); })()`);
  assert.deepEqual(JSON.parse(seen), [[], 1, true]);
});

test('my GIFs in a browser: "my computer" and the desktop app keep them on disk', async () => {
  for (const over of [{ host: { web: true, site: 'example.test' }, local: { 'haven.web.mode': 'persist' } }, {}]) {
    const { app } = await boot(over);
    assert.equal(await app.ev(`(async () => { ${OPENS} MyGifs.dbp = null; await MyGifs.list(); return JSON.stringify(opened); })()`), '["haven-my-gifs"]');
  }
});

test('my GIFs in a browser: signing out closes the open library, so its deletion is not held up', async () => {
  const { app } = await boot({ host: { web: true, site: 'example.test' }, local: { 'haven.web.mode': 'persist' } });
  const closed = await app.ev(`(async () => { let closed = 0; const db = { close: () => { closed++; } };
    globalThis.indexedDB = { open: () => { const rq = { result: db }; queueMicrotask(() => rq.onsuccess()); return rq; } };
    MyGifs.dbp = null; await MyGifs.db(); db.onversionchange(); return JSON.stringify([closed, MyGifs.dbp]); })()`);
  assert.deepEqual(JSON.parse(closed), [1, null]);
});

const gifFile = (g, name = 'r.gif') => ({ type: 'image/gif', name, size: g.length, arrayBuffer: async () => new Uint8Array(g).buffer, slice: (a, b) => ({ arrayBuffer: async () => new Uint8Array(g.slice(a, b)).buffer }) });
const paste = async (app, file) => {
  const ev = new (app.ctx.Event)('paste', { bubbles: true });
  ev.clipboardData = { files: [file] };
  app.q('.card[data-post="bp1"] .reply-row input').dispatchEvent(ev);
  await app.settle();
};
const staged = (app) => app.calls.filter((c) => c.cmd === 'stage_gif').map((c) => c.args.dataBase64);
const withReply = (be) => boot({ state: { feeds: { default: [BO_POST()] } }, be: { stage_gif: { ref: 'img_replyref', animated: true, bytes: 5 }, media_data_url: 'data:image/gif;base64,AAAA', ...be } });

test('an animated picture is shared smaller; one that cannot be is shared as it is, never as a still', async () => {
  const g = gif(2, 10), whole = Buffer.from(g).toString('base64');
  const smaller = (await withReply({ animated_prepare: { animated: true, tooLarge: false, bytes: 3, dataBase64: 'R0lG' } })).app;
  await paste(smaller, gifFile(g));
  assert.equal(lastCall(smaller, 'animated_prepare').args.dataBase64, whole);
  assert.deepEqual(staged(smaller), ['R0lG']);
  for (const be of [{ animated_prepare: { animated: true, tooLarge: false, bytes: 5, dataBase64: null } }, { animated_prepare: { animated: false, tooLarge: false, bytes: 5, dataBase64: null } }, { animated_prepare: () => { throw new Error('no'); } }]) {
    const { app } = await withReply(be);
    await paste(app, gifFile(g));
    assert.deepEqual(staged(app), [whole]);
    assert.equal(app.calls.filter((c) => c.cmd === 'add_media').length, 0);
  }
  const over = (await withReply({ animated_prepare: { animated: true, tooLarge: true, bytes: 5, dataBase64: null } })).app;
  await paste(over, gifFile(g));
  assert.deepEqual(staged(over), []);
  assert.equal(over.calls.filter((c) => c.cmd === 'add_media').length, 0, 'too large is said, not flattened');
});

test('re-optimize makes an animated picture smaller without a canvas, and leaves it alone when there is nothing to win', async () => {
  const url = 'data:image/gif;base64,' + Buffer.from(gif(2, 10)).toString('base64');
  const { app, be } = await boot({ be: { animated_prepare: { animated: true, tooLarge: false, bytes: 3, dataBase64: 'R0lG' } } });
  assert.equal(await app.ev(`smallerSharedImage(${JSON.stringify(url)})`), 'R0lG');
  be.animated_prepare = { animated: true, tooLarge: false, bytes: 3, dataBase64: null };
  await assert.rejects(app.ev(`smallerSharedImage(${JSON.stringify(url)})`));
  assert.equal(await app.ev(`smallerSharedImage("data:image/jpeg;base64,AAAA")`), 'AAAA', 'a photo still becomes a smaller photo');
});
