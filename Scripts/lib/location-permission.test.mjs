// Precise location on Android is for Nearby on Android 10-12 and nothing else (Google Play's precise
// location rule). Run: node --test Scripts/lib/location-permission.test.mjs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';

const main = fileURLToPath(new URL('../../android/app/src/main/', import.meta.url));

test('the manifest caps precise location at Android 12', () => {
  const manifest = readFileSync(join(main, 'AndroidManifest.xml'), 'utf8');
  const lines = manifest.match(/<uses-permission[^>]*ACCESS_FINE_LOCATION[^>]*>/g) ?? [];
  assert.equal(lines.length, 1);
  assert.match(lines[0], /android:maxSdkVersion="32"/);
});

test('only the Nearby permission list asks for precise location', () => {
  const users = readdirSync(join(main, 'java'), { recursive: true })
    .filter((f) => f.endsWith('.kt'))
    .filter((f) => readFileSync(join(main, 'java', f), 'utf8').includes('permission.ACCESS_FINE_LOCATION'))
    .map((f) => relative('com/blaineam/haven', f));
  assert.deepEqual(users, ['core/NearbyTransport.kt']);
});
