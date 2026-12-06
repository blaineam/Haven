// The generated emoji catalog (Scripts/emoji/gen_emoji.py) is what every client's reaction picker
// is built from; these pin its shape so a bad regeneration can't ship an empty or tofu picker.
import test from 'node:test';
import assert from 'node:assert/strict';
import { EMOJI_DATA } from '../ui/emoji-data.js';

const all = EMOJI_DATA.flatMap(([, items]) => items);

test('emoji catalog: every Unicode group is present and the set is complete', () => {
  assert.equal(EMOJI_DATA.length, 9);
  assert.ok(all.length > 1800, `only ${all.length} emoji`);
  const flags = EMOJI_DATA.find(([g]) => g === 'Flags')[1];
  assert.ok(flags.length > 250, 'country flags must not fold into one entry');
});

test('emoji catalog: entries are [glyph, name, version, ...variants] and skin tones fold under the base', () => {
  const thumbs = all.find((e) => e[0] === '👍');
  assert.equal(thumbs[1], 'thumbs up');
  assert.ok(parseFloat(thumbs[2]) > 0);
  assert.equal(thumbs.length, 3 + 5, 'five skin-tone variants');
  assert.ok(!all.some((e) => /skin tone/.test(e[1])), 'no separate skin-tone entries');
  assert.equal(new Set(all.map((e) => e[0])).size, all.length, 'no duplicate glyphs');
});
