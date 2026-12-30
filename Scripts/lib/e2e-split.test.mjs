// The e2e suite can be shared out over several machines (soren.config.mjs, `e2e.split`). A step that is in the harness's
// default list but in no piece would silently stop running there, so the two lists must hold the same steps.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import cfg from '../../soren.config.mjs';

test('every step of the harness belongs to exactly one piece of the split', () => {
  const src = readFileSync(new URL('../qa-e2e-full.mjs', import.meta.url), 'utf8');
  const steps = /process\.env\.E2E_STEPS \|\| '([^']+)'/.exec(src)[1].split(',').sort();
  const { always, pieces } = cfg.suites.e2e.split;
  const split = [...always.split(','), ...Object.keys(pieces).flatMap((p) => p.split(','))].sort();
  assert.deepEqual(split, steps);
});
