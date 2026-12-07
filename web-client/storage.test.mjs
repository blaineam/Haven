// web-client/storage.test.mjs — what a browser keeps after Start over, unlinking, or a public
// computer session, run offline with in-memory Web Storage.
//
//   node --test web-client/storage.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';

function webStorage(init = {}) {
  const m = new Map(Object.entries(init));
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k),
    key: (i) => [...m.keys()][i] ?? null, get length() { return m.size; }, keys: () => [...m.keys()].sort(),
  };
}

const deleted = [];
globalThis.indexedDB = { deleteDatabase: (name) => { deleted.push(name); const req = {}; queueMicrotask(() => req.onsuccess?.()); return req; } };
globalThis.performance = { getEntriesByType: () => [{ type: 'navigate' }] };
const storage = await import('./storage.js');

const NOTES = { 'haven-dm-pinned': '["dm:a-b"]', 'haven-circle-nick': '{"c":"Family"}', 'haven-hidden': '["p1"]', 'haven.mediaSizes': '{"img_a":"1,1"}', 'haven-mic-device': 'mic1' };
const COSMETIC = { 'haven-theme': 'dark', 'haven-palette': 'sunset', 'haven-terms-accepted-version': '3' };

test('Start over / unlink clears every key the page keeps, in both stores', async () => {
  globalThis.localStorage = webStorage({ ...NOTES, ...COSMETIC, 'haven.web.mode': 'persist', 'haven.web.sessions': '["haven-session-x"]', 'other-site-key': 'keep' });
  globalThis.sessionStorage = webStorage({ 'haven-hidden': '["p2"]', 'haven.web.removed': '1', 'haven.web.session': '{"db":"haven-session-y","key":"AA=="}' });
  await storage.eraseStorage();
  assert.deepEqual(localStorage.keys(), ['other-site-key'], 'nothing of Haven\'s is left; other sites\' keys are untouched');
  assert.deepEqual(sessionStorage.keys(), ['haven.web.removed'], 'only the "why was I unlinked" note survives, for the next screen');
  assert.ok(deleted.includes('haven') && deleted.includes('haven-session-x') && deleted.includes('haven-session-y'));
});

test('outside "my computer" mode, notes an older version left in localStorage are dropped', async () => {
  globalThis.localStorage = webStorage({ ...NOTES, ...COSMETIC });
  globalThis.sessionStorage = webStorage();
  assert.equal(await storage.resumeMode(), null);
  assert.deepEqual(localStorage.keys().filter((k) => k !== 'haven.web.sessions'), Object.keys(COSMETIC).sort(), 'only how the page looks is kept');
});

test('"my computer" mode keeps its notes', async () => {
  globalThis.localStorage = webStorage({ ...NOTES, 'haven.web.mode': 'persist' });
  globalThis.sessionStorage = webStorage();
  assert.equal(await storage.resumeMode(), 'persist');
  for (const k of Object.keys(NOTES)) assert.ok(localStorage.getItem(k) !== null, k);
});
