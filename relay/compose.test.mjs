// relay/compose.test.mjs — the S3 bridge service definition stays locked down.
//
//   node --test relay/compose.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const read = (p) => readFileSync(new URL(p, import.meta.url), 'utf8');
const compose = read('./docker-compose.yml').split('\n').filter((l) => !l.trim().startsWith('#')).join('\n');
const install = read('./install.sh');

test('compose: the image is a fixed release or digest, never latest', () => {
  const m = compose.match(/image:\s*\$\{HAVEN_RCLONE_IMAGE:-([^}]+)\}/);
  assert.ok(m, 'image comes from HAVEN_RCLONE_IMAGE with a pinned default');
  assert.match(m[1], /:\d+\.\d+\.\d+$|@sha256:[0-9a-f]{64}$/);
});

test('compose: no capabilities, read-only, non-root, no new privileges, bounded', () => {
  assert.match(compose, /read_only:\s*true/);
  assert.match(compose, /cap_drop:\s*\n\s*-\s*ALL/);
  assert.match(compose, /no-new-privileges:true/);
  assert.match(compose, /user:\s*"\$\{HAVEN_BRIDGE_UID:-1000\}:\$\{HAVEN_BRIDGE_GID:-1000\}"/);
  assert.match(compose, /mem_limit:/);
  assert.match(compose, /pids_limit:/);
  assert.match(compose, /cpus:/);
});

test('compose: the plain-HTTP S3 port is loopback unless the operator names an address', () => {
  assert.match(compose, /"\$\{HAVEN_BRIDGE_BIND:-127\.0\.0\.1\}:8333:8333"/);
  assert.doesNotMatch(compose, /"8333:8333"/);
});

test('install.sh docker mode carries the same restrictions', () => {
  const run = install.slice(install.indexOf('docker run -d --name haven-bridge'));
  const stmt = run.slice(0, run.indexOf('>/dev/null'));
  for (const flag of ['--read-only', '--cap-drop ALL', 'no-new-privileges', '--user', '--memory', '--pids-limit']) {
    assert.ok(stmt.includes(flag), `docker run has ${flag}`);
  }
  assert.ok(stmt.includes('${HAVEN_BRIDGE_BIND:-127.0.0.1}'), 'loopback by default');
  assert.doesNotMatch(stmt, /rclone\/rclone serve/, 'image is not the floating default');
});

test('install.sh still parses', () => {
  const r = spawnSync('sh', ['-n', new URL('./install.sh', import.meta.url).pathname]);
  assert.equal(r.status, 0, String(r.stderr));
});
