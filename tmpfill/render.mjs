// The desktop and web feed in real browsers, before and after: is there plain black beside a video?
import { createRequire } from 'node:module';
import { createServer } from 'node:http';
import { readFileSync, mkdirSync, existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { fakeBackend, post } from '../desktop/ui-test/uiharness.mjs';
const { chromium, webkit } = createRequire(import.meta.url)(process.env.PW);
const out = 'fill-out'; mkdirSync(out, { recursive: true });
const clip = (n, w, h) => { const f = `${out}/${n}.webm`; execFileSync('ffmpeg', ['-loglevel', 'error', '-y', '-f', 'lavfi', '-i', `color=c=0x909090:s=${w}x${h}:d=2`, '-c:v', 'libvpx', '-pix_fmt', 'yuv420p', '-b:v', '300k', f]); return 'data:video/webm;base64,' + readFileSync(f).toString('base64'); };
const still = (n, w, h) => { const f = `${out}/${n}.jpg`; execFileSync('ffmpeg', ['-loglevel', 'error', '-y', '-f', 'lavfi', '-i', `color=c=0xff8000:s=${w}x${h}`, '-frames:v', '1', f]); return 'data:image/jpeg;base64,' + readFileSync(f).toString('base64'); };
const shapes = { wide: [1280, 720], tall: [720, 1280], square: [960, 960], smallwide: [160, 90], smalltall: [90, 160] };
const files = {}; for (const [n, [w, h]] of Object.entries(shapes)) { files['vid_' + n] = clip(n, w, h); files['img_' + n] = still(n, w, h); }
const types = { js: 'text/javascript', css: 'text/css', html: 'text/html' };
let bad = 0;
for (const [version, root] of [['after', 'desktop/ui']]) {
  const srv = createServer((q, r) => { const p = root + (q.url === '/' ? '/index.html' : q.url.split('?')[0]); if (!existsSync(p)) { r.writeHead(404); return r.end(); } r.writeHead(200, { 'content-type': types[p.split('.').pop()] || 'application/octet-stream' }); r.end(readFileSync(p)); }).listen(0);
  const base = `http://127.0.0.1:${srv.address().port}/`;
  for (const [bn, bt] of [['chromium', chromium], ['webkit', webkit]]) {
    const b = await bt.launch();
    for (const state of ['here', 'loading']) for (const still of [true, false]) for (const first of Object.keys(shapes)) for (const alone of [false, true]) {
      if (!still || first === 'square') continue;
      const names = [first, ...(alone ? [] : ['wide', 'tall', 'square'].filter((x) => x !== first))];
      const media = names.flatMap((n) => still ? [`img_${n}`, `poster:vid_${n}:img_${n}`, `vid_${n}`] : [`vid_${n}`]);
      const { be } = fakeBackend({ state: { feeds: { default: [post({ media })] } } });
      Object.assign(be, { media_evicted_size: null, media_data_url: ({ reference }) => state === 'loading' && reference.startsWith('vid_') ? null : files[reference] ?? null });
      const page = await b.newPage({ viewport: { width: 1000, height: 900 } });
      await page.exposeFunction('__inv', (c, a) => { const v = be[c]; return typeof v === 'function' ? v(a) ?? null : v ?? null; });
      await page.addInitScript(() => { localStorage.setItem('haven-terms-accepted-version', '99'); localStorage.setItem('haven-named-nudged', '1');
        window.__TAURI__ = { core: { invoke: async (c, a) => { if (c === 'engine_invoke') throw 'unknown-command'; return window.__inv(c, a || {}); } }, event: { listen: async () => () => {} }, opener: { openUrl() {} }, dialog: { open: async () => null } }; });
      const said = []; page.on('console', (m) => said.push(m.text())); page.on('pageerror', (e) => said.push('ERR ' + e.message));
      await page.goto(base);
      const el = page.locator('#view-circle .media-page').first();
      try { await el.waitFor({ timeout: 15000 }); } catch (e) {
        await page.screenshot({ path: `${out}/failed.png` });
        console.log(said.slice(0, 20).join('\n'), await page.evaluate(() => document.body.innerText.slice(0, 600) + ' :: ' + (document.querySelector('.media-page')?.outerHTML || document.querySelector('#view-circle')?.outerHTML || '').slice(0, 1500)));
        throw e;
      }
      await page.waitForTimeout(state === 'loading' ? 2500 : 1500);
      const name = `${version}-${bn}-${state}-${still ? 'still' : 'nostill'}-${first}-${alone ? 'alone' : 'set'}`;
      const png = (await el.screenshot({ path: `${out}/${name}.png` })).toString('base64');
      const edges = await page.evaluate(async (d) => { const i = new Image(); i.src = 'data:image/png;base64,' + d; await i.decode(); const c = document.createElement('canvas'); c.width = i.width; c.height = i.height; const g = c.getContext('2d'); g.drawImage(i, 0, 0);
        return [[.4, .04], [.4, .96], [.04, .5], [.96, .5]].map(([x, y]) => [...g.getImageData(Math.round(x * i.width), Math.round(y * i.height), 1, 1).data].slice(0, 3)); }, png);
      const black = edges.some((e) => Math.max(...e) < 12), dark = edges.some((e) => Math.max(...e) < 100);
      console.log(black ? 'BLACK' : dark ? 'soft ' : 'fill ', name, JSON.stringify(edges));
      if (version === 'after' && (black || (dark && still))) bad++;
      await page.close();
    }
    await b.close();
  }
  srv.close();
}
execFileSync('bash', ['-c', `cd ${out} && ffmpeg -loglevel error -y -pattern_type glob -i '*.png' -vf 'scale=220:200:force_original_aspect_ratio=decrease,pad=230:210:(ow-iw)/2:(oh-ih)/2:0x2040ff,tile=8x4' -frames:v 1 -q:v 6 sheet.jpg`]);
console.log('SHEET ' + readFileSync(out + '/sheet.jpg').toString('base64').replace(/(.{3000})/g, '$1\nSHEET '));
console.log(bad ? `${bad} pages still plain` : 'every page is filled');
process.exit(bad ? 1 : 0);
