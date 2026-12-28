#!/usr/bin/env node
// Proves the Google Play Android artifact (APK or AAB) carries NO unlock path (no licence verifier, claim client,
// Licensing-service endpoint, activation UI strings, signature library, or billing client) and never names the paid tier
// (owner decision 2026-12-27: no mention of a paid version, its limits or its features in the app).
//   node Scripts/check-play-artifact.mjs <play.apk|play.aab> ...        exit 0 = clean
//   node Scripts/check-play-artifact.mjs --expect-direct <direct.apk>   positive control: the markers MUST be there
// Markers are string constants and resource text, which survive R8 renaming. Searches every entry, raw and UTF-16LE.
import { execFileSync } from 'node:child_process';
import { argv, exit } from 'node:process';

export const MARKERS = [
  'HVL1', 'haven-android', 'licensed.wemiller.com', 'licensed-test.wemiller.com', '/v1/claim', '/v1/licence/refresh',
  'Have a Haven Plus licence code', 'plus_code_activate', 'org/bouncycastle/crypto/signers/Ed25519Signer',
  '/v1/checkout', 'Haven Plus', 'plus_headline', 'plus_support_note', 'plus_settings_row', 'plus_badge', 'plus_video_limit', 'plus_voice_limit',
  'com/android/billingclient', 'com.android.vending.billing', 'BillingClient',
];

export function scan(path, markers = MARKERS) {
  const names = execFileSync('unzip', ['-Z1', path], { maxBuffer: 1 << 26 }).toString().split('\n').filter(Boolean);
  const hits = new Map();
  for (const n of names) {
    let buf;
    try { buf = execFileSync('unzip', ['-p', path, n], { maxBuffer: 1 << 29 }); } catch { continue; }
    for (const m of markers) {
      if (buf.includes(Buffer.from(m, 'latin1')) || buf.includes(Buffer.from(m, 'utf16le'))) {
        if (!hits.has(m)) hits.set(m, n);
      }
    }
  }
  return hits;
}

if (import.meta.url === `file://${argv[1]}`) {
  const args = argv.slice(2);
  const direct = args[0] === '--expect-direct';
  const files = direct ? args.slice(1) : args;
  if (!files.length) { console.error('usage: check-play-artifact.mjs [--expect-direct] <artifact>...'); exit(2); }
  let bad = false;
  for (const f of files) {
    const hits = scan(f);
    if (direct) {
      const need = ['HVL1', 'licensed-test.wemiller.com', '/v1/claim', '/v1/checkout', 'Haven Plus', 'plus_support_note', 'plus_code_activate'];
      const missing = need.filter((m) => !hits.has(m));
      if (missing.length) { bad = true; console.error(`FAIL ${f}: scanner found no ${missing.join(', ')} in a direct build (scanner broken?)`); }
      else console.log(`ok   ${f}: direct build carries the unlock markers (${hits.size} found)`);
    } else if (hits.size) {
      bad = true;
      for (const [m, where] of hits) console.error(`FAIL ${f}: purchase/unlock marker "${m}" found in ${where}`);
    } else console.log(`ok   ${f}: no unlock or billing code, no word of a paid tier`);
  }
  exit(bad ? 1 : 0);
}
