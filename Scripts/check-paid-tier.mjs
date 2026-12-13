#!/usr/bin/env node
// Haven Plus guard (docs/PAID-TIER.md). Fails when:
//  1. a Plus/entitlement symbol appears in code that touches the wire, the relay, push or the extensions
//     (entitlement is a composer/picker/theme-chooser concern, decided on device, never transmitted);
//  2. docs/paid-tier.json is malformed or its ids/limits are inconsistent;
//  3. the optional-support note is missing from any of the 9 Apple locales.
// Usage: node Scripts/check-paid-tier.mjs [rootDir]
import { readFileSync, readdirSync, statSync, existsSync } from 'node:fs';
import { join, relative } from 'node:path';

const root = process.argv[2] || new URL('..', import.meta.url).pathname;
const problems = [];

// Symbols that mean "this code asks or knows about the paid tier".
const SYMBOLS = /\b(PlusStore|PlusTier|PlusProduct|PlusReason|PlusSheet|PlusPaywall|plusPaywall|PlusEntitlement|haven\.plus\.|HavenPlus|havenPlus|plus_entitled|isPlusEntitled)\b/;

// Code that must never know: wire, relay, push, share/notification extensions, the Rust core.
const FORBIDDEN = ['core', 'relay', 'push', 'apple/Shared', 'apple/HavenNotificationService', 'apple/HavenShareExtension',
  'apple/HavenBroadcast', 'apple/HavenIntents', 'apple/WatchShared', 'apple/HavenFFI.xcframework', 'web-client', 'web'];
const SKIP_DIR = new Set(['node_modules', 'target', 'build', '.git', 'dist']);
const EXT = /\.(rs|swift|kt|java|js|mjs|ts|toml|json|proto|yml|yaml|h|m)$/;

function walk(dir, out = []) {
  if (!existsSync(dir)) return out;
  for (const n of readdirSync(dir)) {
    if (SKIP_DIR.has(n)) continue;
    const p = join(dir, n);
    const st = statSync(p);
    if (st.isDirectory()) walk(p, out); else if (EXT.test(n)) out.push(p);
  }
  return out;
}

for (const zone of FORBIDDEN) {
  for (const f of walk(join(root, zone))) {
    if (statSync(f).size > 2_000_000) continue;
    const lines = readFileSync(f, 'utf8').split('\n');
    lines.forEach((l, i) => {
      if (SYMBOLS.test(l)) problems.push(`${relative(root, f)}:${i + 1}: paid-tier symbol in wire/relay/push/extension code: ${l.trim().slice(0, 100)}`);
    });
  }
}

// 2. the shared table.
const specPath = join(root, 'docs/paid-tier.json');
if (!existsSync(specPath)) problems.push('docs/paid-tier.json is missing');
else {
  try {
    const s = JSON.parse(readFileSync(specPath, 'utf8'));
    const ids = Object.values(s.products || {}).map((p) => p.id);
    if (ids.length !== 2 || new Set(ids).size !== 2) problems.push('paid-tier.json: need exactly two distinct product ids (yearly, lifetime; no monthly plan)');
    if (!Object.values(s.products || {}).some((p) => p.kind === 'lifetime')) problems.push('paid-tier.json: a subscription needs a lifetime option');
    if (!(s.limits?.freeVideoSeconds < s.limits?.paidVideoSeconds)) problems.push('paid-tier.json: free media limit must be below the paid limit');
    if (!(s.freePalettes || []).includes('sunset')) problems.push('paid-tier.json: the default theme (sunset) must be free');
    if ((s.alwaysFree || []).indexOf('file sharing') < 0) problems.push('paid-tier.json: file sharing must stay in alwaysFree');
    const all = [...(s.freePalettes || []), ...(s.paidPalettes || [])];
    if (new Set(all).size !== all.length) problems.push('paid-tier.json: a palette is both free and paid');
  } catch (e) { problems.push('docs/paid-tier.json does not parse: ' + e.message); }
}

// 3. the optional-support note in all nine locales (Apple catalog).
const cat = join(root, 'apple/HavenApp/Localizable.xcstrings');
if (existsSync(cat)) {
  const d = JSON.parse(readFileSync(cat, 'utf8'));
  const key = Object.keys(d.strings).find((k) => k.startsWith('Haven Plus is completely optional'));
  if (!key) problems.push('Localizable.xcstrings: the Haven Plus optional-support note is missing');
  else for (const l of ['de', 'es', 'fr', 'it', 'ja', 'ko', 'pt-BR', 'zh-Hans']) {
    if (!d.strings[key].localizations?.[l]?.stringUnit?.value) problems.push(`Localizable.xcstrings: support note not translated for ${l}`);
  }
}

if (problems.length) { console.error('check-paid-tier: FAILED\n' + problems.map((p) => '  ' + p).join('\n')); process.exit(1); }
console.log('check-paid-tier: ok');
