#!/usr/bin/env node
// Claims guard: public copy must not make absolutes the code cannot prove.
//
//   node Scripts/check-claims.mjs             denylist scan + date-claim sync (CI, every change)
//   node Scripts/check-claims.mjs --release   also require a real, recent audit date (release gate)
//   node Scripts/check-claims.mjs --stamp YYYY-MM-DD   rewrite web/data/claims.json and every baked
//                                             copy of the date (use Scripts/stamp-audit-date.sh)
//
// The rules live in Scripts/claims-rules.json so other tools can reuse them. The one date a claim
// carries (the security audit) lives in web/data/claims.json. Pages show it through
// <span data-claim="auditDate">…</span> (the site script localizes it from that file); markdown uses
// <!-- claim:auditDate -->…<!-- /claim -->. The text inside is a baked English copy that this script
// keeps equal to the source, so the page reads right with scripts off.
import { readFileSync, writeFileSync, readdirSync, statSync, existsSync } from 'node:fs';
import { join, relative, resolve, sep } from 'node:path';

const ROOT = resolve(new URL('..', import.meta.url).pathname);
const CLAIMS = join(ROOT, 'web/data/claims.json');
const RULES = JSON.parse(readFileSync(join(ROOT, 'Scripts/claims-rules.json'), 'utf8')).rules;
const PLACEHOLDER = 'date set at release';
const MAX_AGE_DAYS = 90;

// Public copy: what a visitor, a store reviewer or a reader of the repo's front page can see.
const INCLUDE = [
  /^README\.md$/, /^SECURITY\.md$/, /^CONTRIBUTING\.md$/,
  /^docs\/[^/]+\.md$/,
  /^web\/(?!assets\/).*\.(html|json)$/,
  /^appstore-metadata[^/]*\.md$/,
  /^android\/fastlane\/metadata\/.*\.txt$/,
  /^desktop\/msix\/store-listing\.md$/,
  /^desktop\/flatpak\/.*\.xml$/,
  /^desktop\/src-tauri\/tauri\.conf\.json$/,
];
// Historical or internal records, not public claims.
const EXCLUDE = [/^docs\/(DECISIONS|RESILIENCE-DESIGN|ROADMAP|FIELD-RUN-[^/]*|QA|SUCCESSION|HAVEN-NET-RELAY|TOR|SEED-DROP-DESIGN)\.md$/, /^web\/data\/claims\.json$/];
const SKIP_DIRS = new Set(['node_modules', '.git', 'target', 'build', 'DerivedData']);

function walk(dir, out = []) {
  for (const name of readdirSync(dir)) {
    if (SKIP_DIRS.has(name)) continue;
    const p = join(dir, name);
    const st = statSync(p);
    if (st.isDirectory()) walk(p, out); else out.push(p);
  }
  return out;
}
const rel = (p) => relative(ROOT, p).split(sep).join('/');
const files = () => walk(ROOT).map(rel).filter((f) => INCLUDE.some((r) => r.test(f)) && !EXCLUDE.some((r) => r.test(f)));

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
const isoOk = (s) => /^\d{4}-\d{2}-\d{2}$/.test(s) && !Number.isNaN(Date.parse(s + 'T00:00:00Z')) &&
  new Date(s + 'T00:00:00Z').toISOString().slice(0, 10) === s;
const english = (iso) => { const [y, m, d] = iso.split('-').map(Number); return `${MONTHS[m - 1]} ${d}, ${y}`; };
const readClaims = () => JSON.parse(readFileSync(CLAIMS, 'utf8'));
const bakedText = (c) => (c.auditDate ? english(c.auditDate) : PLACEHOLDER);

const SPAN = /(<span data-claim="auditDate">)([^<]*)(<\/span>)/g;
const MARK = /(<!-- claim:auditDate -->)([\s\S]*?)(<!-- \/claim -->)/g;
// Inside a JSON string the quotes of the span are escaped.
const JSPAN = /(<span data-claim=\\"auditDate\\">)([^<]*)(<\/span>)/g;

function stamp(iso) {
  if (!isoOk(iso)) { console.error('stamp: date must be YYYY-MM-DD'); process.exit(2); }
  const c = readClaims();
  c.auditDate = iso;
  writeFileSync(CLAIMS, JSON.stringify(c, null, 2) + '\n');
  const text = english(iso);
  let n = 0;
  for (const f of files()) {
    const p = join(ROOT, f);
    const s = readFileSync(p, 'utf8');
    const t = s.replace(SPAN, (_, a, __, z) => a + text + z).replace(JSPAN, (_, a, __, z) => a + text + z).replace(MARK, (_, a, __, z) => a + text + z);
    if (t !== s) { writeFileSync(p, t); n++; }
  }
  console.log(`audit date ${iso} (${text}) written to web/data/claims.json and ${n} file(s)`);
}

function scan() {
  const findings = [];
  const c = readClaims();
  const want = bakedText(c);
  if (c.auditDate && !isoOk(c.auditDate)) findings.push('web/data/claims.json: auditDate must be empty or YYYY-MM-DD');
  const compiled = RULES.map((r) => ({ ...r, re: new RegExp(r.pattern, (r.flags || '').replace('g', '') + 'g') }));
  for (const f of files()) {
    const text = readFileSync(join(ROOT, f), 'utf8');
    // The baked date must equal the source.
    for (const re of [SPAN, JSPAN, MARK]) {
      for (const m of text.matchAll(re)) {
        if (m[2] !== want) findings.push(`${f}: baked audit date "${m[2]}" differs from web/data/claims.json ("${want}"); run Scripts/stamp-audit-date.sh`);
      }
    }
    for (const r of compiled) {
      if ((r.allowPaths || []).some((a) => f.startsWith(a))) continue;
      for (const m of text.matchAll(r.re)) {
        if (r.needsNear) {
          const near = text.slice(Math.max(0, m.index - 400), m.index + m[0].length + 400);
          if (new RegExp(r.needsNear).test(near)) continue;
        }
        const line = text.slice(0, m.index).split('\n').length;
        findings.push(`${f}:${line}: [${r.id}] "${m[0]}" - ${r.why} Try: ${r.hint}`);
      }
    }
  }
  // Every language that has the dated claim must carry the span, so none can drift to an undated copy.
  const dir = join(ROOT, 'web/i18n');
  if (existsSync(dir)) {
    const by = {};
    for (const n of readdirSync(dir).filter((x) => x.endsWith('.json'))) {
      const [page, lang] = n.replace(/\.json$/, '').split('.');
      const d = JSON.parse(readFileSync(join(dir, n), 'utf8'));
      (by[page] ||= {})[lang] = d;
    }
    for (const [page, langs] of Object.entries(by)) {
      for (const [k, v] of Object.entries(langs.en || {})) {
        if (typeof v !== 'string' || !v.includes('data-claim="auditDate"')) continue;
        for (const [lang, d] of Object.entries(langs)) {
          if (!String(d[k] || '').includes('data-claim="auditDate"')) findings.push(`web/i18n/${page}.${lang}.json: "${k}" lost its dated audit span`);
        }
      }
    }
  }
  return findings;
}

function release() {
  const c = readClaims();
  if (!c.auditDate) return ['release: web/data/claims.json auditDate is empty; run Scripts/stamp-audit-date.sh <date of the FINAL audit>'];
  if (!isoOk(c.auditDate)) return ['release: auditDate is not YYYY-MM-DD'];
  const days = (Date.now() - Date.parse(c.auditDate + 'T00:00:00Z')) / 86400e3;
  if (days < -1) return [`release: auditDate ${c.auditDate} is in the future`];
  if (days > MAX_AGE_DAYS) return [`release: the audit date ${c.auditDate} is ${Math.floor(days)} days old (limit ${MAX_AGE_DAYS}); run a new audit and stamp it, or soften the claim`];
  return [];
}

const arg = process.argv[2];
if (arg === '--stamp') { stamp(process.argv[3] || ''); process.exit(0); }
const problems = [...scan(), ...(arg === '--release' ? release() : [])];
if (problems.length) {
  console.error(`claims guard: ${problems.length} problem(s)\n` + problems.map((p) => '  ' + p).join('\n'));
  process.exit(1);
}
console.log(`claims guard: ok (${files().length} public files, ${RULES.length} rules${arg === '--release' ? ', audit date current' : ''})`);
