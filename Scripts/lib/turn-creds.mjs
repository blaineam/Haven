// Time-limited TURN credentials the way `haven_net::mint_credentials_at` mints them
// (core/haven-net/src/turn.rs): username `<expiry>:<label>`, password = base64(HMAC-SHA256(secret, username)).
// The e2e harness uses this to talk to the QA TURN server on the Docker host (docs/QA.md, "TURN for calls").
import { createHmac } from 'node:crypto';

export const MAX_CREDENTIAL_TTL = 48 * 3600;

export function mintTurnCredentials(secret, { label = 'haven', ttlSecs = 24 * 3600, now = Math.floor(Date.now() / 1000) } = {}) {
  if (!secret) throw new Error('no TURN secret');
  const ttl = Math.min(ttlSecs, MAX_CREDENTIAL_TTL);
  const user = `${now + ttl}:${label}`;
  return { user, pass: createHmac('sha256', secret).update(user).digest('base64') };
}
