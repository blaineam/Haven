// The e2e fleet must run on a simulator only it uses. These tests pin that: haven_sim_udid honours the
// pinned UDID over the shared "iPhone 17 Pro", and the guest runner creates and exports that device
// before anything else picks one.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, chmodSync, readFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawnSync } from 'node:child_process';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SHARED_SIM = 'AAAAAAAA-1111-4111-8111-AAAAAAAAAAAA';
const OWN_SIM = 'BBBBBBBB-2222-4222-8222-BBBBBBBBBBBB';

function pick(env) {
  const dir = mkdtempSync(join(tmpdir(), 'simpin-'));
  const xcrun = join(dir, 'xcrun');
  writeFileSync(xcrun, `#!/bin/bash
cat <<EOF
== Devices ==
-- iOS 27.2 --
    iPhone 17 Pro (${SHARED_SIM}) (Booted)
    Haven E2E iPhone 17 Pro (${OWN_SIM}) (Shutdown)
EOF
`);
  chmodSync(xcrun, 0o755);
  const r = spawnSync('bash', ['-c', `source "${ROOT}/Scripts/lib/haven-sim.sh" && haven_sim_udid`], {
    env: { ...process.env, HAVEN_IOS_UDID: '', HAVEN_E2E_SIM_UDID: '', PATH: `${dir}:${process.env.PATH}`, ...env }, encoding: 'utf8',
  });
  return r.stdout.trim();
}

test('the pinned fleet simulator wins over the shared "iPhone 17 Pro"', () => {
  assert.equal(pick({ HAVEN_E2E_SIM_UDID: OWN_SIM }), OWN_SIM);
});

test('without a pin the shared device is the fallback, which is what the guest runner must prevent', () => {
  assert.equal(pick({}), SHARED_SIM);
});

test('the guest runner creates and exports the fleet simulator before the first pick', () => {
  const src = readFileSync(join(ROOT, 'Scripts/qa-e2e-vm.mjs'), 'utf8');
  const make = src.indexOf('Haven E2E iPhone 17 Pro');
  const exportPin = src.indexOf('export HAVEN_E2E_SIM_UDID=');
  const firstPick = src.indexOf('source Scripts/lib/haven-sim.sh');
  assert.ok(make > 0 && exportPin > make, 'the device is created, then exported');
  assert.ok(firstPick > exportPin, 'the pin is exported before haven-sim.sh is used');
});

test('the Android fleet device agrees the terms gate and the harness insists the node starts', () => {
  const qa = readFileSync(join(ROOT, 'android/app/src/main/java/com/blaineam/haven/core/QaDriver.kt'), 'utf8');
  const adopt = qa.slice(qa.indexOf('fun adoptSeedIfPresent'), qa.indexOf('fun start(context'));
  assert.match(adopt, /TermsGateState\.get\(context\)\.accept\(\)/, 'a seed-adopted fleet device has agreed');
  const guard = adopt.indexOf('if (!BuildConfig.DEBUG) return');
  assert.ok(guard >= 0, 'debug builds only');
  assert.ok(guard < adopt.indexOf('TermsGateState.get(context).accept()'), 'the debug return comes before the accept');
  // Nothing else may accept the gate on the user's behalf outside the user's own tap: the only callers of
  // accept() in main sources are the gate's button and this QA path.
  const { stdout } = spawnSync('grep', ['-rn', '--include=*.kt', '\\.accept()', join(ROOT, 'android/app/src/main/java')], { encoding: 'utf8' });
  const callers = stdout.split('\n').filter((l) => l.includes('TermsGateState') || /state\.accept\(\)/.test(l));
  assert.deepEqual(callers.map((l) => l.split(':')[0].split('/').pop()).sort(), ['QaDriver.kt', 'TermsGate.kt'], stdout);
  const boot = readFileSync(join(ROOT, 'Scripts/qa-e2e-bootstrap.sh'), 'utf8');
  assert.match(boot, /node started/, 'bootstrap waits for the android node');
  assert.match(boot, /FATAL: android never started its node/, 'and fails loudly when it does not');
});
