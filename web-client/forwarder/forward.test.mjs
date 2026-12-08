// The old-address forwarder erases the old client's data. Run offline with fake browser storage.
//   node --test web-client/forwarder/forward.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const store = (init = {}) => {
  const m = new Map(Object.entries(init));
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k), key: (i) => [...m.keys()][i] ?? null, get length() { return m.size; }, keys: () => [...m.keys()].sort() };
};

function load({ listable = true, blockDelete = false } = {}) {
  const deleted = [], unregistered = [], unsubscribed = [];
  const win = {
    location: { href: 'https://example.test/apps/haven/app/' },
    localStorage: store({ 'haven-theme': 'dark', 'haven.web.mode': 'persist', 'haven.web.sessions': '["haven-session-abc"]', 'other-site': 'keep' }),
    sessionStorage: store({ 'haven.web.session': '{}', 'haven-hidden': '[]', 'other-session': 'keep' }),
    indexedDB: {
      deleteDatabase: (name) => { deleted.push(name); const req = {}; queueMicrotask(() => (blockDelete ? req.onblocked?.() : req.onsuccess?.())); if (blockDelete) queueMicrotask(() => req.onsuccess?.()); return req; },
      ...(listable ? { databases: async () => [{ name: 'haven' }, { name: 'haven-session-xyz' }, { name: 'someone-elses' }] } : {}),
    },
    navigator: { serviceWorker: { getRegistrations: async () => [
      { scope: 'https://example.test/apps/haven/app/', pushManager: { getSubscription: async () => ({ unsubscribe: async () => { unsubscribed.push('app'); } }) }, unregister: async () => { unregistered.push('app'); } },
      { scope: 'https://example.test/', pushManager: { getSubscription: async () => null }, unregister: async () => { unregistered.push('other-page'); } },
    ] } },
    document: { getElementById: () => null },
  };
  win.window = win;
  win.URL = URL;
  vm.runInNewContext(readFileSync(new URL('./forward.js', import.meta.url), 'utf8'), win);
  return { win, deleted, unregistered, unsubscribed };
}

test('it unsubscribes push, unregisters the worker, deletes every Haven database and key, and nothing else', async () => {
  const { win, deleted, unregistered, unsubscribed } = load();
  assert.equal(await win.__HAVEN_FORWARD__.erase(), true);
  assert.deepEqual(unsubscribed, ['app']);
  assert.deepEqual(unregistered, ['app']);
  assert.deepEqual([...new Set(deleted)].sort(), ['haven', 'haven-session-abc', 'haven-session-xyz']);
  assert.deepEqual(win.localStorage.keys(), ['other-site']);
  assert.deepEqual(win.sessionStorage.keys(), ['other-session']);
});

test('where databases cannot be listed it still deletes the main one and the recorded sessions', async () => {
  const { win, deleted } = load({ listable: false });
  assert.equal(await win.__HAVEN_FORWARD__.erase(), true);
  assert.deepEqual([...new Set(deleted)].sort(), ['haven', 'haven-session-abc']);
});

test('a database held open by another tab is reported, not claimed as cleared', async () => {
  const { win } = load({ blockDelete: true });
  assert.equal(await win.__HAVEN_FORWARD__.erase(), false);
});

test('the page forwards no query or fragment and does not redirect by itself', () => {
  const js = readFileSync(new URL('./forward.js', import.meta.url), 'utf8');
  const html = readFileSync(new URL('./index.html', import.meta.url), 'utf8');
  assert.doesNotMatch(js, /location\.(hash|search|replace|assign|href\s*=)/);
  assert.doesNotMatch(html, /http-equiv="refresh"/i);
  assert.match(html, /script-src 'self'/);
  assert.doesNotMatch(html, /<script(?![^>]*\bsrc=)/i);
  assert.match(html, /href="https:\/\/haven\.wemiller\.com\/"/);
});
