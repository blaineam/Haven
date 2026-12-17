# Relay access: TURN credentials, members-only DERP and call hairpin

## TURN credentials (automatic)

The relay's `turn_token` file is now only a signing secret; it is never published. The relay
mints time-limited credentials: `username = "<unix expiry>:haven"`,
`password = base64(HMAC-SHA256(secret, username))`, valid 24 hours, re-minted every 6 hours into
`interface.json` and the published interface blob (`turnUser`, `turnPass`). The server accepts only
such credentials (not expired, not more than 48 h ahead). The old static `haven` + secret pair is
refused. Members pick up new credentials the next time they read the interface (until then calls
fall back to STUN/hairpin). Allocations are closed after 12 hours, shaped to about 16 Mbit/s each
and 256 Mbit/s in total, and credential use is rate limited. Operators do nothing; restart the relay
to apply.

Client rule: if `credential_expiry(turnUser)` is less than ten minutes away (or unparsable), re-read
the relay interface before placing a call.

## DERP and call hairpin are members only

DERP admits only node ids the relay serves (circle members, their devices, sibling relays, the
relay itself). The call hairpin additionally needs a signed join. Nothing is logged or stored.
Operators who really want a public fabric can pass `--derp-open`, set `HAVEN_RELAY_DERP_OPEN=1`,
or `"derp_open": true` in the config file. Default is off (members only).
A device the relay does not know yet (a brand-new device before its roster reaches the relay) is
refused DERP until then; clients keep their other paths. Scan-to-link is one of them: a browser shows a code before any account has answered it, so its throwaway node comes up on the public rendezvous relays only (never on the relay that served the page) and the code names whichever one it settled on. The code is a locator, not a party, and the relay it names carries one sealed frame.

## /flag push worker

See `push/README.md`: the in-worker buckets are automatic; the owner applies
`push/cloudflare-flag-ratelimit.json` in the Cloudflare dashboard.
