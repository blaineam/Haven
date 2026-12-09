// The notices check must fail when an input changed and the notices did not, and pass on the committed tree.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cpSync, mkdtempSync, appendFileSync, rmSync } from 'node:fs';
import { join, dirname, resolve } from 'node:path';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const run = (cwd) => spawnSync('node', ['Scripts/gen-third-party-notices.mjs', '--check'], { cwd, encoding: 'utf8' });

test('the committed notices match the lockfiles', () => {
  const r = run(root);
  assert.equal(r.status, 0, r.stderr);
});

test('a changed lockfile without regenerated notices fails the check', () => {
  const tmp = mkdtempSync(join(tmpdir(), 'notices-'));
  try {
    const files = ['THIRD_PARTY_NOTICES.md', 'core/Cargo.lock', 'desktop/src-tauri/Cargo.lock', 'apple/Package.resolved',
      'Scripts/third-party/static.json', 'Scripts/gen-third-party-notices.mjs', 'android/gradle/verification-metadata.xml',
      'android/app/build.gradle.kts', 'android/third-party-runtime-deps.tsv',
      'apple/HavenApp/Resources/THIRD_PARTY_NOTICES.md', 'android/app/src/main/assets/THIRD_PARTY_NOTICES.md', 'desktop/ui/third-party-notices.js'];
    for (const f of files) cpSync(join(root, f), join(tmp, f), { recursive: true });
    assert.equal(run(tmp).status, 0);
    appendFileSync(join(tmp, 'core/Cargo.lock'), '\n# changed\n');
    const r = run(tmp);
    assert.equal(r.status, 1);
    assert.match(r.stderr, /was not regenerated/);
  } finally { rmSync(tmp, { recursive: true, force: true }); }
});
