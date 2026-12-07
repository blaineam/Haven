// The Apple app keeps wall-clock milliseconds in UInt64. `nowMs - then` traps (and kills the app) when
// the clock has stepped back, so each one needs `&-` or a guard on that line or the one above.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

export function unguarded(source) {
  const lines = source.split('\n');
  return lines.flatMap((line, i) => {
    const m = /\b(?:nowMs|now\(\)) - ([\w.]+)/.exec(line);
    if (!m) return [];
    const near = `${lines[i - 1] || ''}\n${line}`;
    return near.includes(`>= ${m[1]}`) || near.includes(`< ${m[1]}`) ? [] : [`${i + 1}: ${line.trim()}`];
  });
}

test('finds an unguarded subtraction and accepts the safe forms', () => {
  assert.equal(unguarded('guard nowMs - lastScanMs > 2_000 else { return }').length, 1);
  assert.equal(unguarded('if let c, now() - c.at < 10_000 {').length, 1);
  assert.equal(unguarded('guard nowMs &- lastScanMs > 2_000 else { return }').length, 0);
  assert.equal(unguarded('guard nowMs >= at else { return false }\nreturn nowMs - at < windowMs').length, 0);
});

test('no unguarded wall-clock subtraction in the Apple app', () => {
  const dir = join(dirname(fileURLToPath(import.meta.url)), '../../apple/HavenApp');
  const bad = readdirSync(dir, { recursive: true }).filter((f) => f.endsWith('.swift'))
    .flatMap((f) => unguarded(readFileSync(join(dir, f), 'utf8')).map((hit) => `${f}:${hit}`));
  assert.deepEqual(bad, []);
});
