import test from 'node:test';
import assert from 'node:assert/strict';
import { mintTurnCredentials, MAX_CREDENTIAL_TTL } from './turn-creds.mjs';

// The same vector is pinned in core/haven-net/src/turn.rs (`mint_credentials_known_vector`): if either side
// changes the credential format, the QA TURN server stops accepting the harness's credentials.
test('matches the relay\'s credential format', () => {
  const c = mintTurnCredentials('s3cret-for-vector', { now: 1000000000, ttlSecs: 3600 });
  assert.deepEqual(c, { user: '1000003600:haven', pass: 'P6Qz1RGOJEjVptTeHxtLQSHO0ks0sRovS7aN3bWu7HE=' });
});
test('the lifetime is capped at what the server accepts', () => {
  const c = mintTurnCredentials('x', { now: 10, ttlSecs: 10 * MAX_CREDENTIAL_TTL });
  assert.equal(c.user, `${10 + MAX_CREDENTIAL_TTL}:haven`);
});
test('refuses to mint without a secret', () => assert.throws(() => mintTurnCredentials('')));
