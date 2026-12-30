// Guard: a release must be ONE Google Play commit (one submission). Google cancels an in-review
// submission whenever a newer edit is committed, which restarts review, so every extra commit
// is a delay. Fails when the Play workflows grow a second committing step on one run path.
//   node --test Scripts/check-play-single-commit.test.mjs
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const WF = new URL('../.github/workflows/', import.meta.url).pathname;
const GROUP = 'android-play-publish';

function load(text) {
  const r = spawnSync('ruby', ['-ryaml', '-rjson', '-e', 'puts JSON.generate(YAML.safe_load(STDIN.read, aliases: true))'],
    { input: text, encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  return JSON.parse(r.stdout);
}
const committing = (st) => /upload-google-play/.test(st.uses ?? '') || /fastlane\s+supply|supply-with-hold/.test(st.run ?? '');
const groupOf = (job, wf) => String((job.concurrency ?? wf.concurrency)?.group ?? '');
const cancels = (job, wf) => (job.concurrency ?? wf.concurrency)?.['cancel-in-progress'];

// Analyse one workflow document; returns a list of violation strings.
export function violations(wf) {
  const bad = [];
  for (const [jn, job] of Object.entries(wf.jobs ?? {})) {
    const steps = (job.steps ?? []).filter(committing);
    if (!steps.length) continue;
    const g = groupOf(job, wf);
    if (!g.includes(GROUP)) bad.push(`${jn}: Play-committing job is not in the ${GROUP} concurrency group`);
    if (cancels(job, wf) !== false) bad.push(`${jn}: concurrency must set cancel-in-progress: false`);
    // Only a testing-track companion promotion may be a second commit, and only if it can never run for production.
    const extra = steps.filter((s) => {
      const c = `${s.if ?? ''}`;
      const isPromote = /track_promote_to/.test(s.run ?? '');
      return !(isPromote && /extra_track\s*!=\s*''/.test(c) && /track\s*!=\s*'production'/.test(c));
    });
    if (extra.length > 1) bad.push(`${jn}: ${extra.length} Play-committing steps on one run path (${extra.map((s) => s.name).join(' | ')})`);
    for (const s of steps) {
      if (/upload-google-play/.test(s.uses ?? '')) bad.push(`${jn}: ${s.name} uses upload-google-play, which cannot carry the listing: use one fastlane supply call`);
    }
    // The release step must carry bundle AND listing together.
    for (const s of steps.filter((x) => /--aab\b/.test(x.run ?? ''))) {
      for (const need of ['--metadata_path', '--track', '--release_status'])
        if (!s.run.includes(need)) bad.push(`${jn}: ${s.name} must pass ${need} in the same call as --aab`);
      // The store page is shared by every track, so testing tracks leave it alone. That one guarded line is allowed.
      const always = s.run.replace(/^\s*\[ "\$TRACK" = production \] \|\| args\+=\(.*\)$/m, '');
      for (const skip of ['skip_upload_metadata', 'skip_upload_images', 'skip_upload_screenshots', 'skip_upload_changelogs'])
        if (always.includes(skip)) bad.push(`${jn}: ${s.name} skips listing parts (${skip}); the release edit must include them`);
    }
    // No listing sync (supply without an aab) after/beside a release in the same job.
    const hasRelease = steps.some((x) => /--aab\b/.test(x.run ?? ''));
    for (const s of steps) {
      const r = s.run ?? '';
      if (hasRelease && !/--aab\b/.test(r) && !/track_promote_to/.test(r)) bad.push(`${jn}: ${s.name} is a separate listing commit next to the release`);
    }
  }
  return bad;
}

const files = readdirSync(WF).filter((f) => /\.ya?ml$/.test(f));
const docs = Object.fromEntries(files.map((f) => [f, load(readFileSync(WF + f, 'utf8'))]));
const android = docs['android.yml'];

test('every checked-in workflow has at most one Play commit per run path', () => {
  for (const [f, d] of Object.entries(docs)) assert.deepEqual(violations(d), [], f);
});

test('android.yml: a release is bundle + listing in a single supply call', () => {
  const steps = android.jobs.build.steps;
  const rel = steps.filter((s) => /--aab\b/.test(s.run ?? ''));
  assert.equal(rel.length, 1);
  assert.ok(!steps.some((s) => /upload-google-play/.test(s.uses ?? '')));
  assert.match(rel[0].run, /--mapping\b/);
  assert.match(rel[0].run, /--rollout\b/);
});

test('every Play-committing job shares one concurrency group, never cancelling', () => {
  for (const [f, d] of Object.entries(docs))
    for (const [jn, job] of Object.entries(d.jobs ?? {}))
      if ((job.steps ?? []).some(committing)) {
        assert.ok(groupOf(job, d).includes(GROUP), `${f}:${jn}`);
        assert.equal(cancels(job, d), false, `${f}:${jn}`);
      }
});

test('the companion track exists only for testing tracks, never production', () => {
  const resolve = android.jobs.build.steps.find((s) => s.id === 'cfg').run;
  const sets = [...resolve.matchAll(/EXTRA="([^"]+)"/g)].map((m) => m[1]).filter(Boolean);
  assert.deepEqual(sets.sort(), ['alpha', 'internal']);
  const promote = android.jobs.build.steps.find((s) => s.id === 'playpromote');
  assert.match(promote.if, /track\s*!=\s*'production'/);
});

test('a notes-only dispatch never also runs the build job, and a main push never commits', () => {
  assert.match(android.jobs.build.if, /event_name != 'workflow_dispatch' && needs\.changes\.outputs\.android/);
  assert.match(android.jobs['play-listing'].if, /listing_only_version_code != ''/);
  const check = android.jobs.build.steps.find((s) => s.id === 'play');
  assert.match(check.if, /refs\/tags\/v/);
  for (const s of android.jobs.build.steps.filter(committing)) assert.match(s.if, /steps\.play\.outputs\.submit == 'true'/);
});

test('the listing-only lane refuses during review unless forced, and the review-state pre-check exists', () => {
  const j = android.jobs['play-listing'];
  assert.ok((android.on ?? android['true']).workflow_dispatch.inputs.force_listing_during_review);
  assert.ok(j.steps.some((s) => /Refuse while/.test(s.name ?? '') && /exit 1/.test(s.run)));
  assert.ok(j.steps.some((s) => /review-state\.rb/.test(s.run ?? '')));
  assert.ok(android.jobs.build.steps.some((s) => /review-state\.rb/.test(s.run ?? '')));
});

// The checker itself must still catch what it exists to catch.
test('a commit refused for review is held loudly, never silent', () => {
  const b = android.jobs.build.steps;
  assert.match(b.find((s) => s.id === 'playpublish').run, /supply-with-hold\.sh/);
  assert.match(b.find((s) => /Flag a Play publish/.test(s.name)).run, /NOT sent for review/);
  assert.match(readFileSync(new URL('./supply-with-hold.sh', import.meta.url), 'utf8'), /changes_not_sent_for_review true/);
});

test('fails on a second listing-sync commit after the release', () => {
  const d = structuredClone(android);
  d.jobs.build.steps.push({ name: 'Sync listing', if: "steps.play.outputs.submit == 'true'", run: 'fastlane supply --metadata_path m --skip_upload_aab true' });
  assert.match(violations(d).join('\n'), /Play-committing steps|separate listing commit/);
});
test('fails when the release step skips the listing', () => {
  const d = structuredClone(android);
  const s = d.jobs.build.steps.find((x) => /--aab\b/.test(x.run ?? ''));
  s.run += ' --skip_upload_images true';
  assert.match(violations(d).join('\n'), /skips listing parts/);
});
test('a candidate never changes the store page everyone sees', () => {
  const s = android.jobs.build.steps.find((x) => x.id === 'playpublish');
  assert.match(s.run, /\[ "\$TRACK" = production \] \|\| args\+=\(--skip_upload_metadata true --skip_upload_images true --skip_upload_screenshots true\)/);
});
test('fails when a job leaves the shared concurrency group or cancels', () => {
  const d = structuredClone(android);
  d.jobs['play-listing'].concurrency = { group: 'x', 'cancel-in-progress': true };
  assert.match(violations(d).join('\n'), /concurrency group/);
});
test('fails when the promotion step is not fenced off from production', () => {
  const d = structuredClone(android);
  const s = d.jobs.build.steps.find((x) => x.id === 'playpromote');
  s.if = "steps.play.outputs.submit == 'true'";
  assert.match(violations(d).join('\n'), /Play-committing steps/);
});
