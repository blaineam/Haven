// Every shipped Apple target carries a privacy manifest, and it declares a reason for each kind of
// "required reason" call the target's own Swift makes. Adding such a call to a target that doesn't
// declare it yet fails here instead of at the upload.
//   node --test Scripts/privacy-manifests.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync, readdirSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const APPLE = join(dirname(fileURLToPath(import.meta.url)), '..', 'apple');

// developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api
const KINDS = {
  UserDefaults: /\bUserDefaults\b|@AppStorage|@SceneStorage/,
  FileTimestamp: /\.(creationDate|modificationDate|contentModificationDate|addedToDirectoryDate)(Key)?\b|\b[fl]?stat(at)?\(|\bgetattrlist/,
  DiskSpace: /volume(Available|Total)Capacity|\.system(Free)?Size\b|\bstatv?fs\(/,
  SystemBootTime: /\bsystemUptime\b|\bmach_absolute_time\b/,
  ActiveKeyboards: /\bactiveInputModes\b/,
};

function shippedTargets(yml) {
  const out = [];
  for (const block of yml.slice(yml.indexOf('\ntargets:\n')).split(/\n(?=  \w+:\n)/)) {
    const name = block.match(/^  (\w+):\n/)?.[1];
    const type = block.match(/\n    type: ([\w.-]+)/)?.[1];
    if (!name || !['application', 'app-extension'].includes(type) || /\n        SKIP_INSTALL: YES/.test(block)) continue;
    const sources = block.match(/\n    sources:[^\n]*\n([\s\S]*?)(?=\n    \w)/)?.[1] ?? '';
    const packages = block.includes('package: MillerSuite') ? ['Packages/MillerSuite/Sources'] : [];
    out.push({ name, paths: [...sources.matchAll(/^      - path: (\S+)/gm)].map((m) => m[1]).concat(packages) });
  }
  return out;
}

function files(path) {
  if (!existsSync(path)) return [];   // Generated/: made by the build
  if (!statSync(path).isDirectory()) return [path];
  return readdirSync(path).flatMap((n) => files(join(path, n)));
}

// Comments talk about these calls too.
const code = (text) => text.replace(/^\s*\/\/.*$/gm, '').replace(/\s\/\/ .*$/gm, '');

const targets = shippedTargets(readFileSync(join(APPLE, 'project.yml'), 'utf8'));

test('the project lists the targets this looks at', () => {
  assert.deepEqual(targets.map((t) => t.name).sort(),
    ['Haven', 'HavenBroadcast', 'HavenIntents', 'HavenMac', 'HavenNotificationService', 'HavenShareExtension', 'HavenWatch']);
});

for (const { name, paths } of targets) {
  test(`${name}: every kind of call it makes has a declared reason`, () => {
    const all = paths.flatMap((p) => files(join(APPLE, p)));
    const manifests = all.filter((f) => f.endsWith('/PrivacyInfo.xcprivacy'));
    assert.equal(manifests.length, 1, `${name} needs exactly one PrivacyInfo.xcprivacy among its sources`);
    const manifest = readFileSync(manifests[0], 'utf8');
    assert.match(manifest, /<key>NSPrivacyTracking<\/key>\s*<false\/>/);
    const declared = new Set([...manifest.matchAll(
      /<string>NSPrivacyAccessedAPICategory(\w+)<\/string>\s*<key>NSPrivacyAccessedAPITypeReasons<\/key>\s*<array>\s*<string>[0-9A-F]{4}\.1<\/string>/g)].map((m) => m[1]));
    const swift = all.filter((f) => f.endsWith('.swift')).map((f) => [f, code(readFileSync(f, 'utf8'))]);
    for (const [kind, call] of Object.entries(KINDS)) {
      const user = swift.find(([, text]) => call.test(text))?.[0];
      if (user) assert.ok(declared.has(kind), `${user.slice(APPLE.length + 1)} needs ${kind} declared for ${name}`);
    }
    if (swift.some(([, text]) => /UserDefaults\(suiteName:/.test(text))) assert.ok(manifest.includes('1C8F.1'), 'App Group settings');
  });
}
