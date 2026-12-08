// The workflow guard must keep failing on what it exists to catch.
//   node --test Scripts/check-actions-pinned.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const GUARD = new URL('./check-actions-pinned.sh', import.meta.url).pathname;
const SHA = 'a'.repeat(40);

function run(workflow) {
  const root = mkdtempSync(join(tmpdir(), 'guard-'));
  mkdirSync(join(root, '.github/workflows'), { recursive: true });
  writeFileSync(join(root, '.github/workflows/x.yml'), workflow);
  const out = spawnSync(GUARD, [root], { encoding: 'utf8' });
  return { code: out.status, text: out.stdout + out.stderr };
}
const ok = `name: x
on: push
permissions:
  contents: read
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@${SHA}
      - run: echo "$T"
        env: { T: "\${{ github.event.head_commit.message }}" }
`;

test('a well-formed workflow passes', () => assert.equal(run(ok).code, 0, run(ok).text));

for (const [name, wf, expect] of [
  ['write-all at the top', ok.replace('permissions:\n  contents: read', 'permissions: write-all'), /write-all/],
  ['write-all on a job', ok.replace('    runs-on: ubuntu-latest', '    runs-on: ubuntu-latest\n    permissions: write-all'), /write-all/],
  ['a write scope at the top', ok.replace('contents: read', 'contents: write'), /write at the top level/],
  ['no permissions block', ok.replace('permissions:\n  contents: read\n', ''), /no top-level permissions/],
  ['a flow-style unpinned step', ok.replace('      - uses: actions/checkout@' + SHA, '      - {name: x, uses: actions/checkout@v4}'), /not pinned/],
  ['workflow_run', ok.replace('on: push', 'on: { workflow_run: { workflows: [a], types: [completed] } }'), /workflow_run/],
  ['pull_request_target', ok.replace('on: push', 'on: pull_request_target'), /pull_request_target/],
  ['issue_comment', ok.replace('on: push', 'on: [push, issue_comment]'), /issue_comment/],
  ['an event field in run', ok.replace('echo "$T"', 'echo ${{ github.event.pull_request.title }}'), /interpolates/],
  ['an input in run', ok.replace('echo "$T"', 'echo ${{ inputs.x }}'), /interpolates/],
  ['an unpinned container', ok.replace('    runs-on: ubuntu-latest', '    runs-on: ubuntu-latest\n    container: ubuntu:24.04'), /container image/],
]) {
  test(`fails on ${name}`, () => {
    const out = run(wf);
    assert.equal(out.code, 1, out.text);
    assert.match(out.text, expect);
  });
}
