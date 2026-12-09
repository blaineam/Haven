// relay/install.test.mjs — the installer's download check, run offline with a throwaway key.
//
//   node --test relay/install.test.mjs
//
// install.sh is sourced (HAVEN_INSTALL_SOURCE_ONLY=1) and verify_release is called on files made
// here: a good release passes; a changed byte, a wrong asset name, an unlisted key, a missing
// signature or a missing checksum line each stop it.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, generateKeyPairSync, sign } from 'node:crypto';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const INSTALL = new URL('./install.sh', import.meta.url).pathname;
const ASSET = 'haven-relay-x86_64-unknown-linux-musl';
const VERSION = '9.9.9';

const keyPair = () => {
  const { publicKey, privateKey } = generateKeyPairSync('ed25519');
  return { privateKey, hex: Buffer.from(publicKey.export({ format: 'jwk' }).x, 'base64url').toString('hex') };
};
const trusted = keyPair();

function release({ bytes = Buffer.from('relay binary'), asset = ASSET, signer = trusted, signedAsset = asset, listed = true, sig = true } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'haven-install-'));
  const file = join(dir, 'download');
  writeFileSync(file, bytes);
  const digest = createHash('sha256').update(bytes).digest();
  if (listed) writeFileSync(join(dir, 'SHA256SUMS'), `${digest.toString('hex')}  ${asset}\n`);
  else writeFileSync(join(dir, 'SHA256SUMS'), `${'0'.repeat(64)}  something-else\n`);
  if (sig) {
    const msg = Buffer.concat([Buffer.from('haven-relay/release-signature/v1\0'), Buffer.from(`${VERSION}\0${signedAsset}\0`), digest]);
    const s = sign(null, msg, signer.privateKey).toString('hex');
    writeFileSync(join(dir, `${asset}.sig`), `haven-relay-sig v1\nversion ${VERSION}\nasset ${signedAsset}\nsha256 ${digest.toString('hex')}\nkey 0000000000000000\nsig ${s}\n`);
  }
  return { dir, file };
}

function check(r, keys = trusted.hex, backend) {
  const script = `. "${INSTALL}"; TRUSTED_KEYS="${keys}"; verify_release "${r.file}" "${ASSET}" "${r.dir}"`;
  const env = { ...process.env, HAVEN_INSTALL_SOURCE_ONLY: '1' };
  if (backend) env.HAVEN_ED25519_BACKEND = backend;
  const out = spawnSync(process.env.TEST_SH || "sh", ['-c', script], { env, encoding: 'utf8' });
  return { code: out.status, text: out.stdout + out.stderr };
}

test('a correctly signed release passes', () => {
  const out = check(release());
  assert.equal(out.code, 0, out.text);
  assert.match(out.text, /signature verified/);
});

test('a binary that is not the one listed is refused', () => {
  const r = release();
  writeFileSync(r.file, 'tampered');
  const out = check(r);
  assert.notEqual(out.code, 0);
  assert.match(out.text, /checksum mismatch/);
});

test('a missing checksum line, a missing signature and a wrong asset name are refused', () => {
  assert.notEqual(check(release({ listed: false })).code, 0);
  assert.notEqual(check(release({ sig: false })).code, 0);
  const out = check(release({ signedAsset: 'haven-relay-aarch64-unknown-linux-musl' }));
  assert.notEqual(out.code, 0);
  assert.match(out.text, /signature is for/);
});

test('a signature by a key the installer does not trust is refused', () => {
  const out = check(release({ signer: keyPair() }));
  assert.notEqual(out.code, 0);
  assert.match(out.text, /does not verify/);
});

// The signature is ALWAYS checked: with openssl, with the pure-Python RFC 8032 verifier (what a Mac
// whose openssl is LibreSSL falls back to), and never skipped. python3 is needed for the second.
const hasPython = spawnSync('python3', ['-c', 'pass']).status === 0;
const hasOpenssl = /OpenSSL (1\.1\.1|[3-9])/.test(spawnSync('openssl', ['version'], { encoding: 'utf8' }).stdout || '');

for (const backend of ['openssl', 'python3']) {
  const available = backend === 'python3' ? hasPython : hasOpenssl;
  test(`${backend} backend: accepts a good release, refuses every bad one`, { skip: !available && `${backend} not available here` }, () => {
    const good = check(release(), trusted.hex, backend);
    assert.equal(good.code, 0, good.text);
    assert.match(good.text, new RegExp(`signature verified \\(${backend}\\)`));
    // untrusted key, flipped signature bit, signature for other bytes, trusted list of the wrong key
    const other = check(release({ signer: keyPair() }), trusted.hex, backend);
    assert.notEqual(other.code, 0); assert.match(other.text, /does not verify/);
    assert.notEqual(check(release(), keyPair().hex, backend).code, 0);
    const r = release();
    const sigPath = join(r.dir, `${ASSET}.sig`);
    const lines = readFileSync(sigPath, 'utf8').split('\n');
    const i = lines.findIndex((l) => l.startsWith('sig '));
    const hex = lines[i].slice(4);
    lines[i] = 'sig ' + (hex[0] === '0' ? '1' : '0') + hex.slice(1);
    writeFileSync(sigPath, lines.join('\n'));
    const flipped = check(r, trusted.hex, backend);
    assert.notEqual(flipped.code, 0); assert.match(flipped.text, /does not verify/);
  });
}

test('python3 backend: a malleated signature (S + group order) and a zero signature are refused', { skip: !hasPython }, () => {
  const L = (1n << 252n) + 27742317777372353535851937790883648493n;
  const r = release();
  const sigPath = join(r.dir, `${ASSET}.sig`);
  const lines = readFileSync(sigPath, 'utf8').split('\n');
  const i = lines.findIndex((l) => l.startsWith('sig '));
  const raw = Buffer.from(lines[i].slice(4), 'hex');
  const s = BigInt('0x' + Buffer.from(raw.subarray(32)).reverse().toString('hex'));
  const bigS = (s + L).toString(16).padStart(64, '0');
  const mall = Buffer.concat([raw.subarray(0, 32), Buffer.from(bigS, 'hex').reverse().subarray(0, 32)]);
  lines[i] = 'sig ' + mall.toString('hex');
  writeFileSync(sigPath, lines.join('\n'));
  assert.notEqual(check(r, trusted.hex, 'python3').code, 0);
  lines[i] = 'sig ' + '0'.repeat(128);
  writeFileSync(sigPath, lines.join('\n'));
  assert.notEqual(check(r, trusted.hex, 'python3').code, 0);
});

test('with nothing able to check Ed25519 the install stops with instructions, it does not fall back to the checksum', () => {
  const out = check(release(), trusted.hex, 'none');
  assert.notEqual(out.code, 0);
  assert.match(out.text, /nothing that can check the release signature/);
  assert.match(out.text, /brew install openssl@3/);
  assert.match(out.text, /Nothing was installed/);
});

test('the key list in install.sh is the one the relay trusts', () => {
  const sh = spawnSync(process.env.TEST_SH || "sh", ['-c', `. "${INSTALL}"; printf %s "$TRUSTED_KEYS"`], { env: { ...process.env, HAVEN_INSTALL_SOURCE_ONLY: '1' }, encoding: 'utf8' }).stdout.trim().split(/\s+/).sort();
  const rs = spawnSync('sed', ['-n', '/pub const TRUSTED_KEYS/,/^];/p', new URL('../core/haven-relay/src/update/sig.rs', import.meta.url).pathname], { encoding: 'utf8' }).stdout;
  const inRelay = [...rs.matchAll(/^\s*"([0-9a-f]{64})"/gm)].map((m) => m[1]).sort();
  assert.ok(inRelay.length > 0);
  assert.deepEqual(sh, inRelay);
});
