// A release waits here until the security tests are green on the very commit it ships.
//
//   GH_TOKEN=… node Scripts/release-gate.mjs --commit <sha> --ref <branch or tag at that commit>
//
// Per workflow the newest run on the commit decides: green lets the release on, red stops it, one
// still running is waited for, and where there is none (a commit whose push skipped CI, or did not
// touch what the workflow watches) one is started and waited for. The core tests are started without
// their macOS job.
//
// A green run on another commit counts in two cases only: this commit differs from that one in
// nothing but the version cut-release stamps, or, for the proofs, docs/formal is the same in both
// (they read nothing else).
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';

export const WORKFLOWS = [
  { file: 'core-security-tests.yml', inputs: ['linux_only=true'] },
  { file: 'dependency-audit.yml' },
  { file: 'cargo-audit.yml' },
  { file: 'security-proofs.yml', reads: ['docs/formal/', '.github/workflows/security-proofs.yml'] },
];
/** The files cut-release writes the version into. */
export const STAMPED = ['desktop/src-tauri/tauri.conf.json', 'apple/project.yml'];
const POLL_MS = 60_000;
const START_MS = 10 * 60_000; // a started run has to show up within this
const LIMIT_MS = 170 * 60_000; // the longest workflow stops itself after 120 minutes

/** What the runs of one workflow on the commit say: 'green', 'red', 'running' or 'none'. */
export function verdict(runs) {
  const newest = [...runs]
    .filter((r) => !['cancelled', 'skipped', 'stale'].includes(r.conclusion))
    .sort((a, b) => Date.parse(b.createdAt) - Date.parse(a.createdAt))[0];
  if (!newest) return 'none';
  if (newest.status !== 'completed') return 'running';
  return newest.conclusion === 'success' ? 'green' : 'red';
}

/** Does a green run of `workflow` still hold after these files changed? `null` = could not compare. */
export function stillHolds(changed, workflow) {
  if (!changed) return false;
  if (changed.every((f) => STAMPED.includes(f))) return true;
  return !!workflow.reads && !changed.some((f) => workflow.reads.some((r) => f === r || (r.endsWith('/') && f.startsWith(r))));
}

/** Wait for every workflow. `io` does the talking, so the tests can stand in for GitHub. */
export async function gate({ commit, ref, io, workflows = WORKFLOWS }) {
  const begun = io.now();
  const started = new Map();
  let waiting = workflows;
  for (;;) {
    const next = [];
    for (const w of waiting) {
      let state = verdict(io.runs(w.file, commit));
      if (state === 'none' && !started.has(w.file) && io.greenCommits(w.file).some((c) => stillHolds(io.changed(c, commit), w))) state = 'green';
      if (state === 'green') {
        io.say(`${w.file}: green`);
        continue;
      }
      if (state === 'red') throw new Error(`${w.file} failed on ${commit}. Nothing is released until it is green there.`);
      if (state === 'none') {
        if (!started.has(w.file)) {
          io.say(`${w.file}: not run on ${commit}, starting it`);
          io.start(w.file, ref, w.inputs ?? []);
          started.set(w.file, io.now());
        } else if (io.now() - started.get(w.file) > START_MS) {
          throw new Error(`${w.file} was started at ${ref}, but no run on ${commit} appeared. Has ${ref} moved on, or was it cancelled?`);
        }
      }
      next.push(w);
    }
    if (!next.length) return;
    waiting = next;
    if (io.now() - begun > LIMIT_MS) throw new Error(`gave up waiting for ${waiting.map((w) => w.file).join(', ')}`);
    await io.sleep(POLL_MS);
  }
}

function run(cmd, args) {
  const r = spawnSync(cmd, args, { encoding: 'utf8' });
  if (r.status !== 0) throw new Error(`${cmd} ${args.slice(0, 3).join(' ')}: ${(r.stderr || '').trim()}`);
  return r.stdout;
}
const list = (file, extra) =>
  JSON.parse(run('gh', ['run', 'list', '--workflow', file, '--json', 'headSha,status,conclusion,createdAt', ...extra]));
const github = {
  runs: (file, commit) => list(file, ['--commit', commit, '--limit', '20']),
  greenCommits: (file) => [...new Set(list(file, ['--status', 'success', '--limit', '30']).map((r) => r.headSha))],
  // A commit this clone does not have (a rebased branch) cannot be compared.
  changed: (a, b) => {
    const r = spawnSync('git', ['diff', '--name-only', '--no-renames', a, b], { encoding: 'utf8' });
    return r.status === 0 ? r.stdout.split('\n').filter(Boolean) : null;
  },
  start: (file, ref, inputs) => run('gh', ['workflow', 'run', file, '--ref', ref, ...inputs.flatMap((i) => ['-f', i])]),
  sleep: (ms) => new Promise((done) => setTimeout(done, ms)),
  now: () => Date.now(),
  say: (line) => console.log(line),
};

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  const arg = (name) => process.argv[process.argv.indexOf(name) + 1];
  const [commit, ref] = [arg('--commit'), arg('--ref')];
  if (!/^[0-9a-f]{40}$/.test(commit ?? '') || !process.argv.includes('--ref') || !ref) {
    console.error('usage: release-gate.mjs --commit <40-hex sha> --ref <branch or tag>');
    process.exit(2);
  }
  try {
    await gate({ commit, ref, io: github });
    console.log(`::notice title=release gate::security tests green on ${commit.slice(0, 9)}`);
  } catch (e) {
    console.log(`::error title=release gate::${e.message}`);
    process.exit(1);
  }
}
