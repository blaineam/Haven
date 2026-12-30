// Which release-gate suites run in which GitHub job, and which only the Mac can run.
//   node plan.mjs plan <Haven checkout>          → GITHUB_OUTPUT: suites no group knows yet (new ones), by machine
//   node plan.mjs summary <Haven checkout> <dir> → one table of every group's results; fails unless every suite passed
import { appendFileSync, existsSync, readdirSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export const GROUPS = {
  core: ['core', 'fabric'],
  desktop: ['desktop'],
  'desktop-app': ['desktop-build'],
  scripts: ['desktop-ui', 'desktop-ui-test', 'push-worker', 'web', 'qa-harness', 'web-push-sw', 'paid-tier'],
  browser: ['web-client-browser'],
  'android-native': ['android-native'],
  android: ['android'],
  'android-release': ['android-minified'],
  logic: ['apple-logic'],
  watch: ['ui-watch', 'watch-build'],
  'mac-unit': ['apple-unit'],
  'mac-ui': ['ui-mac', 'macos'],
  iphone: ['ios'],
  ipad: ['ui-ipad'],
};
// The fleet run needs two accounts on four devices with the owner's signing, an Android emulator beside a Mac guest, and a TURN server.
export const MAC_ONLY = ['e2e'];

const [cmd, root, dir] = process.argv.slice(2);
const cfg = (await import(pathToFileURL(resolve(root, 'soren.config.mjs')).href)).default;
const gate = cfg.release.requireGreen;
const known = new Set([...Object.values(GROUPS).flat(), ...MAC_ONLY]);
const fresh = gate.filter((s) => !known.has(s));

if (cmd === 'plan') {
  const apple = fresh.filter((s) => cfg.suites[s]?.type === 'xcodebuild-test' || /apple|\bios\b|xcodebuild|simctl/i.test(JSON.stringify(cfg.suites[s] || {})));
  const other = fresh.filter((s) => !apple.includes(s));
  console.log(`new suites: ${fresh.join(', ') || 'none'}`);
  appendFileSync(process.env.GITHUB_OUTPUT, `extra=${other.join(' ')}\nextra_apple=${apple.join(' ')}\n`);
} else if (cmd === 'summary') {
  const seen = new Map();
  for (const d of existsSync(dir) ? readdirSync(dir) : []) {
    const f = join(dir, d, 'soren-results.json');
    if (!existsSync(f)) continue;
    const j = JSON.parse(readFileSync(f, 'utf8'));
    for (const s of j.suites || j.results || []) seen.set(s.name, s);
  }
  const all = [...new Set([...gate, ...Object.values(GROUPS).flat()])].filter((s) => cfg.suites[s] && !MAC_ONLY.includes(s));
  let bad = 0;
  const rows = all.map((s) => {
    const r = seen.get(s);
    // A suite that ran only half of itself must not read as green.
    const half = r && /connected skipped/.test(r.summary || '');
    const state = !r ? 'NO RESULT' : r.skipped ? 'SKIPPED' : half ? 'INCOMPLETE' : r.ok ? 'PASS' : 'FAIL';
    if (state !== 'PASS') bad++;
    return `| ${s} | ${state} | ${String(r?.summary || '').replace(/[|\n]/g, ' ').slice(0, 300)} | ${r ? Math.round((r.ms || 0) / 6000) / 10 : ''} |`;
  });
  const text = `### Haven QA on GitHub\n\n| suite | result | detail | minutes |\n|---|---|---|---|\n${rows.join('\n')}\n\nOnly on the Mac: ${MAC_ONLY.join(', ')}\n`;
  console.log(text);
  if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, text);
  process.exit(bad ? 1 : 0);
}
