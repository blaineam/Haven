// The release gate, against a pretend GitHub, and that every way to release goes through it.
//   node --test Scripts/release-gate.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { gate, stillHolds, verdict, STAMPED, WORKFLOWS } from './release-gate.mjs';

const C = 'c'.repeat(40);
const run = (conclusion, createdAt = '2026-01-01T00:00:00Z') => ({ status: conclusion ? 'completed' : 'in_progress', conclusion, createdAt });

/** `script` maps a workflow to what its run list answers, one entry per look (the last one stays). */
function pretend(script, extra = {}) {
  let clock = 0;
  const looks = {};
  const io = {
    started: [], said: [],
    runs: (f) => {
      const s = script[f] ?? [[run('success')]];
      return s[Math.min((looks[f] = (looks[f] ?? -1) + 1), s.length - 1)];
    },
    greenCommits: () => [], changed: () => null,
    start: (f, ref, inputs) => io.started.push([f, ref, ...inputs]),
    sleep: async (ms) => { clock += ms; }, now: () => clock, say: (l) => io.said.push(l),
    ...extra,
  };
  return io;
}
const go = (io) => gate({ commit: C, ref: 'main', io });

test('the newest run on the commit decides', () => {
  assert.equal(verdict([]), 'none');
  assert.equal(verdict([run('cancelled')]), 'none');
  assert.equal(verdict([run('failure'), run('success', '2026-01-02T00:00:00Z')]), 'green');
  assert.equal(verdict([run('success'), run('failure', '2026-01-02T00:00:00Z')]), 'red');
  assert.equal(verdict([run('success'), run('', '2026-01-02T00:00:00Z')]), 'running');
});

test('green everywhere lets the release on at once', async () => {
  const io = pretend({});
  await go(io);
  assert.equal(io.now(), 0);
  assert.deepEqual(io.started, []);
});

test('a red run stops it, a running one is waited for', async () => {
  await assert.rejects(go(pretend({ 'dependency-audit.yml': [[run('failure')]] })), /dependency-audit\.yml failed/);
  const io = pretend({ 'cargo-audit.yml': [[run('')], [run('')], [run('success')]] });
  await go(io);
  assert.equal(io.now(), 2 * 60_000);
  await assert.rejects(go(pretend({ 'cargo-audit.yml': [[run('')], [run('failure')]] })), /failed/);
});

test('a commit without a run gets one, without the macOS job, and waits for it', async () => {
  const io = pretend({ 'core-security-tests.yml': [[], [], [run('')], [run('success')]] });
  await go(io);
  assert.deepEqual(io.started, [['core-security-tests.yml', 'main', 'linux_only=true']]);
  await assert.rejects(go(pretend({ 'core-security-tests.yml': [[]] })), /no run on c+ appeared/);
  await assert.rejects(go(pretend({ 'core-security-tests.yml': [[run('')]] })), /gave up waiting/);
});

test('a green run on another commit counts only when nothing it reads has changed', async () => {
  const [core, , , proofs] = WORKFLOWS;
  assert.ok(stillHolds([], core) && stillHolds(STAMPED, core), 'only the version was stamped');
  assert.ok(!stillHolds([...STAMPED, 'web/index.html'], core));
  assert.ok(!stillHolds(null, core) && !stillHolds(null, proofs), 'not comparable');
  assert.ok(stillHolds(['core/haven-net/src/lib.rs'], proofs));
  assert.ok(!stillHolds(['docs/formal/tree.spthy'], proofs) && !stillHolds([proofs.reads[1]], proofs));

  const after = (files) => ({ greenCommits: () => ['a'.repeat(40)], changed: () => files });
  const none = Object.fromEntries(WORKFLOWS.map((w) => [w.file, [[]]]));
  const io = pretend(none, after(STAMPED));
  await go(io);
  assert.deepEqual(io.started, []);
  const changed = pretend({ ...none, 'core-security-tests.yml': [[], [run('success')]] }, after(['core/Cargo.lock']));
  await assert.rejects(go(changed), /dependency-audit\.yml was started/);
  assert.ok(!changed.started.some(([f]) => f === proofs.file));
});

const wf = (f) => readFileSync(new URL(`../.github/workflows/${f}`, import.meta.url), 'utf8');
test('cutting a release, and a tag pushed by hand, both wait at the gate', () => {
  const cut = wf('cut-release.yml');
  assert.ok(cut.indexOf('release-gate.mjs') > 0 && cut.indexOf('release-gate.mjs') < cut.indexOf('git tag "$TAG"'), 'before the tag');
  for (const f of ['release.yml', 'relay-release.yml', 'android.yml', 'apple-store.yml']) {
    assert.match(wf(f), /if: github\.ref_type == 'tag'\n(.*\n){1,5}\s+run: node Scripts\/release-gate\.mjs --commit "\$GITHUB_SHA"/, f);
  }
  for (const w of WORKFLOWS.slice(0, 2)) assert.match(wf(w.file), /^ {2}workflow_dispatch:/m, w.file);
  const core = wf('core-security-tests.yml');
  assert.match(core, /linux_only:/);
  assert.match(core.slice(core.indexOf('  apple-targets:')), /^ {4}if: \$\{\{ !inputs\.linux_only \}\}$/m);
});
