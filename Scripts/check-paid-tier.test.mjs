// node --test Scripts/check-paid-tier.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, copyFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const here = new URL('.', import.meta.url).pathname;
const spec = join(here, '..', 'docs/paid-tier.json');
function tree(files = {}) {
  const d = mkdtempSync(join(tmpdir(), 'paid-'));
  mkdirSync(join(d, 'docs'));
  copyFileSync(spec, join(d, 'docs/paid-tier.json'));
  for (const [p, c] of Object.entries(files)) {
    mkdirSync(join(d, p, '..'), { recursive: true });
    writeFileSync(join(d, p), c);
  }
  return d;
}
const run = (d) => spawnSync('node', [join(here, 'check-paid-tier.mjs'), d], { encoding: 'utf8' });

test('a clean tree passes', () => assert.equal(run(tree()).status, 0));
test('entitlement in the Rust core fails', () => {
  const r = run(tree({ 'core/haven-client/src/engine.rs': 'let ok = PlusStore::entitled();\n' }));
  assert.equal(r.status, 1); assert.match(r.stderr, /engine\.rs:1/);
});
test('entitlement in the push worker fails', () => {
  assert.equal(run(tree({ 'push/worker.js': "const id = 'haven.plus.lifetime';\n" })).status, 1);
});
test('entitlement in the share extension fails', () => {
  assert.equal(run(tree({ 'apple/HavenShareExtension/X.swift': 'PlusTier.mediaLimit(entitled: true)\n' })).status, 1);
});
test('the app UI may use it', () => {
  assert.equal(run(tree({ 'apple/HavenApp/Emoji.swift': 'PlusTier.emojiGroupLocked(a, entitled: b)\n' })).status, 0);
});
test('generic keychain entitlement talk is not a violation', () => {
  assert.equal(run(tree({ 'core/x.rs': '// entitlements plist\n' })).status, 0);
});
test('a locale missing the note fails', () => {
  const k = 'Haven Plus is completely optional. x';
  const ok = { stringUnit: { value: 'v' } };
  const cat = JSON.stringify({ strings: { [k]: { localizations: { de: ok, es: ok, fr: ok, it: ok, ja: ok, ko: ok, 'pt-BR': ok } } } });
  const r = run(tree({ 'apple/HavenApp/Localizable.xcstrings': cat }));
  assert.equal(r.status, 1); assert.match(r.stderr, /zh-Hans/);
});
