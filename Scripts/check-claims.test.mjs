// node --test Scripts/check-claims.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, copyFileSync, writeFileSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const here = new URL('.', import.meta.url).pathname;
function tree(readme, auditDate = '') {
  const d = mkdtempSync(join(tmpdir(), 'claims-'));
  mkdirSync(join(d, 'Scripts')); mkdirSync(join(d, 'web/data'), { recursive: true });
  copyFileSync(join(here, 'check-claims.mjs'), join(d, 'Scripts/check-claims.mjs'));
  copyFileSync(join(here, 'claims-rules.json'), join(d, 'Scripts/claims-rules.json'));
  writeFileSync(join(d, 'web/data/claims.json'), JSON.stringify({ auditDate }));
  writeFileSync(join(d, 'README.md'), readme);
  return d;
}
const run = (d, ...a) => spawnSync('node', [join(d, 'Scripts/check-claims.mjs'), ...a], { encoding: 'utf8' });

test('clean, specific copy passes', () => {
  const d = tree('Calls are end-to-end encrypted; relays carry ciphertext they cannot read. The relay software is built not to log.\n');
  assert.equal(run(d).status, 0);
});

test('absolutes are refused, each with a reason and a hint', () => {
  for (const bad of ['Haven runs no servers.', 'There is no personal data.', 'Calls no one can tap.', 'It never logs your IP.',
    'Completely private.', 'Quantum-safe by default.', 'the only model that is truly legal', 'Unhackable.', 'zero-knowledge relay']) {
    const r = run(tree(bad + '\n'));
    assert.equal(r.status, 1, bad);
    assert.match(r.stderr, /Try:/, bad);
  }
});

test('"post-quantum" and "no servers to pay for" are not caught by accident', () => {
  assert.equal(run(tree('A post-quantum safe design; no servers to babysit.\n')).status, 0);
});

test('a critical/high claim needs the dated marker', () => {
  assert.equal(run(tree('No critical or high findings in our audit.\n')).status, 1);
  const ok = 'No critical or high findings left open after our latest security audit (<!-- claim:auditDate -->date set at release<!-- /claim -->).\n';
  assert.equal(run(tree(ok)).status, 0);
});

test('an audit sentence says nothing is left open, not that nothing was found', () => {
  const dated = '(<!-- claim:auditDate -->date set at release<!-- /claim -->)';
  const r = run(tree(`No critical or high findings in our latest security audit ${dated}.\n`));
  assert.equal(r.status, 1);
  assert.match(r.stderr, /left open/);
  assert.equal(run(tree(`No critical or high findings left open after our latest security audit ${dated}.\n`)).status, 0);
});

test('the baked date must equal the source, and stamping fixes every copy', () => {
  const md = 'No critical or high findings left open (<!-- claim:auditDate -->date set at release<!-- /claim -->).\n';
  const d = tree(md);
  assert.equal(run(d, '--stamp', '2026-12-20').status, 0);
  assert.match(readFileSync(join(d, 'README.md'), 'utf8'), /December 20, 2026/);
  assert.equal(run(d).status, 0);
  writeFileSync(join(d, 'web/data/claims.json'), JSON.stringify({ auditDate: '2026-12-21' }));
  assert.equal(run(d).status, 1, 'baked copy out of step');
});

test('the release gate refuses an empty, future or >90-day-old date', () => {
  const md = 'ok\n';
  assert.equal(run(tree(md, ''), '--release').status, 1);
  const iso = (days) => new Date(Date.now() - days * 86400e3).toISOString().slice(0, 10);
  assert.equal(run(tree(md, iso(10)), '--release').status, 0);
  assert.equal(run(tree(md, iso(89)), '--release').status, 0);
  assert.equal(run(tree(md, iso(95)), '--release').status, 1);
  assert.equal(run(tree(md, iso(-10)), '--release').status, 1);
});
