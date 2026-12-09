// The floating-install guard must keep failing on what it exists to catch.
//   node --test Scripts/check-floating-installs.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { spawnSync } from 'node:child_process';

const GUARD = new URL('./check-floating-installs.rb', import.meta.url).pathname;
const D = 'a'.repeat(64);

function run(files) {
  const root = mkdtempSync(join(tmpdir(), 'floating-'));
  for (const [path, body] of Object.entries(files)) {
    mkdirSync(dirname(join(root, path)), { recursive: true });
    writeFileSync(join(root, path), body);
  }
  const out = spawnSync('ruby', [GUARD, root], { encoding: 'utf8' });
  return { code: out.status, text: out.stdout + out.stderr };
}
const wf = (runLine) => ({
  '.github/workflows/x.yml': `name: x\non: push\npermissions:\n  contents: read\njobs:\n  a:\n    runs-on: ubuntu-latest\n    steps:\n      - run: ${runLine}\n`,
});
const good = wf('echo hi');

test('the shipped pattern passes: a pinned tap, bundle exec, bundler installed by version, a checksummed lockfile', () => {
  const sha = 'c'.repeat(40);
  const r = run({
    ...wf('echo hi'),
    '.github/workflows/y.yml': `jobs:\n  a:\n    steps:\n      - run: |\n          TAP_COMMIT=${sha}\n          git -C "$T" checkout --quiet --detach "$TAP_COMMIT"\n          [ "$(git -C "$T" rev-parse HEAD)" = "$TAP_COMMIT" ]\n          brew install some-org/tap/tool\n          sudo gem install bundler -v 4.1.0 --no-document\n          bundle exec fastlane supply --track x\n`,
    'android/Gemfile': 'x\n',
    'android/Gemfile.lock': `CHECKSUMS\n  a (1.0.0) sha256=${D}\n\nBUNDLED WITH\n  4.1.0\n`,
  });
  assert.equal(r.code, 0, r.text);
});

test('a clean tree passes', () => assert.equal(run(good).code, 0, run(good).text));

for (const [name, files, expect] of [
  ['cargo install without a version', wf('cargo install foo --locked'), /cargo install/],
  ['cargo install without --locked', wf('cargo install foo --version 1.2.3'), /cargo install/],
  ['cargo install with a caret version', wf('cargo install foo --version ^1 --locked'), /cargo install/],
  ['npm install of a floating package', wf('npm install --no-save playwright'), /not pinned/],
  ['npm install with a range', wf('npm install wrangler@^4'), /not pinned/],
  ['bare npm install', wf('npm install'), /bare npm install/],
  ['npx without a version', wf('npx some-tool build'), /npx/],
  ['pip install without ==', wf('pip install requests'), /pip install/],
  ['gem install without -v', wf('sudo gem install fastlane --no-document'), /gem install/],
  ['go install @latest', wf('go install example.com/x/cmd@latest'), /go install/],
  ['brew install', wf('brew install xcodegen'), /brew install/],
  ['gem install of fastlane even with -v', wf('sudo gem install fastlane -v 2.242.0 --no-document'), /pins only the top gem/],
  ['fastlane run outside bundle exec', wf('fastlane supply --track production'), /bundle exec fastlane/],
  ['an unpinned third-party tap', wf('brew install some-org/tap/tool # floating-ok: not enough'), /third-party Homebrew tap/],
  ['a tap checkout that never compares the commit', { '.github/workflows/y.yml': `jobs:\n  a:\n    steps:\n      - run: |\n          git checkout --detach ${'b'.repeat(40)}\n          brew install some-org/tap/tool\n` }, /third-party Homebrew tap/],
  ['a Gemfile without a lockfile', { ...good, 'android/Gemfile': 'gem "fastlane", "2.242.0"\n' }, /no Gemfile.lock/],
  ['a lockfile without checksums', { ...good, 'android/Gemfile': 'x\n', 'android/Gemfile.lock': 'GEM\n  specs:\n\nBUNDLED WITH\n  4.1.0\n' }, /no CHECKSUMS/],
  ['a gem without a checksum', { ...good, 'android/Gemfile': 'x\n', 'android/Gemfile.lock': `CHECKSUMS\n  a (1.0.0) sha256=${D}\n  b (1.0.0)\n\nBUNDLED WITH\n  4.1.0\n` }, /without a checksum/],
  ['curl piped into a shell', wf('curl -fsSL https://example.com/i.sh | sh'), /piping/],
  ['a Dockerfile FROM by tag', { 'relay/docker/Dockerfile': 'FROM alpine:3.24\n' }, /FROM alpine:3.24/],
  ['a docker run of the rclone image by tag', { 'relay/install.sh': 'docker run -d rclone/rclone:1.76.0 serve s3\n' }, /rclone image/],
  ['a compose image by tag', { 'relay/docker/docker-compose.yml': 'services:\n  a:\n    image: rclone/rclone\n' }, /compose image/],
  ['install-action without a version', { ...good, '.github/workflows/y.yml': 'jobs:\n  a:\n    steps:\n      - uses: taiki-e/install-action@x\n        with:\n          tool: cargo-deny\n' }, /needs @version/],
  ['a floating rust toolchain', { '.github/workflows/y.yml': 'jobs:\n  a:\n    steps:\n      - uses: dtolnay/rust-toolchain@x\n        with:\n          toolchain: stable\n' }, /exact N\.N\.N/],
  ['two different rust toolchains', { '.github/workflows/y.yml': 'jobs:\n  a:\n    steps:\n      - uses: dtolnay/rust-toolchain@x\n        with:\n          toolchain: 1.100.1\n      - uses: dtolnay/rust-toolchain@x\n        with:\n          toolchain: 1.99.0\n' }, /differ/],
  ['latest as a tool version', { '.github/workflows/y.yml': 'jobs:\n  a:\n    steps:\n      - uses: x/y@z\n        with:\n          node-version: latest\n' }, /floating tool version/],
  ['an npm package.json without a lockfile', { ...good, 'tools/x/package.json': '{}' }, /no package-lock/],
  ['android without verification metadata', { ...good, 'android/gradle/wrapper/gradle-wrapper.properties': `distributionSha256Sum=${D}\n` }, /verification metadata is missing/],
  ['android wrapper without a checksum', { ...good, 'android/gradle/wrapper/gradle-wrapper.properties': 'distributionUrl=x\n', 'android/gradle/verification-metadata.xml': '<verify-metadata>true</verify-metadata>' }, /distributionSha256Sum/],
  ['verification switched off', { ...good, 'android/gradle/wrapper/gradle-wrapper.properties': `distributionSha256Sum=${D}\n`, 'android/gradle/verification-metadata.xml': `<verify-metadata>false</verify-metadata><sha256 value="${D}"/>` }, /not true/],
  ['verification with trusted artifacts', { ...good, 'android/gradle/wrapper/gradle-wrapper.properties': `distributionSha256Sum=${D}\n`, 'android/gradle/verification-metadata.xml': `<verify-metadata>true</verify-metadata><trusted-artifacts></trusted-artifacts><sha256 value="${D}"/>` }, /trusted-artifacts/],
]) {
  test(`fails on ${name}`, () => {
    const r = run(files);
    assert.equal(r.code, 1, r.text);
    assert.match(r.text, expect);
  });
}

test('an exact, locked install passes', () => {
  const r = run(wf('cargo install foo --version 1.2.3 --locked'));
  assert.equal(r.code, 0, r.text);
});
test('a documented exception passes', () => {
  const r = run(wf('brew install foo # floating-ok: pinned tap commit'));
  assert.equal(r.code, 0, r.text);
});
test('strict android metadata passes', () => {
  const r = run({ ...good, 'android/gradle/wrapper/gradle-wrapper.properties': `distributionSha256Sum=${D}\n`, 'android/gradle/verification-metadata.xml': `<verify-metadata>true</verify-metadata><sha256 value="${D}"/>` });
  assert.equal(r.code, 0, r.text);
});
