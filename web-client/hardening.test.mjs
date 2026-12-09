// web-client/hardening.test.mjs — the page's own guards, run offline.
//
//   node --test web-client/hardening.test.mjs
//
// web-host.js is loaded as-is into a fake window. The browser-only parts (Trusted Types, the CSP
// itself) are covered by the Chromium smoke; what is checked here is what can be checked without one.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const here = (f) => new URL(f, import.meta.url);
const read = (f) => readFileSync(here(f), 'utf8');

function loadHost({ href = 'https://haven.example/', framed = false, registerScope = 'https://haven.example/', registrations = [] } = {}) {
  const calls = { register: [], unregister: 0 };
  const win = {};
  win.window = win;
  win.top = framed ? {} : win;
  win.self = win;
  win.isSecureContext = true;
  win.location = new URL(href);
  win.document = {
    querySelector: () => null,
    currentScript: { src: href + 'r/abc/web-host.js' },
    documentElement: { replaceChildren: () => { calls.blanked = true; } },
    baseURI: href,
  };
  win.navigator = {
    userAgent: 'test',
    serviceWorker: {
      register: async (url, opts) => { calls.register.push([url, opts]); return { scope: registerScope, unregister: async () => { calls.unregister++; } }; },
      getRegistration: async () => registrations[0],
    },
  };
  win.localStorage = { removeItem() {}, getItem: () => null };
  win.fetch = async () => ({});
  win.console = { error() {}, log() {}, warn() {} };
  win.URL = URL; win.Request = class {}; win.DOMException = class extends Error { constructor(m, n) { super(m); this.name = n; } };
  vm.runInNewContext(read('./web-host.js'), win);
  return { win, calls };
}

test('the page does not run inside a frame', () => {
  assert.throws(() => loadHost({ framed: true }), /frame/);
});

test('window.opener is cleared at boot', () => {
  const { win } = loadHost();
  assert.equal(win.opener, null);
});

test('the service worker is registered at the page\'s own scope, and nowhere else', async () => {
  const { win, calls } = loadHost();
  const reg = await win.__HAVEN_HOLD_SCOPE__();
  assert.ok(reg);
  assert.equal(JSON.stringify(calls.register), JSON.stringify([['sw.js', { scope: './' }]]));
  assert.equal(calls.unregister, 0);
});

test('a registration the browser reports at a different scope is dropped', async () => {
  const { win, calls } = loadHost({ registerScope: 'https://haven.example/' + 'elsewhere/' });
  assert.equal(await win.__HAVEN_HOLD_SCOPE__(), null);
  assert.equal(calls.unregister, 1);
});

test('the worker is only ever registered while a browser stays linked, and unlinking removes it', () => {
  const src = read('./web-host.js');
  assert.match(src, /storage && storage\.mode === "persist"\) holdScope\(\)/);
  assert.match(src, /async function eraseEverything\(\) \{[\s\S]*releaseScope\(\)/);
});

test('turning notifications off tells the push worker before the browser unsubscribes, and tolerates a failure', () => {
  const src = read('./web-host.js');
  const fn = src.slice(src.indexOf('async function pushDisable()'), src.indexOf('async function pushRenew()'));
  const tell = fn.indexOf('engineCall("web_push_unregister", { endpoint: sub.endpoint }).catch(');
  const drop = fn.indexOf('sub.unsubscribe()');
  assert.ok(tell > 0 && drop > tell, 'the worker is told while the endpoint is still known, then the browser unsubscribes');
});

test('connections: https/wss anywhere, plain http only to this machine or the page\'s own origin, no credentials', () => {
  const { win } = loadHost();
  const ok = win.__HAVEN_CONNECTABLE__;
  assert.equal(ok('https://relay.example/x'), true);
  assert.equal(ok('wss://relay.example/x'), true);
  assert.equal(ok('http://relay.example/x'), false);
  assert.equal(ok('ws://relay.example/x'), false);
  assert.equal(ok('http://localhost:8674/x'), true);
  assert.equal(ok('https://user:pw@relay.example/'), false);
  assert.equal(ok('/mailbox'), true);
  assert.equal(ok('javascript:alert(1)'), false);
  assert.equal(ok('data:text/plain,x'), false);
  // A relay's own copy over plain http reaches itself.
  assert.equal(loadHost({ href: 'http://192.0.2.7:8674/app/' }).win.__HAVEN_CONNECTABLE__('http://192.0.2.7:8674/mailbox'), true);
});

test('no listener for window messages anywhere in the page\'s own code', () => {
  for (const f of ['../desktop/ui/app.js', './web-host.js', './storage.js', './sw.js']) {
    const src = read(f);
    assert.doesNotMatch(src, /addEventListener\(\s*["']message["']/, f);
    assert.doesNotMatch(src, /\bwindow\.onmessage\b|\bself\.onmessage\b/, f);
    assert.doesNotMatch(src, /\b(parent|opener|top)\.postMessage\b/, f);
    assert.doesNotMatch(src, /\bBroadcastChannel\b/, f);
  }
});

test('the content policy: no eval, nothing framed, Trusted Types required, same string everywhere it is used', () => {
  const csp = read('./csp.txt').trim();
  assert.ok(!csp.includes('\n'));
  for (const d of ["default-src 'self'", "object-src 'none'", "base-uri 'none'", "form-action 'none'", "frame-src 'none'", "manifest-src 'none'", "require-trusted-types-for 'script'", 'trusted-types default haven-parse', "script-src 'self' 'wasm-unsafe-eval'"]) {
    assert.ok(csp.includes(d), d);
  }
  assert.ok(!csp.includes("'unsafe-eval'"));
  assert.ok(!/script-src[^;]*'unsafe-inline'/.test(csp));
  // The one place the site's header and meta are written reads csp.txt, nothing else.
  const build = read('./build.sh');
  assert.match(build, /csp="\$\(tr -d '\\n' < "\$here\/csp\.txt"\)/);
  assert.ok(!/script-src 'self' 'wasm-unsafe-eval'; style-src/.test(build), 'build.sh must not carry its own copy of the policy');
});

test('index.html has no inline script and no inline handler', () => {
  const html = read('../desktop/ui/index.html');
  assert.doesNotMatch(html, /<script(?![^>]*\bsrc=)[^>]*>/i);
  assert.doesNotMatch(html, /\son[a-z]+\s*=/i);
});
