// verify-web-site.mjs against a local server that serves an unpacked archive the way a header-aware host does.
//   node --test Scripts/verify-web-site.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { verify, parseHeaders, expectedHeaders } from './verify-web-site.mjs';

const HEADERS = `/*
  X-Test: one
  Cache-Control: no-store
  ! Access-Control-Allow-Origin
/r/*
  Cache-Control: public, max-age=31536000, immutable
`;
function site() {
  const dir = mkdtempSync(join(tmpdir(), 'site-'));
  const put = (p, c) => { mkdirSync(dirname(join(dir, p)), { recursive: true }); writeFileSync(join(dir, p), c); };
  put('index.html', '<html><script src="r/abc/app.js"></script></html>');
  put('r/abc/app.js', 'console.log(1)');
  put('sw.js', '//sw');
  put('_headers', HEADERS);
  put('_redirects', '/open/* https://example.org/open/:splat 302\n');
  return { dir, put };
}
async function serve(dir, { mutate = () => {}, extra = {} } = {}) {
  const srv = http.createServer((q, r) => {
    const path = decodeURIComponent(new URL(q.url, 'http://x').pathname);
    if (path.startsWith('/open/')) { r.statusCode = 302; r.setHeader('location', 'https://example.org' + path); return r.end(); }
    const rel = path === '/' ? 'index.html' : path.slice(1);
    if (rel.startsWith('_') || !existsSync(join(dir, rel)) && !extra[rel]) { r.statusCode = 404; return r.end('no'); }
    const { want } = expectedHeaders(parseHeaders(HEADERS), path);
    for (const [k, v] of want) r.setHeader(k, v);
    mutate(r, rel);
    r.end(extra[rel] ?? readFileSync(join(dir, rel)));
  }).listen(0);
  await new Promise((ok) => srv.once('listening', ok));
  return { base: `http://127.0.0.1:${srv.address().port}/`, close: () => srv.close() };
}
const quiet = { log() {} };

test('an exact copy verifies', async () => {
  const { dir } = site(); const s = await serve(dir);
  assert.deepEqual(await verify(dir, s.base, quiet), []); s.close();
});
test('a changed file is caught', async () => {
  const { dir } = site(); const s = await serve(dir, { extra: { 'r/abc/app.js': 'evil()' } });
  assert.match((await verify(dir, s.base, quiet)).join('\n'), /DIFFERS  r\/abc\/app\.js/); s.close();
});
test('a page that names a file the archive lacks is caught', async () => {
  const { dir } = site(); const s = await serve(dir, { extra: { 'index.html': '<html><script src="r/abc/app.js"></script><script src="r/abc/extra.js"></script></html>' } });
  const out = (await verify(dir, s.base, quiet)).join('\n');
  assert.match(out, /EXTRA .*extra\.js/); assert.match(out, /DIFFERS  index\.html/); s.close();
});
test('a wrong or added header is caught', async () => {
  const { dir } = site();
  const s = await serve(dir, { mutate: (r) => { r.setHeader('X-Test', 'two'); r.setHeader('Access-Control-Allow-Origin', '*'); } });
  const out = (await verify(dir, s.base, quiet)).join('\n');
  assert.match(out, /x-test: got "two"/); assert.match(out, /access-control-allow-origin must be absent/); s.close();
});
test('a file the host serves that the archive does not have is caught', async () => {
  const { dir } = site(); const s = await serve(dir, { extra: { 'verify-probe-missing.html': '<html>x</html>' } });
  assert.match((await verify(dir, s.base, quiet)).join('\n'), /UNLISTED verify-probe-missing\.html/); s.close();
});
test('a wrong redirect is caught', async () => {
  const { dir, put } = site(); put('_redirects', '/open/* https://elsewhere.example/:splat 302\n');
  const s = await serve(dir);
  assert.match((await verify(dir, s.base, quiet)).join('\n'), /REDIRECT \/open\/verify-probe/); s.close();
});
