// desktop/ui-test/app.webclient.test.mjs — what the page does in a browser, where it matters what
// it asks for and when: low-bandwidth loading, the profile's media, redraws, songs, swipes and the
// media viewer. The same things in real browsers with real bytes: web-client/smoke/media.mjs.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { boot, post, NOW, J, tab } from './uiharness.mjs';

const WEB = { web: true, site: 'example.test' };
const story = (id, over = {}) => post({ id, story: true, media: [`img_${id}`], created_at: NOW - 1000, ...over });
const wants = (app) => app.calls.filter((c) => c.cmd === 'media_want').flatMap((c) => J(c.args.references));

/** An IntersectionObserver the test drives: `show(el, visible)` tells every watcher of `el`. */
function observers(app) {
  const all = [];
  app.ctx.IntersectionObserver = class {
    constructor(cb, opts) { this.cb = cb; this.opts = opts; this.seen = new Set(); all.push(this); }
    observe(el) { this.seen.add(el); }
    unobserve(el) { this.seen.delete(el); }
    disconnect() { this.seen.clear(); }
  };
  return (el, visible = true) => {
    for (const o of all) if (o.seen.has(el)) o.cb([{ target: el, isIntersecting: visible }]);
  };
}

/** A browser on the You tab, holding `thumb:` but not the full photo of one post. */
async function lowBandwidth() {
  const { app, s } = await boot({
    host: WEB,
    state: { feeds: { default: [] } },
    be: { media_data_url: ({ reference }) => (reference === 'img_small' ? 'data:image/jpeg;base64,AA' : null) },
  });
  const show = observers(app); // before the first placeholder makes its watcher
  s.feeds.default = [post({ media: ['img_full', 'thumb:img_full:img_small'] })];
  await tab(app, 'you');
  await app.settle();
  return { app, show, box: () => app.q('#view-you .media-evicted') };
}

test('web: the small picture is asked for at once, the full one only after the reader stays on it', async () => {
  const { app, show, box } = await lowBandwidth();
  const tile = box();
  assert.ok(tile, 'a placeholder stands in');
  assert.deepEqual(wants(app), [], 'nothing before it is on screen');
  show(tile);
  await app.settle();
  assert.deepEqual(wants(app), ['img_small'], 'on screen: the small picture only');
  await app.timers.advance(500);
  assert.ok(!wants(app).includes('img_full'), 'half a second is a reader passing by');
  await app.timers.advance(400);
  assert.ok(wants(app).includes('img_full'), 'staying asks for the full photo');
  assert.ok(box().querySelector('img'), 'and the small picture is what shows meanwhile');
});

test('web: scrolling past before the pause never asks for the full photo', async () => {
  const { app, show, box } = await lowBandwidth();
  const tile = box();
  show(tile);
  await app.timers.advance(300);
  show(tile, false);
  await app.timers.advance(5000);
  assert.ok(!wants(app).includes('img_full'), J(wants(app)).join());
});

test('web: a tile still on screen and still missing is asked for again', async () => {
  const { app, show, box } = await lowBandwidth();
  const tile = box();
  tile.getBoundingClientRect = () => ({ top: 10, bottom: 200, left: 10, right: 300, width: 290, height: 190 });
  show(tile);
  await app.timers.advance(1000);
  const before = wants(app).filter((r) => r === 'img_full').length;
  await app.timers.advance(30_000);
  assert.ok(wants(app).filter((r) => r === 'img_full').length > before, 'a kept story gets no other retry');
});

test('web: what the cache dropped loads again by itself, with no Download button', async () => {
  const { app, s } = await boot({ host: WEB, state: { feeds: { default: [] } }, be: { media_data_url: null, media_evicted_size: 20 * 1024 * 1024 } });
  const show = observers(app);
  s.feeds.default = [post({ media: ['img_dropped'] })];
  await tab(app, 'you');
  await app.settle();
  const box = app.q('#view-you .media-evicted');
  assert.doesNotMatch(box.textContent, /Download/);
  show(box);
  await app.timers.advance(900);
  assert.ok(wants(app).includes('img_dropped'));
});

test('web: a tile that is slow to arrive is not given up on', async () => {
  const { app, s, be } = await boot({ host: WEB, state: { feeds: { default: [] } }, be: { media_data_url: null, media_evicted_size: null } });
  const show = observers(app);
  s.feeds.default = [post({ media: ['img_slow'] })];
  await tab(app, 'you');
  await app.settle();
  const box = () => app.q('#view-you .media-evicted');
  show(box());
  for (let i = 0; i < 40; i++) await app.timers.advance(2000);
  assert.ok(box().querySelector('button.media-mark.failed'), 'it says so, in the corner');
  be.media_data_url = 'data:image/jpeg;base64,AA';
  await app.timers.advance(11_000);
  await app.settle();
  assert.equal(box(), null, 'and the picture still appears when it lands');
});

test('web: a corner mark tells a picture on its way from one that is stuck, and a tap retries', async () => {
  let state = 'loading';
  const { app, s } = await boot({ host: WEB, state: { feeds: { default: [] } }, be: { media_data_url: null, media_evicted_size: null, media_state: () => state } });
  const show = observers(app);
  s.feeds.default = [post({ media: ['img_x'] })];
  await tab(app, 'you');
  await app.settle();
  const box = () => app.q('#view-you .media-evicted');
  assert.equal(box().querySelector('.media-mark'), null, 'nothing before it is asked for');
  show(box());
  await app.timers.advance(1200);
  await app.settle();
  assert.ok(box().querySelector('div.media-mark .spinner'), 'on its way');
  state = 'no_key';
  await app.timers.advance(2100);
  await app.settle();
  const stuck = box().querySelector('button.media-mark.no_key');
  assert.ok(stuck, 'stuck, with a different mark');
  assert.equal(box().querySelectorAll('.media-mark').length, 1);
  assert.match(stuck.getAttribute('title'), /key/i);
  stuck.click();
  await app.settle();
  assert.ok(app.calls.some((c) => c.cmd === 'media_retry' && c.args.reference === 'img_x'));
  assert.equal(app.q('#modal-root .media-viewer'), null, 'the tap is the mark’s, not the picture’s');
});

test('a feed that changes keeps the cards that did not, and where the reader scrolled to meanwhile', async () => {
  let scrollDuringRebuild = null;
  const { app, s } = await boot({
    state: { feeds: { default: [post({ id: 'same' }), post({ id: 'edited', body: 'before' })] } },
    be: { reports: () => { scrollDuringRebuild?.(); return []; } },
  });
  await app.settle();
  const card = (id) => app.q(`#view-circle .card[data-post="${id}"]`);
  const same = card('same');
  const edited = card('edited');
  const root = app.q('#view-circle');
  root.scrollTop = 100;
  scrollDuringRebuild = () => { root.scrollTop = 640; };
  s.feeds.default = [post({ id: 'new' }), post({ id: 'same' }), post({ id: 'edited', body: 'after' })];
  await app.ev('renderFeed()');
  await app.settle();
  assert.ok(card('same') === same, 'the unchanged post is the same node');
  assert.ok(card('edited') !== edited, 'the edited one is rebuilt');
  assert.match(card('edited').textContent, /after/);
  assert.ok(card('new'));
  assert.equal(root.scrollTop, 640, 'not thrown back to where the rebuild began');
});

test('a picture that arrives keeps its place until it has a height of its own', async () => {
  const { app, s, be } = await boot({ host: WEB, state: { feeds: { default: [] } }, be: { media_data_url: null, media_evicted_size: null } });
  const show = observers(app);
  s.feeds.default = [post({ media: ['img_late'] })];
  await tab(app, 'you');
  await app.settle();
  const box = app.q('#view-you .media-evicted');
  Object.defineProperty(box, 'offsetHeight', { configurable: true, get: () => 420 });
  const page = box.parentElement;
  show(box);
  be.media_data_url = 'data:image/jpeg;base64,AA';
  await app.timers.advance(1200);
  await app.settle();
  const img = page.querySelector('img:not(.media-backdrop)');
  assert.ok(img && !page.querySelector('.media-evicted'), 'swapped in');
  assert.equal(img.style.minHeight, '420px', 'no collapse while it decodes');
  img.dispatchEvent(new app.ctx.Event('load'));
  assert.ok(!img.style.minHeight, 'then it takes its own shape');
});

test('a rebuild puts the reader back at once, never as a smooth scroll', async () => {
  const { app, s } = await boot({ state: { feeds: { default: [post({ id: 'a' })] } } });
  await app.settle();
  for (const view of ['circle', 'you']) {
    await tab(app, view);
    await app.settle();
    const root = app.q(`#view-${view}`);
    let top = 900;
    const moves = [];
    Object.defineProperty(root, 'scrollTop', { configurable: true, get: () => top, set: (v) => { top = v; moves.push(root.style.scrollBehavior); } });
    s.feeds.default = [post({ id: 'a', body: `changed for ${view}` })];
    await app.ev(view === 'circle' ? 'renderFeed()' : 'renderYou()');
    await app.settle();
    assert.ok(moves.length, `${view}: the reader is put back`);
    assert.ok(moves.every((b) => b === 'auto'), `${view}: ${J(moves)}`);
    assert.ok(!root.style.scrollBehavior, `${view}: the reader's own scrolling stays smooth`);
  }
});

test('my video post says how far its upload is while friends cannot play it, then stops saying so', async () => {
  let held = [{ id: 'mine', fraction: 0.4 }];
  const { app } = await boot({
    state: { feeds: { default: [post({ id: 'mine', is_me: true, media: ['vid_1'] })] } },
    be: { held_posts: () => held, media_data_url: null, media_evicted_size: null },
  });
  await app.timers.advance(100);
  await app.settle();
  const notice = () => app.q('#view-circle .card[data-post="mine"] .held-notice');
  assert.match(notice().textContent, /40%/);
  assert.match(notice().textContent, /once they can play it/i);
  held = [{ id: 'mine', fraction: null }];
  await app.timers.advance(2100);
  await app.settle();
  assert.doesNotMatch(notice().textContent, /%/, 'nothing to measure yet is not 0%');
  held = [];
  await app.timers.advance(2100);
  await app.settle();
  assert.ok(notice().hidden, 'released: the notice goes');
});

test('the spinner the page opens with is gone once there is something to show', async () => {
  const html = readFileSync(new URL('../ui/index.html', import.meta.url), 'utf8');
  assert.match(html, /<div id="boot-splash"[^>]*><div class="spinner">/, 'in the page itself, before any script');
  const { app } = await boot({ host: WEB });
  assert.equal(app.q('#boot-splash'), null);
});

test("the profile asks each post's and story's own circle for its media", async () => {
  const { app } = await boot({
    state: {
      circles: [{ id: 'default', name: 'My Circle', member_count: 1 }, { id: 'fam', name: 'Family', member_count: 2 }],
      feeds: { default: [post({ id: 'a', media: ['img_a'] })], fam: [post({ id: 'b', media: ['img_b'] }), story('c')] },
    },
    be: { media_data_url: 'data:image/jpeg;base64,AA' },
  });
  app.calls.length = 0;
  await tab(app, 'you');
  await app.settle();
  const asked = (ref) => [...new Set(app.calls.filter((c) => c.cmd === 'media_data_url' && c.args.reference === ref).map((c) => c.args.circleId))];
  assert.deepEqual(asked('img_a'), ['default']);
  assert.deepEqual(asked('img_b'), ['fam'], 'the first circle used to claim every tile');
  assert.deepEqual(asked('img_c'), ['fam']);
});

test('the profile is not rebuilt by a sync update that changes nothing, and is by one that does', async () => {
  const { app, s } = await boot({ state: { feeds: { default: [post({ media: ['img_1', 'img_2'] })] } }, be: { media_data_url: 'data:image/jpeg;base64,AA' } });
  await tab(app, 'you');
  await app.settle();
  const card = app.q('#view-you .card[data-post="p1"]');
  await app.ev('renderYou()');
  await app.settle();
  assert.equal(app.q('#view-you .card[data-post="p1"]'), card, 'same node: the carousel keeps its place');
  s.feeds.default = [post({ body: 'edited', media: ['img_1', 'img_2'] })];
  await app.ev('renderYou()');
  await app.settle();
  assert.notEqual(app.q('#view-you .card[data-post="p1"]'), card);
});

test('a carousel has previous and next buttons, hidden at its ends', async () => {
  const { app } = await boot({ state: { feeds: { default: [post({ media: ['img_1', 'img_2'] })] } } });
  const media = app.q('.card[data-post="p1"] .post-media.carousel');
  assert.equal(media.querySelector('.carousel-arrow.prev').style.display, 'none');
  assert.notEqual(media.querySelector('.carousel-arrow.next').style.display, 'none');
});

test('swiping a carousel stops the video on the slide left behind', async () => {
  const { app } = await boot({
    state: { feeds: { default: [post({ media: ['vid_1', 'vid_2'] })] } },
    be: { media_data_url: 'data:video/mp4;base64,AA' },
  });
  const media = app.q('.card[data-post="p1"] .post-media.carousel');
  const track = media.querySelector('.track');
  const videos = [...track.querySelectorAll('video')];
  assert.equal(videos.length, 2);
  const stopped = [];
  videos.forEach((v, i) => {
    Object.defineProperty(v, 'paused', { configurable: true, get: () => false });
    v.pause = () => stopped.push(i);
  });
  Object.defineProperty(track, 'clientWidth', { configurable: true, get: () => 300 });
  track.scrollLeft = 300;
  track.dispatchEvent(new app.ctx.Event('scroll'));
  assert.deepEqual([...new Set(stopped)], [0], 'the first stops, the one swiped to is left alone');
  assert.equal(app.ev('shownVideo(document.querySelector(".card[data-post=\\"p1\\"]"))'), videos[1], 'and autoplay now means the second');
});

const fillSet = async (over = {}) => {
  const media = ['img_still', 'poster:vid_wide:img_still', 'vid_wide', 'vid_tall'];
  const { app } = await boot({
    state: { feeds: { default: [post({ media })] } },
    be: { media_data_url: ({ reference }) => (over[reference] !== undefined ? over[reference] : `data:x/${reference};base64,AA`), media_evicted_size: null },
  });
  await app.timers.advance(100);
  await app.settle();
  const pages = app.qa('.card[data-post="p1"] .media-page');
  // The shape a set's page has on screen; the stand-in page has none of its own.
  for (const p of pages) { p.clientWidth = 300; p.clientHeight = 375; }
  return { app, pages };
};
const decoded = async (app, v, w, h) => { v.videoWidth = w; v.videoHeight = h; v.dispatchEvent(new app.ctx.Event('loadedmetadata')); await app.settle(); };

test('a wide video in a tall page has its still, blurred, around it', async () => {
  const { app, pages } = await fillSet();
  await decoded(app, pages[0].querySelector('video'), 1920, 1080);
  assert.match(pages[0].querySelector('.media-backdrop')?.src || '', /img_still/);
});

test('a small video is drawn larger by its own box, so no black of its own covers what is around it', async () => {
  const { app, pages } = await fillSet();
  const [wide, tall] = pages.map((p) => p.querySelector('video'));
  await decoded(app, wide, 160, 90);
  await decoded(app, tall, 90, 160);
  assert.deepEqual([wide.style.width, wide.style.height], ['300px', 'auto'], 'as wide as the page');
  assert.deepEqual([tall.style.width, tall.style.height], ['211px', 'auto'], 'as tall as the page');
  assert.ok(!wide.style.objectFit && !tall.style.objectFit);
});

test('a video still on its way has its still around the small picture too', async () => {
  const { app, pages } = await fillSet({ vid_wide: null });
  assert.ok(pages[0].querySelector('.media-evicted'), 'it is still loading');
  assert.equal(pages[0].querySelector('.media-backdrop'), null);
  pages[0].dispatchEvent(new app.ctx.Event('haven:still'));
  await app.settle();
  assert.match(pages[0].querySelector('.media-backdrop')?.src || '', /img_still/);
});

test('what shows around media before its backdrop is there is never black', () => {
  const css = readFileSync(new URL('../ui/styles.css', import.meta.url), 'utf8');
  const page = css.match(/\n\.post-media \.media-page \{[^}]*\}/)[0];
  assert.doesNotMatch(page, /background:\s*(#000|black)/);
});

async function gridPost() {
  const refs = Array.from({ length: 12 }, (_, i) => `img_${i}`);
  const { app } = await boot({ state: { feeds: { default: [post({ media: refs })] } }, be: { media_data_url: 'data:image/jpeg;base64,AA' } });
  const tile = app.qa('.card[data-post="p1"] .post-media.masonry img')[4];
  return { app, tile };
}

test('clicking a grid tile opens the viewer on that photo', async () => {
  const { app, tile } = await gridPost();
  tile.click();
  await app.timers.advance(400);
  assert.ok(app.q('#modal-root .media-viewer'), 'the viewer is open');
  assert.equal(app.q('.viewer-count').textContent, '5 / 12');
  const filled = app.qa('.viewer-slide').filter((sl) => sl.children.length).length;
  assert.equal(filled, 3, 'only the photo and its neighbors are loaded');
});

test('a double click is still the heart, not the viewer', async () => {
  const { app, tile } = await gridPost();
  tile.click();
  tile.dispatchEvent(new app.ctx.Event('dblclick', { bubbles: true }));
  await app.timers.advance(400);
  assert.equal(app.q('#modal-root .media-viewer'), null);
});

test("with one person's stories on show, a sideways swipe moves one story", async () => {
  const { app } = await boot();
  const list = ['s1', 's2', 's3'].map((id) => story(id));
  app.ev(`viewStories(${JSON.stringify(list)}, 0)`);
  await app.settle();
  const on = () => app.qa('.story-progress .seg.on').length;
  const stage = app.q('.story-stage');
  const swipe = async (deltaX) => {
    stage.dispatchEvent(Object.assign(new app.ctx.Event('wheel', { bubbles: true, cancelable: true }), { deltaX, deltaY: 0 }));
    await app.settle();
  };
  assert.equal(on(), 1);
  await swipe(200);
  assert.equal(on(), 2, 'it used to skip the whole person, which closed the viewer');
  await swipe(200);
  assert.equal(on(), 2, "the same gesture's momentum does nothing");
  await app.timers.advance(300);
  await swipe(-200);
  assert.equal(on(), 1);
});

test('web: a song waits for the sound switch; the desktop app plays it either way', async () => {
  const web = await boot({ host: WEB });
  const desktop = await boot();
  assert.equal(web.app.ev('deviceLikelySilent()'), true);
  assert.equal(desktop.app.ev('deviceLikelySilent()'), false);
});

test('both places the web policy is written allow blob: and Apple preview audio, and no data: media', () => {
  const read = (p) => readFileSync(new URL(`../../${p}`, import.meta.url), 'utf8');
  const media = (text) => /media-src ([^;"]+);/.exec(text)[1].trim();
  // The policy is written once, in web-client/csp.txt; the site build and the relay's bundle both read it.
  const relay = media(read('web-client/csp.txt'));
  assert.ok(/csp\.txt/.test(read('web-client/build.sh')), 'the site build reads the one policy file');
  assert.equal(media(read('core/haven-net/src/webbundle.rs')), relay, 'a relay and a web site serve the same policy');
  assert.deepEqual(relay.split(' '), ["'self'", 'blob:', 'https://*.itunes.apple.com', 'https://*.mzstatic.com']);
});

/** A friend with a photo, as the roster carries one. */
const PAL = { id_hex: 'a'.repeat(64), name: 'Pal', avatar: 'data:image/jpeg;base64,AA', emoji: '', bio: '', link: '', verify_hex: '' };

test('web: a friend\'s photo shows on their post, their story ring and their conversation', async () => {
  const them = { is_me: false, author_name: 'Pal', author_short: PAL.id_hex.slice(0, 8) };
  const dm = { circle_id: `dm:${PAL.id_hex}-${'b'.repeat(64)}`, name: 'Pal P.', last_body: 'hi', last_at: NOW, unread: 0 };
  const { app } = await boot({
    host: WEB,
    state: { feeds: { default: [post({ id: 'p1', ...them }), story('s1', them)] } },
    be: { contacts: () => [PAL], dm_threads: () => [dm] },
  });
  await tab(app, 'circle');
  await app.settle();
  assert.ok(app.q('#view-circle .post .avatar img'), 'their post');
  assert.ok(app.q('#view-circle .story-ring.cover img'), 'their story ring');
  await tab(app, 'messages');
  await app.settle();
  assert.ok(app.q('#view-messages .thread-item .avatar img'), 'their conversation, by who is in it');
});
