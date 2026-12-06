import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  num, delta, parseUiNodes, findNode, center, CONSENT, isConsentSurface, fgsTypes, holdsMediaProjection,
  auditShareLog, longSide, remoteSlots, sharedScreen, suspendedFor, liftedFrom, missingPerfFields,
  persistExportAllowance, reactLatency, ingestedFirst, feedNotGatedOnDmWarm, PERF_FIELDS,
  nonDecreasing, recordProgress, badgeTransitions, adbDeviceGone, qemuCrashSince, stubIdleRates, judgeIdleExports,
} from './e2e-steps.mjs';

test('num / delta treat missing and junk as zero', () => {
  assert.equal(num(undefined), 0);
  assert.equal(num('3'), 0);
  assert.equal(num(NaN), 0);
  assert.equal(delta({ a: 2 }, { a: 5 }, 'a'), 3);
  assert.equal(delta(undefined, { a: 5 }, 'a'), 5);
  assert.equal(delta({ a: 5 }, {}, 'a'), -5);
});

const CONSENT_XML = `<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
<node index="0" text="Share your screen with Haven?" resource-id="android:id/alertTitle" class="android.widget.TextView" content-desc="" clickable="false" bounds="[63,800][1017,900]" />
<node index="1" text="A single app" resource-id="com.android.systemui:id/screen_share_mode_spinner" class="android.widget.Spinner" content-desc="" clickable="true" bounds="[63,950][1017,1050]" />
<node index="2" text="Cancel" resource-id="android:id/button2" class="android.widget.Button" content-desc="" clickable="true" bounds="[500,1200][700,1300]" />
<node index="3" text="Next" resource-id="android:id/button1" class="android.widget.Button" content-desc="" clickable="true" bounds="[750,1200][1000,1300]" />
<node index="4" text="" resource-id="" class="android.widget.FrameLayout" content-desc="Don&apos;t &amp; stop" clickable="false" bounds="[0,0][10,10]" />
</hierarchy>`;

test('parseUiNodes reads text, desc, bounds and clickability', () => {
  const nodes = parseUiNodes(CONSENT_XML);
  assert.equal(nodes.length, 5);
  assert.deepEqual(nodes[1].bounds, [63, 950, 1017, 1050]);
  assert.equal(nodes[1].clickable, true);
  assert.equal(nodes[4].desc, "Don&apos;t & stop");   // &amp; decoded; &apos; is not in uiautomator's output
});

test('consent vocabulary finds the chooser, the buttons and the surface', () => {
  const nodes = parseUiNodes(CONSENT_XML);
  assert.ok(isConsentSurface(nodes));
  assert.equal(findNode(nodes, CONSENT.single).text, 'A single app');
  assert.equal(findNode(nodes, CONSENT.cancel).text, 'Cancel');
  assert.equal(findNode(nodes, CONSENT.confirm).text, 'Next');
  assert.equal(findNode(nodes, CONSENT.entire), null);
  assert.deepEqual(center(findNode(nodes, CONSENT.confirm)), [875, 1250]);
  assert.ok(CONSENT.entire.test('Entire screen'));
  assert.ok(CONSENT.entire.test('Share entire screen'));
  assert.ok(CONSENT.single.test('Share one app'));
  assert.ok(CONSENT.confirm.test('Share screen'));
  assert.ok(CONSENT.confirm.test('Start now'));
  assert.ok(!isConsentSurface(parseUiNodes('<node text="Haven" bounds="[0,0][1,1]" />')));
});

test('fgsTypes ORs every foregroundServiceType and spots mediaProjection', () => {
  const held = 'ServiceRecord{…}\n  isForeground=true foregroundId=7 foregroundServiceType=0x00000021\n';
  const dropped = '  isForeground=true foregroundId=7 foregroundServiceType=0x00000081\n';
  assert.equal(fgsTypes(held), 0x21);
  assert.ok(holdsMediaProjection(held));
  assert.ok(!holdsMediaProjection(dropped));
  assert.ok(!holdsMediaProjection(''));
  assert.ok(holdsMediaProjection('types=dataSync|mediaProjection'));
});

test('auditShareLog demands FGS-ready before EVERY capture and flags failures', () => {
  const good = [
    'I HavenScreenShare: FGS mediaProjection ready=true after 40ms',
    'I HavenScreenShare: capture started; adding screen track to 1 peer(s)',
    'I HavenScreenShare: FGS mediaProjection ready=true after 35ms',
    'I HavenScreenShare: capture started; adding screen track to 1 peer(s)',
  ].join('\n');
  assert.deepEqual(auditShareLog(good), { captures: 2, ordered: true, failures: [] });
  const reused = [
    'I HavenScreenShare: FGS mediaProjection ready=true after 40ms',
    'I HavenScreenShare: capture started; adding screen track to 1 peer(s)',
    'I HavenScreenShare: capture started; adding screen track to 1 peer(s)',
  ].join('\n');
  assert.equal(auditShareLog(reused).ordered, false);
  const failed = 'E HavenScreenShare: screen share start failed\njava.lang.SecurityException: Media projections require a foreground service';
  assert.equal(auditShareLog(failed).failures.length, 2);
  assert.equal(auditShareLog('').captures, 0);
});

test('remote slots: a shared screen is found and kept apart from the camera', () => {
  const call = { remote_tracks: {
    aa: { camera: { track_id: 'v0', frames_decoded: 10 }, screen: null },
    bb: { camera: { track_id: 'v1' }, screen: { track_id: 's1', stream_ids: ['screen'], width: 720, height: 1280 } },
  } };
  assert.equal(remoteSlots(call).length, 2);
  const s = sharedScreen(call);
  assert.equal(s.peer, 'bb');
  assert.notEqual(s.screen.track_id, s.camera.track_id);
  assert.equal(longSide(s.screen.width, s.screen.height), 1280);
  assert.equal(sharedScreen({ remote_tracks: { aa: { camera: {}, screen: null } } }), null);
  assert.equal(sharedScreen(null), null);
});

test('gate reasons: suspended FOR a reason, and lifted from it even while still hot', () => {
  assert.ok(suspendedFor({ suspended: true, reason: 'haven-call,system-call' }, 'haven-call'));
  assert.ok(!suspendedFor({ suspended: true, reason: 'thermal=serious' }, 'haven-call'));
  assert.ok(!suspendedFor({ suspended: false, reason: '' }, 'haven-call'));
  assert.ok(liftedFrom({ suspended: false, reason: '' }, 'haven-call'));
  assert.ok(liftedFrom({ suspended: true, reason: 'thermal=serious' }, 'haven-call'));
  assert.ok(!liftedFrom({ suspended: true, reason: 'haven-call' }, 'haven-call'));
  assert.ok(!liftedFrom(null, 'haven-call'));
});

test('perf fields: absent section / partial section are reported by name', () => {
  assert.deepEqual(missingPerfFields(undefined), PERF_FIELDS);
  const full = Object.fromEntries(PERF_FIELDS.map((k) => [k, 0]));
  assert.deepEqual(missingPerfFields(full), []);
  const { heldRefSetSize, ...partial } = full;
  assert.deepEqual(missingPerfFields(partial), ['heldRefSetSize']);
  assert.equal(persistExportAllowance(0), 2);
  assert.equal(persistExportAllowance(10_000), 6);
  assert.equal(persistExportAllowance(-5), 2);
  assert.equal(persistExportAllowance(29_900, 5), 18, 'each user action exports at once on top of the cadence');
  assert.equal(persistExportAllowance(10_000, -3), 6);
  assert.equal(reactLatency({ react_latency: { engineAppliedMs: 3.5, publishedMs: 42 } }), 42);
  assert.equal(reactLatency({ react_latency: { engineAppliedMs: 3.5, publishedMs: -1 } }), Infinity);
  assert.equal(reactLatency({ react_latency: { engineAppliedMs: 7 } }), 7);
  assert.equal(reactLatency({ react_latency: {} }), null);
  assert.equal(reactLatency({}), null);
});

test('launch: active circle ingested first, and the feed paint not gated on the DM warm', () => {
  assert.ok(ingestedFirst({ a: 100, b: 300 }, 'a'));
  assert.ok(ingestedFirst({ a: 100 }, 'a'));
  assert.ok(!ingestedFirst({ a: 400, b: 300 }, 'a'));
  assert.ok(!ingestedFirst({ b: 300 }, 'a'));
  assert.ok(feedNotGatedOnDmWarm({ first_feed_rendered_ms: 800, dm_warmup_done_ms: 1200 }));
  assert.ok(feedNotGatedOnDmWarm({ first_feed_rendered_ms: 800, dm_warmup_done_ms: null }));
  assert.ok(!feedNotGatedOnDmWarm({ first_feed_rendered_ms: 1300, dm_warmup_done_ms: 1200 }));
  assert.ok(!feedNotGatedOnDmWarm({ first_feed_rendered_ms: null }));
});

test('progress: monotonic got series and give-up detection per watched ref', () => {
  assert.ok(nonDecreasing([0, 3, 3, 10]));
  assert.ok(!nonDecreasing([0, 5, 4]));
  assert.ok(nonDecreasing([]));
  const rec = {};
  const present = new Set();
  const has = (r) => present.has(r);
  recordProgress(rec, { media_transfers: [{ ref: 'v', got: 1, total: 10, lane: 'relay' }] }, ['v', 'p'], has);
  recordProgress(rec, { media_transfers: [{ ref: 'v', got: 4, total: 10, lane: 'relay' }] }, ['v', 'p'], has);
  present.add('v');
  recordProgress(rec, { media_transfers: [] }, ['v', 'p'], has);
  assert.deepEqual(rec.v.got, [1, 4]);
  assert.equal(rec.v.total, 10);
  assert.deepEqual(rec.v.lanes, ['relay']);
  assert.ok(rec.v.present && !rec.v.gaveUp);
  assert.deepEqual(rec.p.got, []);
  const bad = {};
  recordProgress(bad, { media_transfers: [{ ref: 'x', got: 2, total: 9, lane: 'peer' }] }, ['x'], () => false);
  recordProgress(bad, { media_transfers: [{ ref: 'x', got: 5, total: 9, lane: 'peer' }], media_gave_up: ['x'] }, ['x'], () => false);
  assert.ok(bad.x.gaveUp && bad.x.gaveUpWhileReceiving);
});

test('progress: the pill\'s transition log proves synced → syncing → synced', () => {
  const c = 'c1';
  const h = [
    { circle: c, state: 'synced', detail: 'synced', pending: 0, atMs: 100 },
    { circle: c, state: 'syncing', detail: 'queued 2', pending: 2, atMs: 210 },
    { circle: 'other', state: 'syncing', detail: 'queued 1', pending: 1, atMs: 215 },
    { circle: c, state: 'syncing', detail: 'sending 0/1', pending: 1, atMs: 220 },
    { circle: c, state: 'synced', detail: 'synced', pending: 0, atMs: 900 },
  ];
  const t = badgeTransitions(h, { sinceMs: 200, circle: c });
  assert.equal(t.sawSending, true);
  assert.equal(t.settled, true);
  assert.deepEqual(t.seq, ['syncing:2(queued 2)', 'syncing:1(sending 0/1)', 'synced:0']);
  // still sending at the end → not settled
  assert.equal(badgeTransitions(h.slice(0, 4), { sinceMs: 200, circle: c }).settled, false);
  // never left synced → neither
  const idle = badgeTransitions([h[0], h[4]], { circle: c });
  assert.equal(idle.sawSending, false);
  assert.equal(idle.settled, false);
  // entries before the post don't count, other circles don't count, junk is tolerated
  assert.equal(badgeTransitions(h, { sinceMs: 1000, circle: c }).sawSending, false);
  assert.equal(badgeTransitions(h, { sinceMs: 0, circle: 'nope' }).sawSending, false);
  assert.equal(badgeTransitions(undefined).sawSending, false);
  // a syncing row with 0 pending is not a send
  assert.equal(badgeTransitions([{ circle: c, state: 'syncing', pending: 0, atMs: 5 }], { circle: c }).sawSending, false);
});

test('adbDeviceGone: a vanished emulator, not a failing command', () => {
  assert.equal(adbDeviceGone('adb: error: failed to get feature set: no devices/emulators found'), true);
  assert.equal(adbDeviceGone("error: device 'emulator-5554' not found"), true);
  assert.equal(adbDeviceGone('adb: device offline'), true);
  assert.equal(adbDeviceGone('run-as: package not debuggable: com.blaineam.haven'), false);
  assert.equal(adbDeviceGone('exit 1: cat: files/qa/x: No such file or directory'), false);
  assert.equal(adbDeviceGone(undefined), false);
});

test('qemuCrashSince: only a qemu report written during this run', () => {
  const t0 = 1_000_000;
  const reports = [
    { name: 'qemu-system-aarch64-2026-09-30-023709.ips', mtimeMs: t0 - 5 },           // before the run
    { name: 'Haven-2026-09-30-090000.ips', mtimeMs: t0 + 50 },                          // not qemu
    { name: 'qemu-system-aarch64-2026-09-30-090434.ips', mtimeMs: t0 + 10 },
    { name: 'qemu-system-aarch64-headless-2026-09-30-091000.ips', mtimeMs: t0 + 20 },
  ];
  assert.equal(qemuCrashSince(reports, t0), 'qemu-system-aarch64-headless-2026-09-30-091000.ips');
  assert.equal(qemuCrashSince(reports.slice(0, 2), t0), null);
  assert.equal(qemuCrashSince(undefined, t0), null);
});

test('stubIdleRates: /notify per minute and own-relay polls inside the window only', () => {
  const at = (hms) => new Date(`2026-09-30T${hms}`).getTime();
  const log = [
    '2026-09-30 11:15:36.197 Haven[1:2] [haven.call] push /notify ok',                 // before
    '2026-09-30 11:15:39.011 Haven[1:2] [haven.relay] poll OWN relay default: 104 keys, 17 new',
    '2026-09-30 11:15:39.050 Haven[1:2] [haven.call] push /notify ok',
    '2026-09-30 11:15:40.050 Haven[1:2] [haven.call] push /notify HTTP 500: nope',
    '2026-09-30 11:16:00.000 Haven[1:2] [haven.relay] poll OWN relay dm:a-b: 75 keys, 0 new, 8 control re-offered',
    'garbage line push /notify ok',
    '2026-09-30 11:17:00.000 Haven[1:2] [haven.call] push /notify ok',                 // after
  ].join('\n');
  const r = stubIdleRates(log, at('11:15:38.000'), at('11:16:38.000'));
  assert.equal(r.notify, 2);
  assert.equal(r.perMin, 2);
  assert.equal(r.polls, 2);
  assert.equal(r.pollsWithNew, 1);
  assert.equal(stubIdleRates(undefined, 0, 1).notify, 0);
});

test('judgeIdleExports: an export caused by a real inbound change is allowed', () => {
  const before = { persistExportCount: 16 };
  const after = { persistExportCount: 17,
    recentExports: ['900 authored', '5600 schedulePersist():4655'],
    recentChanged: ['5000 live c=c1C3KWOSU3 tag=04'] };
  const r = judgeIdleExports(before, after, { sinceMs: 1000, untilMs: 61_000 });
  assert.equal(r.ok, true);
  assert.equal(r.attributed.length, 1);
  assert.deepEqual(r.attributed[0].cause, ['live c=c1C3KWOSU3 tag=04']);
  // several changes coalesced into one debounced export are one export, and fine
  const burst = judgeIdleExports(before, { ...after, recentChanged: ['5000 live a', '5200 live b', '5300 mailbox changed=1 unlocked=0'] },
    { sinceMs: 1000, untilMs: 61_000 });
  assert.equal(burst.ok, true);
  // a change the export captured while the receive was still returning (within the grace)
  assert.equal(judgeIdleExports(before, { ...after, recentChanged: ['6000 selfsync'] }, { sinceMs: 1000, untilMs: 61_000 }).ok, true);
});

test('judgeIdleExports: re-offer / duplicate / timer-driven exports are red', () => {
  const before = { persistExportCount: 16 };
  // no inbound change at all (a roster repeat or duplicate never notes one)
  const noCause = judgeIdleExports(before, { persistExportCount: 17, recentExports: ['30000 persistNow:2933'], recentChanged: [] },
    { sinceMs: 1000, untilMs: 61_000 });
  assert.equal(noCause.ok, false);
  assert.equal(noCause.unattributed[0].what, 'persistNow:2933');
  // one real change cannot excuse a second, timer-driven export later on
  const twice = judgeIdleExports(before, { persistExportCount: 18,
    recentExports: ['5600 schedulePersist():4655', '35000 schedulePersist():4655'], recentChanged: ['5000 live x'] },
  { sinceMs: 1000, untilMs: 61_000 });
  assert.equal(twice.ok, false);
  assert.equal(twice.attributed.length, 1);
  assert.equal(twice.unattributed.length, 1);
  // a change too long before the export is not its cause
  assert.equal(judgeIdleExports(before, { persistExportCount: 17, recentExports: ['40000 x'], recentChanged: ['5000 live x'] },
    { sinceMs: 1000, untilMs: 61_000 }).ok, false);
  // exports the ring lost are unattributed
  const lost = judgeIdleExports(before, { persistExportCount: 19, recentExports: ['5600 y'], recentChanged: ['5000 live'] },
    { sinceMs: 1000, untilMs: 61_000 });
  assert.equal(lost.ok, false);
  assert.equal(lost.unattributed.length, 2);
});

test('judgeIdleExports: no exports is green; an old dump without the rings keeps the strict rule', () => {
  assert.equal(judgeIdleExports({ persistExportCount: 3 }, { persistExportCount: 3 }, { sinceMs: 0, untilMs: 1 }).ok, true);
  const legacy = judgeIdleExports({ persistExportCount: 3 }, { persistExportCount: 4 }, { sinceMs: 0, untilMs: 1 });
  assert.equal(legacy.ok, false);
  assert.equal(legacy.legacy, true);
});

// ── custom emoji / GIF decisions ───────────────────────────────────────────────────────────────
import {
  makePng, makeGif, EMOJI_CAPS, emojiSetKeys, hasEmoji, setsAgree, inlineResolved, chipsRose,
  motionVerdict, settledToRest, gifVerdict, rejectedCleanly, relayPackServed, emojiToken, emojiName,
  relayPackOf, relayPackAccepted, tamperHeld, imageRefused, entryGone, packNotReplicated,
} from './e2e-steps.mjs';

const sec = (e) => ({ emoji: e });

test('test images are real: PNG header + dimensions, GIF with two image descriptors and a loop block', () => {
  const p = makePng(64, 48);
  assert.equal(p.subarray(1, 4).toString(), 'PNG');
  assert.equal(p.readUInt32BE(16), 64);
  assert.equal(p.readUInt32BE(20), 48);
  assert.ok(makePng(64, 64, [1, 2, 3], 300 * 1024).length > EMOJI_CAPS.staticEmoji, 'pad pushes it over the static cap');
  const g = makeGif(32, 16);
  assert.equal(g.subarray(0, 6).toString(), 'GIF89a');
  assert.equal(g.readUInt16LE(6), 32);
  assert.equal(g.readUInt16LE(8), 16);
  assert.ok(g.includes(Buffer.from('NETSCAPE2.0')), 'loops forever');
  assert.equal(g.at(-1), 0x3b, 'trailer');
  assert.ok(g.length < EMOJI_CAPS.animatedEmoji);
});

test('emoji set keys, membership and agreement', () => {
  const a = sec({ circle_set: [{ name: 'b', ref: 'r2', animated: true }, { name: 'a', ref: 'r1', animated: false }] });
  const b = sec({ circle_set: [{ name: 'a', ref: 'r1', animated: false }, { name: 'b', ref: 'r2', animated: true }] });
  assert.deepEqual(emojiSetKeys(a), ['a:r1', 'b:r2']);
  assert.ok(hasEmoji(a, 'b', true) && !hasEmoji(a, 'b', false) && !hasEmoji(a, 'zz'));
  assert.ok(setsAgree([a, b]));
  assert.ok(!setsAgree([a, sec({ circle_set: [{ name: 'a', ref: 'r1' }] })]), 'a missing entry is not agreement');
  assert.ok(!setsAgree([]) && !setsAgree([null]), 'nothing to compare is not agreement');
  assert.ok(!setsAgree([a, sec({ circle_set: [{ name: 'a', ref: 'DIFFERENT' }, { name: 'b', ref: 'r2' }] })]), 'same names, different image');
});

test('inline resolution requires resolved to rise and unresolved not to', () => {
  const before = sec({ inline: { resolved: 1, unresolved: 0 } });
  assert.deepEqual(inlineResolved(before, sec({ inline: { resolved: 2, unresolved: 0 } })), { ok: true, resolved: 1, unresolved: 0 });
  assert.equal(inlineResolved(before, sec({ inline: { resolved: 2, unresolved: 1 } })).ok, false);
  assert.equal(inlineResolved(before, before).ok, false, 'nothing rendered');
  assert.equal(inlineResolved(undefined, sec({ inline: { resolved: 1, unresolved: 0 } })).ok, true);
});

test('reaction chips: each kind must rise by what was asked', () => {
  const b = sec({ reaction_chips: { emoji: 1, custom: 0, gif: 0 } });
  const a = sec({ reaction_chips: { emoji: 1, custom: 1, gif: 1 } });
  assert.equal(chipsRose(b, a, { custom: 1, gif: 1 }).ok, true);
  assert.equal(chipsRose(b, a, { custom: 2 }).ok, false);
  assert.equal(chipsRose(b, a, { emoji: 1 }).ok, false);
});

test('motion verdicts: tap/never stay still, auto never plays two large GIFs, mode must match', () => {
  const m = (o) => sec({ motion: o });
  assert.equal(motionVerdict(m({ mode: 'tap', playing: 0, resting: 3, max_playing_large: 0 }), 'tap').ok, true);
  assert.equal(motionVerdict(m({ mode: 'never', playing: 1 }), 'never').ok, false);
  assert.equal(motionVerdict(m({ mode: 'auto', playing: 2, max_playing_large: 1 }), 'auto').ok, true);
  assert.equal(motionVerdict(m({ mode: 'auto', playing: 2, max_playing_large: 2 }), 'auto').ok, false);
  assert.match(motionVerdict(m({ mode: 'auto' }), 'tap').reason, /mode is "auto"/);
  assert.equal(settledToRest(m({ playing: 0, resting: 2 })), true);
  assert.equal(settledToRest(m({ playing: 1, resting: 2 })), false);
  assert.equal(settledToRest(m({ playing: 0, resting: 0 })), false, 'never animated or never found');
});

test('GIF verdict: attached, still animated, within cap', () => {
  const g = (o) => sec({ last_gif: o });
  assert.equal(gifVerdict(g({ attached: true, animated: true, bytes: 5000 })).ok, true);
  assert.equal(gifVerdict(g({ attached: true, animated: false, bytes: 5000 })).reason, 'GIF lost its animation');
  assert.equal(gifVerdict(g({ attached: false })).ok, false);
  assert.equal(gifVerdict(g({ attached: true, animated: true, bytes: EMOJI_CAPS.gifPost + 1 })).ok, false);
  assert.equal(gifVerdict(g({ attached: true, animated: true, bytes: EMOJI_CAPS.gifReaction + 1 }), EMOJI_CAPS.gifReaction).ok, false);
});

test('a rejected add must report an error and change no set', () => {
  const s1 = sec({ circle_set: [{ name: 'a', ref: 'r1' }] });
  const s2 = sec({ circle_set: [{ name: 'a', ref: 'r1' }, { name: 'bad', ref: 'r9' }] });
  assert.equal(rejectedCleanly([s1], [s1], { error: 'too big' }).ok, true);
  assert.equal(rejectedCleanly([s1], [s1], {}).hasError, false);
  assert.equal(rejectedCleanly([s1], [s2], { error: 'too big' }).sameSets, false);
  assert.equal(rejectedCleanly([s1, s1], [s1], { error: 'x' }).ok, false);
});

test('relay pack served: manifest verified and image hash matches', () => {
  assert.equal(relayPackServed({ verified: true, entries: [{ name: 'p', image_ok: true }] }, 'p'), true);
  assert.equal(relayPackServed({ verified: true, entries: [{ name: 'p', image_ok: false }] }, 'p'), false);
  assert.equal(relayPackServed({ verified: false, entries: [{ name: 'p', image_ok: true }] }, 'p'), false);
  assert.equal(relayPackServed({ verified: true, entries: [] }, 'p'), false);
});

test('emoji token and name derivation match the core rule', () => {
  assert.equal(emojiToken('party', 'ABCDEF0123456789'), ':party#abcdef01:');
  assert.equal(emojiToken('party', 'zz12zzabzz'), null, 'fewer than 8 hex digits → no token');
  assert.equal(emojiToken('party', 'zz12zzab34cdzzef56'), ':party#12ab34cd:', 'non-hex characters are skipped, as in the core');
  assert.equal(emojiToken('Bad', 'abcdef0123'), null);
  assert.equal(emojiToken('a', '0123456789abcdef'), ':a#01234567:');
  assert.match(emojiName('E2E_123ABC', 's'), /^[a-z0-9_-]{1,32}$/);
  assert.equal(emojiName('E2E_123ABC', 's'), '2e123abcs', 'the last 8 alphanumerics of the run marker + a kind suffix');
  assert.ok(emojiName('E2E_123ABC_LONGER_THAN_EIGHT', 'a').length <= 32);
});

test('relay pack acceptance: fetched, verified, and every named image matched its ref', () => {
  const d = (p) => sec({ relay_packs: [p] });
  const good = d({ id: 'p1', verified: true, rev: 2, rejected: 0, entries: [{ name: 'a', ref: 'r', image_ok: true }, { name: 'b', ref: 's', image_ok: true }] });
  assert.equal(relayPackAccepted(good, 'p1', ['a', 'b']).ok, true);
  assert.match(relayPackAccepted(good, 'p1', ['a', 'zz']).reason, /zz/);
  assert.match(relayPackAccepted(good, 'other', ['a']).reason, /not fetched/);
  assert.match(relayPackAccepted(d({ id: 'p1', verified: false, entries: [] }), 'p1', []).reason, /not verified/);
  assert.equal(relayPackAccepted(d({ id: 'p1', verified: true, entries: [{ name: 'a', image_ok: false }] }), 'p1', ['a']).ok, false, 'a hash mismatch is not accepted');
  assert.equal(relayPackOf(sec({}), 'p1'), undefined);
});

test('tamper held: rejection counted, last good entries and rev kept', () => {
  const d = (rej, rev, names) => sec({ relay_packs: [{ id: 'p1', verified: true, rev, rejected: rej, entries: names.map((n) => ({ name: n, ref: `r${n}`, image_ok: true })) }] });
  assert.equal(tamperHeld(d(0, 3, ['a']), d(1, 3, ['a']), 'p1').ok, true);
  assert.match(tamperHeld(d(0, 3, ['a']), d(0, 3, ['a']), 'p1').reason, /not counted/);
  assert.match(tamperHeld(d(0, 3, ['a']), d(1, 3, ['a', 'evil']), 'p1').reason, /entries changed/);
  assert.match(tamperHeld(d(0, 3, ['a']), d(1, 4, ['a']), 'p1').reason, /rev moved/);
  assert.match(tamperHeld(sec({}), d(1, 3, ['a']), 'p1').reason, /missing/);
});

test('image refusal and entry removal', () => {
  const d = sec({ relay_packs: [{ id: 'p1', entries: [{ name: 'ok', image_ok: true }, { name: 'bad', image_ok: false }] }] });
  assert.equal(imageRefused(d, 'p1', 'ok'), false);
  assert.equal(imageRefused(d, 'p1', 'bad'), true);
  assert.equal(imageRefused(d, 'p1', 'absent'), true, 'not shown at all is also refused');
  assert.equal(entryGone(d, 'p1', 'ok'), false);
  assert.equal(entryGone(d, 'p1', 'nope'), true);
});

test('a pack listed by several relays is judged on the operator\'s relay only', () => {
  const row = (relay, rev, rejected, names) => ({ id: 'p1', relay, rev, rejected, verified: true, entries: names.map((n) => ({ name: n, ref: `r${n}`, image_ok: true })) });
  const before = sec({ relay_packs: [row('aa', 3, 0, ['a', 'b']), row('bb', 3, 0, ['a', 'b'])] });
  const after = sec({ relay_packs: [row('aa', 3, 0, ['a', 'b']), row('bb', 3, 1, ['a', 'b'])] });
  assert.equal(tamperHeld(before, after, 'p1', 'bb').ok, true, 'bb is the tampered relay');
  assert.equal(tamperHeld(before, after, 'p1', 'aa').ok, false, 'aa never saw a tampered manifest');
  assert.equal(relayPackOf(after, 'p1', 'BB').relay, 'bb', 'relay ids compare case-insensitively');
  assert.equal(relayPackAccepted(after, 'p1', ['a'], 'zz').reason, 'pack not fetched');
  const gone = sec({ relay_packs: [row('aa', 6, 0, ['a']), row('bb', 3, 0, ['a', 'b'])] });
  assert.equal(entryGone(gone, 'p1', 'b', 'aa'), true);
  assert.equal(entryGone(gone, 'p1', 'b', 'bb'), false, 'a stale copy on another relay is not the operator\'s');
});

test('an operator\'s pack must not appear on other relays', () => {
  assert.equal(packNotReplicated([['haven/media/x'], ['haven/mailbox/c/1']]).ok, true);
  const r = packNotReplicated([['haven/emoji/index', 'haven/media/x'], []]);
  assert.equal(r.ok, false);
  assert.deepEqual(r.leaked, ['haven/emoji/index']);
});
