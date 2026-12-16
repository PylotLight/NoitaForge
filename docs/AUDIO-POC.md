# Audio POC Pass Notes (2026-12-11)

This is the ledger for one pass on the hard audio phase (queue item 1):
EVIS and parameter-sheet resolution, music beat sync, a trace corpus plan,
and exact field offsets read from fmodstudio.dll's chunk deserializers.
Branch `poc/audio` off main `1cd09f2`. The earlier POC scoped the whole
engine at 3 to 6+ months (poc/fmod-engine/FINDINGS.md); this pass attacks
the pieces that POC flagged as the wall, hardest first.

Tools landed in the tree:

- `poc/fmod-engine/chunks.py` - parsers for INST, EVIB, TLNB, PMLB, CTRO,
  BEFB, PMEF and PRMB. Every parser asserts exact byte consumption, and
  the `check` command validates all of them against all 25 banks: 4,626
  INST bodies, 76 EVIB, 1,029 TLNB, 2,201 PMLB, 2,201 CTRO, 701 BEFB/PMEF
  pairs and 157 PRMB, zero errors.
- `poc/fmod-engine/oracle.c` - ground truth dumper linked against the
  user's own FMOD 2.01.05 macOS dylibs (build/fmod_api, symlinked from the
  main tree, never committed). `info` mode dumps length, min/max distance,
  snapshot flag and parameter ranges for every event. `beats` mode plays
  one event through NOSOUND_NRT and prints timeline beat and marker
  callbacks with positions. Output goes to scratch files, never the repo.
- `runtime/fmod.c` - opt-in session tracing behind
  `NOITAFORGE_AUDIO_TRACE=<file>` (or `-` for stderr). One line per FMOD
  call and timeline callback: bank loads, event and bus lookups, instance
  lifecycle, parameter sets with values, 3D attributes, callback masks,
  beat and marker deliveries, description queries. Off entirely when unset.
  fmodtest passes 50/50 with and without it.

## Reading the deserializers (fmodstudio.dll, PE32, image base 0x10000000)

The roadmap playbook said to read the deserializers instead of hex-diffing,
and named MSVC RTTI as the separator. One correction first: the DLL has no
RTTI type-name strings at all (zero `.?A` strings), so RTTI does not
separate the readers. What does separate them is the pushed fourcc
immediate: each chunk reader pushes its fourcc (for example `push
0x42495645` for EVIB) into a shared expect-chunk helper. Searching the
disassembly for those immediates gives every reader directly. There are
two clusters of readers (around 0x10083950 and 0x10086700), same layouts.

Fourcc constants as little-endian u32 values (review #2 had PMLB right at
0x424C4D50 and the transposed 0x424D4C50 wrong; confirmed in the binary):
EVIB 0x42495645, EVIT 0x54495645, INST 0x54534E49, EVTB 0x42545645,
PMLB 0x424C4D50, PMLO 0x4F4C4D50, TLNB 0x424E4C54, BEFB 0x42464542,
BEFF 0x46464542.

Reader primitives (all confirmed by disassembly):

- 0x10097ce0 expect chunk: reads an 8-byte header, checks fourcc and the
  list flag, pushes a chunk frame used for end-of-chunk seeks.
- 0x10097f20 end chunk: seeks to chunk end.
- 0x10082550 read GUID: u32, u16, u16, then 8 bytes (16 total).
- 0x10082450 and wrapper 0x10081f00 read float: 4 raw bytes.
- 0x10089700 and 0x10081e50 read u32: 4 raw bytes.
- 0x10089690 read u16: 2 raw bytes. 0x100895f0 read bool: 1 byte.
- 0x10097e50 enter bound: reads a u16 element bound when the size argument
  is 0, else reuses the given bound. 0x10098030 leave bound: seeks to
  element start plus bound.
- 0x10088eb0 read string: varint length, then that many bytes.
- 0x10096xxx arrays share one encoding: varint word where count is word
  shifted right by 1 and bit 0 is a uniform-size flag. Uniform arrays read
  one u16 bound before element 0 and reuse it; non-uniform arrays read a
  fresh bound per element. Each element is seek-aligned to its bound.

One more correction worth recording: the reader object field at +0x24,
compared against thresholds like 0x35, 0x82 and 0x84 in the gated field
reads, is the bank format version from the FMT chunk (135 for Noita), not
the chunk size. Every gate passes at format 135, so every gated field is
present in Noita's banks. Field `additions` in older formats would read
fewer bytes; our parsers assert the 135 layout.

Reader entry points (first cluster): BEFB handler 0x10083950, EVIB reader
0x100841e0, INST reader 0x10084360, PMLB reader 0x10084930, TLNB reader
0x10086000, CTRO reader 0x10084080, nested INST parameter ref 0x10085460,
tagged-tail reader 0x100822b0, PMEF element reader 0x10093530.

## INST layout (exact, all instrument types)

From reader 0x10084360, in file order. Object offsets in the DLL differ;
these are file offsets, which is what a native parser needs.

- 0x00 GUID track GUID (zero in the 162-byte form, see EVIS below)
- 0x10 f32, 0x14 f32, 0x18 u32, 0x1c u32 flags (1 for snapshot instruments,
  0 otherwise in the census; older formats store a u8 bool here)
- 0x20 f32, 0x24 f32 (100.0 in every sampled instrument), 0x28 f32, 0x2c f32
- 0x30 u32 enum (DLL validates 0..2), 0x34 u32
- 0x38 GUID (zero in all 76 EVIS; used as track fallback in census, never hit)
- 0x48 f32 (1.0 in samples), 0x4c f32, 0x50 u32 (0x7fffffff in samples)
- 0x54 nested block: u16 bound (24), GUID, u32 enum (2 or 3 in census),
  u32 (0xffffffff always). The nested GUID repeats across instruments in a
  bank; it also occurs in LISTCTRS and once in an EVTB body. Unresolved.
- then u32, u32, f32, f32 (version gated, all present at fmt 135)
- then the tagged tail: u32 byte count, then entries of
  {u32 tag, payload}. Tag byte 0..3 and 48 mean no payload (4 bytes total),
  16 means one float (8), 32 means two floats (12), 17 means a GUID (20).
  Tag table at DLL VA 0x10082400. In observed 162-byte INSTs the tail is
  exactly two entries: tag 17 with a parameter GUID, then tag 32 with a
  float range. That reads naturally as a trigger condition: play this
  instrument while parameter X is inside [min, max].

Sizes check out: 130-byte INST is 98 fixed + 32 nested + 4 tail count with
zero entries... precisely, fixed fields to 0x54, nested block 26, four
gated scalars 16, tail header 4, total 130 when the tail is empty. The
162-byte form adds a 32-byte tail (one GUID entry 20 + one range entry 12).

## EVIB layout (nested event and snapshot instruments)

From reader 0x100841e0:

- 0x00 GUID own instrument GUID
- 0x10 GUID target (event GUID or snapshot GUID)
- 0x20 f32 (100.0 in every case observed, likely pitch ratio)
- 0x24 array of {u32, GUID, f32} entries: parameter assignments for the
  nested instance. The u32 looks like a hash or index; in the census the
  GUID resolves to a parameter path and the float is the value (for
  example size=0.275, intensity=1.0 on the glass collision instruments).

EVIS census (all 76, `chunks.py evis`): only 76 EVIS instruments exist in
the whole game, which makes this a small bounded target.

- 16 instruments in the 130-byte form: INST track GUID is set and resolves
  through EVTB slot 0x20 to an owner event. Targets are named snapshots
  (music_duck, concentration, underwater, hills, drugged) or named events
  (collision/glass twice, music/intro/00track) with EVIB parameter entries.
- 60 instruments in the 162-byte form: track GUID is zero. The owner is a
  parameter sheet: the EVIB own GUID appears in the instrument list of a
  PMLB object in the same bank, and the PMLB parameter GUID names the
  driver (ambience layers under cave, vault, rainforest and friends;
  explosion and material layers under explosion/size, distance and
  intensity parameters). These are parameter-driven layers, not track
  instruments. Their INST tail carries the parameter GUID and range
  condition described above. Targets: 17 resolve to snapshots, 43 resolve
  to unnamed internal events (EVTB bodies with no strings.bank path; the
  target GUID occurs as an EVTB GUID in LISTEVTS plus a HASH entry).

The old events.py note that EVIS resolution was blocked on a 162-byte
polymorphic blob is now answered: the blob is the same INST layout plus a
tagged tail, and ownership for that form comes from PMLB, not from a track.

## TLNB layout and beat sync

From reader 0x10086000. A TLNB body (after its GUID at 0x00) is five
bounded arrays:

1. {GUID, u32, u32} (24-byte elements)
2. {GUID, u32, u32} (24-byte elements)
3. {u32, tagged entries} - always empty in Noita (0 of 1,029)
4. markers: {GUID, u32 position, string name, u32}
5. tempo segments: {GUID, u32 timesig upper, u32 timesig lower,
   u32 position, f32 tempo}

Positions in TLNB are in samples at 48 kHz. The oracle confirms the
semantics against real FMOD: for event:/music/coalmine/03 the tempo array
holds (4/4, sample 0, 110 BPM), (4/4, sample 240000, 110 BPM) and more.
Playing the event through the oracle fires beats every 545 ms at bar 1,
then at exactly 5000 ms (sample 240000) the start1 marker fires and the
beat count resets to bar 1 beat 1. Beat callback positions are in
milliseconds (545 ms steps at 110 BPM), marker positions likewise.

Marker array example (music.bank unnamed timeline): entries with names
start1, start2, start4, start3 at increasing sample positions, first entry
with empty name. Music markers in Noita are segment names (start1..4,
end_fast, end_fade) plus the empty marker at position 0.

Arrays 1 and 2 are still unidentified. Their GUIDs are drawn from the
track/bus GUID space, first u32 is a sample position (240000 repeats across
the three entries of coalmine/03), second u32 is large and not a sample
count within the event length. Prime suspects are timeline track segment
lists (start position plus something track-side), which would connect to
TRNB tracks in the sibling TRNS list. TRNB is partially read: reader
0x100863e0 opens with two GUIDs (the second is the track GUID that marker
and tempo entries reference; verified byte-for-byte against TLNB marker
entries), then two u32s that repeat in the 60-byte samples, then a
sub-reader, an enum pair, a float, a u32, five version-gated scalars and
a tagged tail like INST's, then a TRTL sub-chunk. Bodies are 60 or 92
bytes in the samples seen. Not yet parsed to exactness.
Beat generation for a native engine only needs arrays 4 and 5: tempo
segments reset bar/beat, markers fire by name at their positions. That
covers the oracle-observed behavior completely.

Distribution across 1,029 timelines: markers present in 233, tempo
segments in 111, array 1 in 457, array 2 in 517. Non-music timelines
mostly carry one entry in array 1 or 2 and nothing else.

## PMLB, CTRO, BEFB, PMEF

PMLB (reader 0x10084930): own GUID, parameter GUID (resolves to a
parameter:/ path), array of instrument GUIDs (16-byte elements, the EVIS
own GUIDs among others), trailing u32 (0 in samples). 38 bytes when the
array is empty, then +16 per instrument.

CTRO (reader 0x10084080): array of GUIDs only (16-byte elements). The
GUIDs occur in LISTGBSS, LISTCTRS and LISTCRVS, so they are control/bus
references attached to the parameter sheet. Not yet chased further.

BEFB (reader in 0x10083950): GUID, u32 effect type, u8 flag. Always 21
bytes in Noita. Effect type distribution: 27 in 606 of 701, 28 in 35,
20 in 21, others scattered. Type 27 is presumably the common case
(lowpass, given bus:/lowpass exists); not yet mapped to FMOD DSP types.

PMEF (element reader 0x10093530): u32 count, then typed entries
{u32 type; 0: f32, 1: u32, 2: u8 bool, 3: string}, then a trailing u8.
These are effect parameter values (the float entries hold things like
360.0 and 100.0 in the samples). Type 3 strings exist (1,221 entries);
not yet inspected for content.

PRMB (reader 0x10084bc0): parameter GUID, u32 flags (bits 0x04 and 0x10
observed), u32 type, name string, then six floats. The first three floats
are min, max and default and match the oracle parameter ranges on 156 of
157 parameters (the one exception is a duplicate-name Distance GUID in
explosion.bank at max 300, where the oracle reports 400/1000/1500 for the
other Distance GUIDs). The u32 type matches oracle type on every matched
parameter (0 game, 1 global). Floats four to six are unidentified; the
fourth is 0.0 in almost all cases, the fifth takes values like 110, 200
and 250 on Distance parameters, the sixth is the version-gated float at
the end. Bodies are 54 to 64 bytes, all 157 parse exact.

## Oracle findings (987 events)

- Nested-only events report length 0, as expected: event:/explosion
  len=0 min=100 max=650 params=3, event:/explosions/nuke len=0 min=100
  max=850. Their sound comes entirely through EVIS instruments.
- event:/ui/button_click len=594 ms, no params, min=max=0.
- event:/music/intro/00 len=65000, six params (start1..4, energy,
  energy_special), exactly the EVIB parameter list on its EVIS going to
  intro/00track.
- Parameter census: lowpass (785 events, 0..1), Distance (two distinct
  parameters both named Distance, max 400/1000/1500 by event, type 1
  flags 3), send1 (180), intensity (several ranges), start1..4 and energy
  (music, 0..1), speed (0..10), size (0..1 default 0.275 on glass;
  0..200 elsewhere).

## Trace corpus plan

The trace hook landed this pass. A corpus session is one trace file per
scenario, recorded against a scratch save, with the scenario named in the
file name. Corpus files live outside the repo (scratch dir), like the
extracted audio; only summaries and counts get committed.

Scenarios, in order:

1. Boot and menu: NEW GAME click sequence, idle in menu 10 s, quit.
   Expect: bank loads, UI event lookups, snapshot queries.
2. First biome wander: spawn, walk 60 s, jump, land, take damage if easy.
   Expect: footsteps, ambience layers by biome parameters, music start.
3. Combat: cast a few wands, explosion nearby. Expect explosion/size and
   distance parameter sets with live values.
4. Water: dive and surface. Expect underwater snapshot instrument and
   lowpass parameter movement.
5. Music transitions: stay alive 3 minutes across biome changes. Expect
   beat and marker callbacks with positions, tempo segment resets.

Run shape (from tools/check.sh precedent): build in the worktree, then
`NOITAFORGE_SAVE=<scratch>/Nolla_Games_Noita
NOITAFORGE_AUDIO_TRACE=<scratch>/trace-<scenario>.log
NOITAFORGE_AUDIO=fmod NOITAFORGE_CLICKS="20:639,352;27:445,250;75:quit"
build/noitaforge` with a timeout. Frontmost once at window birth falls
out of the launcher; no periodic activation. Before any run, check
`pgrep -fl noitaforge` and stand down if the Metal pass has a live game.

Extraction from each trace: the set of events actually instantiated, the
set of parameter names set with min/max observed, callback masks actually
registered, user property names queried, bus volumes by handle (bus paths
are not resolvable from the bridge table; correlating handles to bus
paths needs the strings.bank GUID side or a GetPath addition), and beat
positions for music events to diff against TLNB predictions.

## Live session result

Ran in the audio worktree's own build (engine built from this branch,
FMOD dylibs symlinked read-only from the main tree), scratch save under
the scratch dir, `NOITAFORGE_AUDIO=fmod`, trace on. Three runs of 85 to
110 seconds, all clean exits, native FMOD backend active. `pgrep` was
checked before each run; no other game instance was running.

Boot census (first run, 81,410 trace lines):

- sys_initialize: 512 channels, studio flags 0, core flags 0x20200.
  System callback registered with mask all-ones.
- Banks loaded with flags 0: Master Bank, Master Bank.strings, then
  music.bank. Eight getEvent calls (menu loading00 to loading06, then
  menu/main). menu/main queries: length 457482 ms, min distance 0,
  max distance 0. One instance created, 3D attributes set to origin,
  volume 1, callback mask all-ones, started once.
- Per-frame bus polling at about 60 fps for the whole session (5,074
  frames): seven buses fetched every frame (game_sfx, lowpass, ambient,
  ambience+reverb, ui, music, music_intro_etc), setPaused(0) on all of
  them, setVolume on four (1.0 and 0.8 alternating by bus), master
  channel group volume 1.0 every frame. A native engine must tolerate
  this call rate, or the bridge must cache bus handles. Worth deciding
  before the resolver lands.
- Menu music beats: 173 timeline beat callbacks, tempo 122, signature
  4/4, positions stepping 491 to 492 ms from 0, no markers and no nested
  beats in the menu segment. Other callbacks: created, starting,
  started once each, sound played 15 times, sound stopped 14 times
  (individual music layers starting and ending under the one instance).
- No parameter sets, user property queries, or listener attribute calls
  in the menu session. Those need in-game scenarios.

One limit hit: scripted clicks did not leave the menu in any of four
attempts (canonical gate coordinates, screenshot-adjusted coordinates,
repeated clicks, and 2x drawable-scale coordinates). Screenshots confirm
the menu renders correctly in a 1274x750 window and New Game sits at the
expected place; the scripted quit action works (all runs exited cleanly
on cue), so event injection runs, but mouse clicks are not transitioning
the menu here. That looks like a click-space or delivery issue in the SDL
bridge, outside audio scope. The in-game corpus scenarios (wander,
combat, water, music transitions) stay queued behind it. The boot and
menu corpus above is scenario 1 of the plan, captured and analyzed.

## Ranked next steps

1. Parse TRNB/TRNS and identify TLNB arrays 1 and 2. The GUIDs overlap, so
   this is likely one investigation: track segments on the timeline.
2. Parse CTRL/CURV (2,418 each) since PMLB/CTRO GUIDs land there;
   modulators are the missing half of parameter sheets. PRMB is done
   (see above) and diffed against the oracle.
3. Map BEFB effect type 27 (and neighbors) to FMOD DSP types, using PMEF
   float values plus bus names (lowpass, reverb buses) as evidence. The
   oracle cannot answer this (no DSP query in the bridge); the DLL effect
   constructors can.
4. Fix scripted click delivery (SDL bridge; clicks verified not to
   transition the menu in this environment, quit action works), then run
   the remaining trace corpus scenarios and publish the exercised subset:
   events, parameters, masks, user properties. That bounds the RE target
   for the native resolver, per the roadmap playbook.
5. Decide the bus polling question: the game fetches seven buses and sets
   volume/pause every frame. The native backend should either absorb that
   rate cheaply or the bridge should cache handles by path. Decide before
   the resolver lands, it shapes the bus object design.
6. Build the resolver prototype: INST+EVIB+PMLB graph walk producing, per
   event, the sample set plus parameter conditions, diffed against the
   oracle info dump (lengths 0 for nested-only events is the first check).
7. Beat engine: tempo segments plus markers from TLNB, generating
   bar/beat/position/tempo callbacks in milliseconds against a sample
   position clock. Verify against oracle beats captures for three music
   events with different tempos (90, 110, 120).

## Pass 2 (2026-12-11, poc/audio)

Tools landed: TRNB/TRTL, CTRL/CURV and EVTB parsers in
`poc/fmod-engine/chunks.py` (check now also validates 541 TRNB/TRTL,
2,418 CTRL, 2,418 CURV and 1,029 EVTB, zero errors on top of the pass-1
census); `poc/fmod-engine/resolver.py` (EVTB->PMLB->PRMB parameter
sheets + TLNB clip lengths, diffed against a fresh oracle dump that is
byte-identical to pass 1's); `poc/fmod-engine/beatengine.py` (verified
against six fresh oracle beat captures); and a getBus handle cache in
`runtime/fmod.c` (fmodtest 50/50 with and without trace). A public
FMOD bank-format spec was used only as a hypothesis source; every layout
below was re-verified against the 2.01.05 DLL readers and all 25 banks.
Its EVTB field order and CURV header claim do not match this DLL.

### 1. TRNB/TRNS and TLNB arrays 1-2

TRNB reader 0x100863e0 (expect TRAN, then TRNB): GUID own track, GUID
segment marker, u32, u32, tagged tail (sub-reader 0x10093950, which at
fmt >= 0x82 is the tagged reader 0x100822b0), enum<=2 plus u32
(0x100820e0), f32, gated u32 >= 0x7f (0x1008e3c0). Bodies are 60 bytes
(empty tail, 233) or 92 bytes (tail = tag 17 parameter GUID + tag 0x5020
float range, 308). The sibling TRTL chunk is 0 bytes in 541/541 tracks;
the reader only parses its sub-object when nonempty or fmt < 0x44, so
TRTL carries nothing in Noita. TRNS holds an LCNT (1 or 5) plus TRAN
lists: 233 of 1,029 timelines have tracks (156 with one, 77 with five).

Track shapes split cleanly in two: 230 open tracks have an empty tail,
gated u32 = 2 and both u32s equal to the segment end in samples
(coalmine/03's long track: 3,277,091 = 240,000 + 3,037,091); 308 gated
segment tracks (the start1..4 tracks) have both u32s 0, a parameter
condition tail (startN in [1.0, 1.0]) and gated u32 = 1. Enum is 0 and the float is
100.0 in all 541. The marker GUID matches the TLNB marker GUID for
segment-start markers exactly (538 entries: empty name x230, start1-4
x77 each); the remaining 265 markers (end_fast x234, end_fade x31) have
unique GUIDs matching nothing else. Beat element GUIDs are likewise
unique per entry (192/192 distinct).

TLNB arrays 1 and 2 are both instrument clip arrays
{GUID, u32 position samples, u32 length samples}: every GUID resolves
to an instrument definition - array 1 (548 entries): WAIB 117, MUIB 402,
EVIB 13, SPIB scatterer 16; array 2 (867): WAIB 605, MUIB 262; zero
overlap between the arrays, and every referenced instrument's
INST.track_guid equals the TLNB own GUID. Array 1 positions are 0 in
524/548, array 2 in 536/867. The semantic split between the two arrays
is not resolved by bank data alone (both occur on single-track
timelines); the resolver consumes both, which the length coverage
below validates. Playback-side consumers to read in pass 3:
fmod_playback_timeline.cpp references at 0x100c792d, 0x100c90ac,
0x100ccecb.

### 2. CTRL/CURV: the automation half of parameter sheets

CTRL reader 0x10083f90: GUID, GUID, GUID, u32 property index, 52 bytes
fixed (the third GUID is only stored at fmt < 0x5a; at fmt 135 field 1
equals field 3 in all 2,418 bodies). Field 2 is the target object:
1,889 distinct GUIDs spanning buses (508), WAIB/MUIB/EVIB instruments
(152/148/55), BEFB effects (30) and PMLB instruments (161). Property
index census: 0 x1,890, 4 x277, 1 x184, 1000 x20, 3 x16, 22 x13,
1011 x7, 1002/1001 x4, 1012 x1, and one anomaly value (604,729,004) in
2 music.bank bodies.

CURV reader (cluster at 0x1008fc26, array reader 0x1008b060): GUID,
owner GUID (equal to GUID in all bodies), bounded array of 16-byte
knots {raw word0, f32, f32, u32}; sizes 36 + 16*knots (k = 1..8, 15, 16;
uniform bound 16 in all 2,418). Word3 is 0 in 5,534 knots and 1 in 5.
Knot word0 is a union: on the 2,180 CTRO/PMLB-linked curves it is a
float parameter value inside the linked PRMB range (2,162 float-in,
18 both-in, 0 float-out against PRMB min/max); on the remaining 204
timeline curves it is a u32 sample position (e.g. ambience fade knots
at 5,952,000 and 6,336,000 samples targeting clip instruments).

The GUID sets are identical: CTRL field 1/3 == CURV GUID == 2,384
distinct values (2,418 bodies each with cross-bank duplicates). CTRO
lists 2,180 of them under their PMLB sheet, giving the full chain
PRMB parameter <- PMLB (CTRO curve GUIDs) <- CURV knots <- CTRL
(target GUID + property index). MODB modulators (956 MODU bodies,
50/90 bytes) are not parsed yet; that is the remaining piece.

EVTB also parsed this pass (reader 0x10089770, 1,029 exact): five GUIDs
(event, mostly-zero, timeline - all 1,029, correcting events.py's
"track" label for slot 0x20 - , GUID, GUID), scalars, then a GUID array
that is exactly the event's PMLB parameter-sheet list (2,201 entries;
ambience has 16, matching its oracle parameter count), {string,f32}
user properties (stealing_policy_custom, group, priority, ...),
{string,string} user properties (2 in the whole game), gated scalars,
a bus GUID array (PMLB-style GBSB GUIDs), a {u32,u32} pair array with
one pair per parameter sheet (consistent per parameter GUID, 48
distinct pairs; hash function unresolved), and an empty GUID array.

### 3. BEFB effect types are FMOD DSP types (2.01.05 identity)

The BEFB reader's jump table at DLL 0x10083d4c maps disk types 0..36
to runtime values identically (each case block loads its own index),
and the 2.01.05 header order in build/fmod_api/inc/fmod_dsp_effects.h
gives the names. Type 27 (606/701) is FMOD_DSP_TYPE_PAN - not lowpass.
Evidence beyond the jump table: PMEF entry counts match the header
parameter counts for every type present - PAN 22 (all 606 bodies:
int mode 1, 2D position/direction 0, extent 360, stereo mode int 1,
...), THREE_EQ 6 (35), LOWPASS_SIMPLE 1 (21 bodies, a lone cutoff
such as 1500.0), LOWPASS 2 (2 bodies on bus:/music with cutoff
22000.0 + gain 1.0), HIGHPASS_SIMPLE 1 (220.0), COMPRESSOR 7, SFXREVERB
13, MULTIBAND_EQ 20 (= 5 bands x 4), ECHO 4, CHORUS 3, FLANGE 3,
DISTORTION 1, LIMITER 4, LOUDNESS_METER 3. `chunks.dsp_type_name`
carries the table; `check` validates all 701 types are in range.

### 4. Bus polling decision: cache getBus, absorb the setters

Pass-1 menu trace recount (85.4 s, 5,074 frames at ~59 fps, 81,410
lines): getBus 35,518 (7/frame, 416/s, seven distinct paths),
bus_setPaused 20,296 (4/frame), bus_setVolume 20,296 (4/frame),
master_setVolume 5,074 (1/frame) - 81,184 bus calls, 99.7% of all
FMOD traffic, 16.0 bridge crossings per frame.

Decision: cache getBus in the bridge, absorb setters in the backend.
getBus is a pure path-to-object lookup with no side effects (wrap()
already dedupes handles by host pointer), so only successful results
are cached by (system, path) - implemented this pass, taking backend
GetBus calls from 35,518 to 7 per session. Setters stay pass-through
in the bridge: they are the conduit for snapshot- and
automation-applied values in stock FMOD semantics, and deduplicating
them in the bridge to save ~550 trivial calls/s is not worth the
semantic risk. The native backend obligation is that
Bus_SetVolume/SetPaused are plain field stores with an
unchanged-value early-out (no DSP rebuild, no curve re-evaluation) -
at 238+238 calls/s that is negligible against a 16.7 ms frame.

### 5. Resolver prototype coverage

`resolver.py check` against a fresh oracle dump (byte-identical to
pass 1's 987 entries): parameters exact 987/987 (100.00%), snapshot
(by path prefix) 987/987, length exact 979/987 (99.19%), all three
979/987. Parameters resolve EVTB param_sheets -> PMLB -> PRMB
(name/min/max/default/type, tolerance 1e-5 - this includes the
duplicate-name Distance parameters at max 400/1000/1500 and the
literal PRMB name "Distance (2)"). Length is trunc(max clip
pos+len * 1000 / 48000) over TLNB arrays 1+2, 0 when there are no
clips. The 8 length misses: five events with oracle length 1000 ms
and no clips/instruments on their timeline (fire_wood family,
music_reverb), music/wizardcave/00 (oracle 105480 ms, no clips;
gated-track instruments), music/temple/enter (150000 vs clip-derived
118050, one MUIT clip) and music/credits/00 (90666 vs 78688).
Min/max distance is not yet resolved: the oracle values (e.g.
wizard/damage/projectile 25/200, explosion 100/650) appear nowhere in
the EVTB or INST bodies; the likely source is the PAN chain on the
event's A4 bus, which needs the BUS chunk sub-parser (reader at
0x10083e71: bool, 0x100977a0 field, two GUID arrays via 0x1008c170,
sub-reader 0x10084760, gated u32s/arrays).

### 6. Beat engine

`beatengine.py` generates callbacks from TLNB tempo segments and
markers: segments sorted by sample position reset bar/beat to 1/1 at
the segment position (no beats before the first segment - credits/02
first beat at 3000 ms, credits/03 at 1500 ms), subsequent beats every
48000*60/tempo samples reported as truncated milliseconds, markers
fire only when named (empty-name markers never fired in any capture),
and at equal positions markers fire before the beat, in array order.
Exact against six fresh oracle captures, 60 callbacks total:
menu/loading00 90 BPM (12, incl. start1 marker + reset at 5000 ms),
coalmine/03 110 BPM (16, start1 at 5000 ms), potion_mimics/01 120 BPM
(15, start1+start2 both at 5000 ms before the reset beat), menu/main
122 BPM (9, matching the pass-1 live trace positions 491/492 ms steps
from the game itself), credits/02 (3) and credits/03 (5). Note the
oracle NRT clock advances at roughly half wall-clock speed; positions
are timeline milliseconds regardless.

## Ranked next steps for pass 3

1. Parse the BUS chunk and bus->effect chains (reader 0x10083e71
   cluster above). This closes resolver min/max distance (PAN
   3D_MIN/MAX_DISTANCE on the A4 bus) and gives the native mixer its
   effect-chain source; BEFB/PMEF are already mapped.
2. Parse MODB modulators (956 in LISTMODS; bodies 50/90 bytes with
   PRPS property lists). CTRL/CURV are done; modulators are the last
   unparsed segment of parameter sheets.
3. Resolve the TLNB array 1 vs array 2 split in the playback timeline
   code (fmod_playback_timeline.cpp sites above) and parse SPIB
   scatterer instruments (the 16 array-1 entries not in WAIB/MUIT/EVIT).
4. Close the 8 resolver length misses (playlist instrument length for
   temple/enter, gated-track length for wizardcave/00, the five
   1000 ms no-clip events).
5. Identify the EVTB {u32,u32} hash pairs (one per parameter sheet,
   consistent per parameter GUID) and the two anomalous CTRL property
   indices in music.bank.
6. Wire the beat engine and bus-setter discipline (plain stores,
   unchanged early-out) into the native backend design; the getBus
   cache already landed in the bridge.
7. Live trace corpus scenarios 2-5 remain blocked on the separate
   click-delivery lane (deferred per brief); the menu corpus and its
   bus counts above stand as scenario 1.

## Pass 3 (2026-12-11, poc/audio)

Tools landed: GBSB/MBSB/RBSB/IBSB, BUS, MODB, PROP, SPIB and PLST parsers
in `poc/fmod-engine/chunks.py` (check now also validates 3,528 *SB, 3,528
BUS, 1,431 PROP, 956 MODB, 16 SPIB and 837 PLST, zero errors on top of the
pass-1/2 census); MBUS-PAN min/max distance and TRNB track-end lengths in
`poc/fmod-engine/resolver.py` (oracle check: params, lengths, snapshots
and min/max all 987/987, 100.00%); a C beat-timeline engine in
`poc/fmod-engine/beatengine.c` (exact against all nine oracle captures);
and bus volume/pause state with unchanged-value early-out in the stub
backend (`runtime/fmod_stub.c`, fmodtest 50/50). The pass-2 `dist_probe2`
was rerun first and found hung: it read a u32 at BUS offset 20 as an
effect count, which is garbage for most buses, and looped over it (the
stale pass-2 instance was still burning a core). Both were killed; the
probe's slot hypothesis (EVTB slots 3/4 into GBUS) was also wrong - see
the MBUS chain below.

### 1. BUS parser and min/max distance closed (987/987)

GBUS handler cluster-1 at 0x10083de3: expect GBSB, GUID, nested bounded
block (0x10085460: bound, GUID, u32, u32), end; expect 'BUS ' at
0x10083e71: u8 flag (0x100895f0), u32 enum (0x100977a0 = direct u32 at
fmt>=0x3b; values 2 x1,949 and 3 x563 over GBUS+MBUS), GUID array a1
(0x1008c170), GUID array a2, bounded float pair (sub-reader 0x10084760:
u16 bound, two f32, seek start+bound), GUID array a3 (0x1008c950,
fmt>=0x6c; always empty in Noita, 0/2,512), two gated u32s
(0x1008e340 @0x42: first is 0x7fffffff in all 2,512, second is 2 in
2,491 and 0 in 21), two u32 arrays (0x1008abd0, elements read as single
u32s at 0x1008acb7; values only 2 and 3), gated u32 @0x6f (0xffffffff
in all 2,512). The float pair is dB-shaped: first float steps by 0.5
from -80 (x84) to +10 with 0.0 the mode of the 1,213 (0,0) pairs,
second float is 0.0 except 65 buses with -1.8. *SB bodies are 42 bytes
in all 3,528 across LISTGBSS (1,482), LISTMBSS (1,030), LISTIBSS
(1,008) and LISTRBSS (8); MBSB nested GUIDs are all zero (1,030/1,030).
BUS bodies parse byte-exact for all four bus sections.

Correction to pass 2: EVTB slot 4 is the event's MBUS header GUID
(MBSB), present for 1,029/1,029 events (1,009 distinct MBUS). EVTB
bus_guids are GBUS (group bus) GUIDs and are not on the min/max path.
The min/max rule: walk the slot-4 MBUS BUS arrays a1 -> a2 -> a3 and
take the last PAN effect (BEFB type 27), PMEF indices 12/13 =
FMOD_DSP_PAN_3D_MIN/MAX_DISTANCE (header order verified in
build/fmod_api/inc/fmod_dsp_effects.h); no PAN means oracle (0,0).
Evidence: 792 events have exactly one PAN, 172 have none (all oracle
(0,0)), and exactly two events have two PANs in a1 - materials/lava
(95/550 then 35/10000) and materials/magical (95/400 then 35/10000) -
and the oracle reports the second in both, hence last-wins. Result:
min/max exact 987/987 (100.00%) with 1e-5 relative tolerance (float32
PMEF values such as 6.400000095 vs the oracle's printed 6.4).

### 2. MODB modulators (956 byte-exact)

Reader 0x1008a4e0 (cluster 2; called from the MODU handler at
0x100877b0 with the 'MODB' fourcc): u16 bound, GUID g1, GUID g2, u32 ua,
u32 type, gated u32 uc (fmt>=0x55), seek to start+bound where the bound
covers the 44 fixed bytes after it, then a switch on type with jump
table at 0x1008a7d4 = [0x1008a61b, 0x1008a632, 0x1008a6bd, 0x1008a6d4]:
type 0 calls sub-reader 0x10086630 (10 floats + gated float via
0x1008e480 @0x74 = 44 bytes, body 90); type 1 reads one float (4 bytes,
body 50); type 2 calls 0x10086ee0 (5 floats + gated bool via 0x1008e620
@0x7d, 21 bytes, unobserved in Noita); type 3 reads u32, u32, 4 floats
(24 bytes, unobserved). Census: type 1 x829, type 0 x127, no other
types. g2 is the target object: an instrument GUID in 822 bodies, an
MBUS GUID in 116, unresolved in 18 (g1 resolves in none of the
instrument/bus/effect/PRMB/CTRL sets, consistent with it being the
MODB's own GUID by the first-field convention). ua takes small
property-style values {0:163, 1:697, 3:5, 5:15, 6:15, 7:15, 11:46} -
the same index space as CTRL property indices - and uc is 0 in 793
and 1 in 163 (counts match ua=0 exactly; correlation untested). The
MODU PRPS list is always empty (956/956, size 4); PROP bodies occur
only in bus PRPS lists. PROP (reader 0x100852d0): u32 key, u16, u16,
GUID, two GUID arrays (0x1008c050/0x1008c5f0); 1,431 bodies byte-exact
across the bus sections. Modulator *application* semantics (which
float set is AHDSR vs LFO etc.) were not read this pass; the playback
consumers are a pass-4 item.

### 3. TLNB a1/a2 split, SPIB and remaining sections

SPIB is parsed (reader 0x10085cb0): GUID, u32, u32, float pair
(0x10081f70), gated u32 @0x39, gated f32 @0x5e, enum pair (0x100820e0,
fmt>=0x85) = 48 bytes, 16/16 exact (the fmt<0x68 branch reads two
legacy floats into stack slots and is skipped at fmt 135). PLST is
parsed (reader 0x10084fa0): u32 (validated <=4), u32 (<=2), bounded
array of {GUID, f32} 20-byte items; 837/837 exact (821 MUIT + 16 SPIT).
All 16 scatterers sit in TLNB a1, never a2.

The three pass-2 sites resolve to log-string pushes (filename
0x100f3bf8) inside playback-timeline functions: 0x100c792d (line
0x224), 0x100c90ac (line 0xbb3) inside the function at ~0x100c8fb7
which iterates the playback object's list at [obj+0xc0]+0x20, and
0x100ccecb (line 0x3c7) in the schedule helper at 0x100cce80, which
looks an instrument up by GUID (0x100b5d10) in that [obj+0xc0] list and
computes its start from the definition. Reading the full bodies of
those three functions to pin a1-vs-a2 was not completed; the split
stays unresolved. Data patterns (per distinct timeline GUID: 543 a1
and 856 a2 entries here vs pass 2's per-bank-body 548/867): a1 is
MUIT-heavy (401), holds all EVIT (12) and all SPIB (16, unresolved by
the resolver's instrument table), position 0 in 503/543, INST enum
always 0; a2 is WAIT-heavy (599), position 0 in 526/856, INST enum =
2 in 30, nested enum = 3 in 295 (vs 40 in a1). The 24 nonzero-position a1 entries are all MUIT movement loops
on musical positions, so position does not split the arrays either.
Both arrays are consumed by the resolver and that uniform treatment
is already validated by 987/987 lengths.

Section census for the remaining unparsed LIST sections: LISTCMDS,
LISTPRIS, LISTEFIS, LISTSLNS, LISTLWVS, LISTPEFX and LISTVCAS contain
no items in any of the 25 banks. LISTSEFX holds 238 SEFF items,
LISTSNAS 21 SNAP items, LISTSCFX 2 SCEF and LISTMPGS 124 MAP entries -
all unparsed, ranked for pass 4 (SEFF first by count).

### 4. Length misses closed (987/987)

Open TRNB tracks carry the segment end in samples in both u32s
(u_a == u_b, gated = 2, empty tail); parameter-gated tracks carry 0.
Event length is trunc(max(clip ends, track u_b ends) * 1000 / 48000).
That one rule closes all eight pass-2 misses: the five 1000 ms events
(fire_wood family, music_reverb) have a single open track ending at
48000 samples; wizardcave/00's open track ends at 5,063,040 =
105480 ms; temple/enter's at 7,200,000 = 150000 ms (its one MUIT clip
ends earlier at 118050 ms); credits/00's at 4,352,000 = 90666 ms (its
clips end at 78688 ms). Explosions (no clips, no tracks) stay 0.

### 5. Hash pairs and the CTRL anomaly

EVTB param_hash_pairs are consistent per parameter GUID (48 distinct
pairs over 2,177 sheets, zero params with two pairs), and EVIB's u32
parameter field is the same kind of ID (consistent per parameter GUID
over 11 distinct parameters, tested clean). Two different PRMB
parameters both named "size" (parameter:/size and
parameter:/explosion/size) carry different IDs, so the ID is per
parameter object, not per leaf name - consistent with a hash of the
full path or of the GUID. The full battery tested (crc32, fnv1/fnv1a
32 and 64 split halves, djb2 32/64, sdbm, jenkins, murmur3-32 seeds
0/42, murmur3-x64-128 halves, md5/sha1 word splits) over name, full
path, path without prefix, GUID bytes and GUID string found no match
for either the EVIB singles or the EVTB pairs, and a byte search of
fmodstudio.dll finds none of the standard hash constants or a CRC
table, so the function is FMOD-internal. Lookup entry points for a
pass-4 read: System::getParameterByName 0x10071d10 and
getParameterByID 0x10071b10, inner helpers 0x10069610 and 0x100d3940.
The native engine does not need synthesis to play banks (pairs are
read from EVTB); it needs it only for by-name runtime parameter sets.

The two anomalous CTRL property indices are explained: both bodies in
music.bank carry 604729004 = 0x240b6eac, which is exactly the EVIB
parameter hash for `energy` (parameter:/energy). Their targets are
instruments (in inst_by_guid), and their CURV knots are timeline
sample positions (first knots 182119 and 0, with positions up to
~2M samples), i.e. these CTRLs animate an instrument property over
timeline position and address it by parameter hash instead of the
small DSP-property index space (0/1/3/4/22/1000+) used elsewhere.

### 6. Beat engine C port and setter discipline

`poc/fmod-engine/beatengine.c` ports beatengine.py's semantics to C
(segments sorted by position reset bar/beat, beats every
48000*60/tempo samples as truncated ms, markers before beats, array
order preserved). Verified exact against all nine oracle captures
(84 callbacks: loading00, coalmine/03, potion_mimics/01, menu/main,
the three _long captures, credits/02, credits/03) via a text harness
feeding TLNB tempo/marker arrays on stdin. The stub backend
(`runtime/fmod_stub.c`) now stores bus volume/paused and master
channel-group volume as fields with unchanged-value early-out,
implementing pass 2 §4's obligation at the FmodApi boundary
(Studio_Bus_SetVolume/SetPaused hooks in runtime/fmod.h); fmodtest
passes 50/50 with the change. There is still no native playback
backend to wire these into - the C beat engine and the resolver are
the prototype pieces it will be built from.

## Ranked next steps for pass 4

1. Identify the parameter-hash function (entry points in §5 above).
   Needed for by-name parameter sets in the native backend; bank
   playback itself reads IDs from EVTB and does not block on it.
2. Read the three playback-timeline functions around the §3 sites to
   pin the TLNB a1/a2 semantic split, and parse the remaining
   populated sections: SEFF (238), SNAP (21), MAP (124), SCEF (2).
3. Read MODB modulator application in the playback code (type-0
   float sets especially) so CTRL/CURV/MODB evaluation can be
   specified for the native engine; parsers are byte-exact now.
4. Identify EVTB slot 3 (not an MBUS header, not a GBUS nested GUID,
   not an instrument/BEFB GUID or a strings path in the cross-tab
   run) - raw-occurrence search as pass 2 did for slot 4 is the
   cheap start.
5. Build the native-backend skeleton (FmodApi subset over the
   resolver graph + beatengine.c + setter discipline), then the
   live corpus when the click-delivery lane lands.

## Pass 4 (2026-12-11, poc/audio)

Tools landed: the SpookyHash parameter-ID synthesis in
`poc/fmod-engine/chunks.py` (`guid_to_param_id`, verified in
`resolver.py check` against every stored EVTB pair); SEFB, SNAB,
SCEF and MAP parsers in `chunks.py` (check census now also covers
SEFB 238, SNAB 21, SCEF 2, MAP 124 and 227 further PROP bodies in
SEFF/SNAP PRPS lists, zero errors throughout);
`poc/fmod-engine/gen_native_table.py` (resolver TSV table: 966
named events, 2,158 parameter rows, 191 tempo segments, 573 named
markers, 582 user properties); and the native backend skeleton
`runtime/fmod_native.c` behind `NOITAFORGE_AUDIO=native`, with
seven new bridge APIs (parameter descriptions and by-ID access)
in `runtime/fmod.h`/`runtime/fmod.c` and stub answers in
`runtime/fmod_stub.c`. fmodtest passes 50/50 with the skeleton
linked in (real-FMOD mode); a direct-host smoke harness against
the generated table passes 23/23, and its coalmine/03 callback
sequence is byte-identical to `beatengine.c` over the same
window (110 BPM, 545 ms steps, `start1` marker at 5000 ms firing
before the bar-1 reset beat).

### 1. Parameter hash identified: SpookyHash over the GUID, chunked 4/2/2/8

The pass-3 entry points do not hash anything. `getParameterByName`
(System, 0x10071d10) resolves the name to a parameter object through
0x1009c5c0/0x1009d1a0 (registry acquire) and then 0x10069610, which
only *looks up* in a precomputed list: if the name carries the
`parameter:` prefix (10 bytes at DLL 0x100f12e8, compared by
0x10005310) it resolves path-to-GUID through 0x10044560 (the loaded
banks' strings registry, via 0x10081710) and compares the 16-byte
GUID at parameter-object+0xc; otherwise it strcmp's the bare name
against the string at parameter-object+0x44. The EventDescription
variant (helper 0x10069420, called from
getParameterDescriptionByName at 0x100723e0) is the same shape,
except its by-GUID branch converts GUID to ID pair by calling
0x100b7c40 and matching against the event's EVTB pair array at
event-object+0x7c (the array the EVTB reader fills via 0x1008b450
into obj+0x7c, aligned by index with the parameter-sheet GUID
array at obj+0x70). `getParameterDescriptionByIndex` (0x10072210)
walks the sheet array at obj+0x70 (16-byte GUID elements, count at
obj+0x74) and builds the description through 0x10072c10. The PRMB
reader (0x10084bc0) contains no ID computation at all: GUID at
obj+0xc, name string at obj+0x44, type at obj+0x24, floats at
obj+0x2c..0x40. Synthesis lives only in 0x100b7c40.

0x100b7c40 (`guid_to_param_id` in chunks.py) hashes the GUID in
four chunks - Data1 (4 bytes), Data2 (2), Data3 (2), Data4 (8) -
carrying (data1, data2) as state into the 32-bit SpookyHash short
path at 0x10001040. Transliterated from the disassembly: in
registers, edi = s1+len+0xdeadbeef+s2, esi = ecx =
s1+len+0xdeadbeef, and the saved word W = esi; the len<=12 tail
switch (jump tables at DLL 0x10001474
aligned / 0x100014a8 2-aligned in .text, verified byte-by-byte
against the DLL file) adds little-endian partial words (full word
for len 4/8, masked words for 3/7/11, u16 for 2/6/10, u8 for 1/5/9)
into esi/ecx/edi, stores W = esi, then the avalanche at
0x1000141f (xor/rol14/sub, xor rol11/sub, xor ror7/sub, xor
rol16/sub, xor rol4/sub, xor rol14/sub, xor ror8/sub) writes
(*out1, *out2). The >12-byte block loop of 0x10001040 (12-byte
blocks, rotations 4/6/8/16/ror13) exists but the parameter-ID
caller never reaches it, so only the short path is implemented.
Result: computed ID equals the stored EVTB pair for all 48
distinct parameters and all 2,182 sheet instances over the 987
oracle events (resolver check, 100.00%), and equals the oracle's
own `GetParameterDescriptionByIndex` IDs (scratch probe over all
987 events). A fresh oracle probe also confirms the pair *is*
`FMOD_STUDIO_PARAMETER_ID` {data1, data2} verbatim, and that
System-level by-name lookup returns 74 (EVENT_NOTFOUND) for every
Noita parameter name tried (bare, `parameter:/...`): these are
game parameters resolved per event.

The EVIB-entry u32 (and the identical-shaped key in SNAP entries,
below) is a different per-GUID value: consistent per parameter
GUID over the 11 EVIB parameters, equal to neither pair half, and
matched by none of {spooky over name/path/GUID-bytes/GUID-string/
pair-bytes in any chunking tried, chunk-state prefixes of the
ID algorithm, md5/sha1/fnv/djb2/sdbm/jenkins/murmur from the
pass-3 battery}. Its runtime consumer is the nested-instance
parameter assignment (EVIB objects carry the entry array at
obj+0xcc, elements {u32, GUID, float}); since the GUID travels
with it and native playback never needs to synthesize it, this
stays unresolved-but-unneeded, with one caveat: the two
anomalous CTRLs (pass 3 section 5) address an instrument property
by this EVIB key for `energy`, so CTRL evaluation (pass 5) must
map key to parameter through the bank-stored EVIB entries, which
the table generator can emit if needed.

### 2. TLNB a1/a2 split, and SEFF/SNAP/MAP/SCEF parsed

The three pass-3 sites are all inside `fmod_playback_timeline.cpp`
(filename string at DLL 0x100f3bf8): function starts identified by
int3 boundaries are 0x100c78b0 (site 1, 0x100c792c - a stop/reset
that unlinks the intrusive list at this+0xc4 and clears playback
fields +0x20/+0xcc/+0xd0/+0xdc/+0xe0/+0xe4), 0x100c8a90 (site 2,
0x100c90ac - the per-instance timeline (re)build), and the
schedule helper 0x100cce80 (site 3, 0x100ccecb).
0x100cce80 schedules one instrument clip: it looks the instrument
up by GUID (at entry+0x18) in the map at this+0xc0 via 0x100b5d10,
allocates a 16-byte node {clip ptr, arg, start, 0} where start is
the caller position plus the instrument definition's +0x1c offset
(saturating to 0xffffffff), and stamps this+0xe4 (+0xcc cleared).
Its three callers are single-clip paths (seek/schedule-one-clip at
0x100c6c30 and 0x100cc740-ish, and the big update at 0x100c9760
which inserts queue entries of type 4), not the a1/a2 enumeration.

The enumeration is in 0x100c8a90 at 0x100c8d85ff: for the TLNB
object T (a1 vector at T+0x2c, a2 at T+0x38) and the holder object
at playback+0xc0 (mirror vectors at the same offsets), it calls
the ensure-loaded pass 0x100cb1a0(T+a1, holder+a1, flag=0) and
0x100cb1a0(T+a2, holder+a2, flag=1), then the reconcile pass
0x100cdab0(..., flag=0/1). 0x100cb1a0 (88 instructions) walks the
source array (24-byte stride, GUID compare over 16 bytes), skips
GUIDs already in the holder, errors 0x1c on an all-zero GUID, and
otherwise registers the clip through 0x10059780(holder's event
desc at this+0x100 `+0x2d0`/`+0x270`); that registrar clears the
runtime clip's scheduled-range fields ([esi+0x18/+0x1c] = 0) only
when flag=1 and the desc gate at +0xb8 is set. 0x100cdab0 then
reconciles each holder entry against the source by GUID: found
with flag=0 goes to handler 0x100cb680, found with flag=1 to
0x100cb2a0, missing to 0x100c6890 (stop and reschedule, flag
propagated). The two found-handlers differ in exactly the way
their names suggest from the data: 0x100cb680 (a1) builds both
old and new {GUID, pos, len} ranges, tests each against the
current playback window (range from 0x100c89e0) and (re)creates
the instance when either overlaps; 0x100cb2a0 (a2) first compares
new pos/len to old pos/len and no-ops when equal, then seeks or
reschedules the existing instance in place (vtable +0x24/+0x28
with a literal 1). At playback time both arrays feed the same
queues (types 4/5/0 observed in 0x100c9760/0x100c6c30/0x100cc740):
a1 entries are (re)created on overlap, a2 entries are rescheduled
in place and have their scheduled range cleared at registration.
That is the semantic split the bank data could not show; the
uniform treatment in the resolver remains correct for lengths
and ordering, which the 987/987 oracle agreement already proved.

New section parsers, all byte-exact (readers are the cluster-2
twins at 0x100885c0 SEFF, 0x10088850 SNAP, 0x100886b0 SCEF,
0x10084610 MAP; primitive twins 0x10082e90 readGUID,
0x10081f30 readF32):
- SEFB (37 bytes, 238): GUID, GUID, f32, gated bool (0x1008e620
  @0x3d). The float is 0.0/-20.0/-17.0-shaped (dB send levels);
  g2 is shared across many bodies (a bus/effect GUID), g1 unique.
  Enclosing LIST/SEFF also carries LIST/PRPS (reader 0x10088170:
  expect LIST/PRPS, LCNT count, PROP loop).
- SNAB (61 + 28n bytes, 21): GUID, u32, bounded array (reader
  0x1008d4b0) of {u32 key, GUID, u32, f32} 28-byte entries, bool
  byte (0x10089660), u32, gated f32 (0x1008e480 @0x33). Entry
  GUIDs are SEFB GUIDs; entry u32s are 0/1000/1001/1002/1003-style
  property indices and the floats are send levels (0/-80/100/-50).
  The entry key repeats per GUID (147 entries) and matched no
  spooky variant tried - same unresolved family as the EVIB u32.
- SCEF (39 bytes, 2): GUID, bool byte, GUID array (0x1008e0d0),
  GUID array (0x1008e270, fmt>=0x53); arrays hold 1 and 0 GUIDs.
- MAP (20 + 8n bytes, 124): GUID, bounded array of {f32, f32}
  knots (e.g. (-1,-24)-(1,24): a parameter mapping curve).

### 3. MODB application: census spec; evaluation not pinned

The MODB reader object (holder [edi], inner object) stores g1 at
inner+0xc, g2 (target) at inner+0x24, ua at inner+0x34 (0x10081e20),
type at inner+0x3c (0x10081ed0), uc at inner+0x38, type-1 float at
inner+0x50, type-0 floats through sub-reader 0x10086630. The
playback_modulator.cpp anchors found are only its destructor
helpers (0x10011560/0x10011590: vtable +0x14 free, logged against
fmod_playback_modulator.h line 0x9a); the evaluation entry points
(virtuals on the modulator objects) were not pinned in this pass,
so CTRL/CURV/MODB evaluation for the native engine is specified
from data, not yet from playback code:
- uc is exactly (ua == 0): counts match to the body (163 = 163
  over 956), cross-tab clean. ua is the CTRL property-index space
  (pass 3): type-1 bodies carry ua in {1:697, 11:46, 0:41, 7/6/5:
  15 each}, type-0 bodies ua=0 (122) or ua=3 (5).
- Type 1 (829 bodies, 1 float, targets are instruments
  MUIT/WAIT/EVIT in 821): the float is a rate-like value
  (0.208..100, mode 8.3333 = 100/12), consistent with a
  seek-speed/rate modulator applied to the instrument.
- Type 0 (127 bodies, targets are MBUS in 111): AHDSR-shaped
  float sets on bus volume - f0 = -80 (122) or 0, f9 = 0 always,
  gated = -80 (122) or 0, times clustering at 0/1000/2000/4000 ms
  (f3..f6), small negative curve-like values at f7/f8 in the
  5-body ua=3 subgroup (whose other floats are exactly
  [0,100,100,1000,1000,1000,1000,0,0,0] with gated 0). This is
  the ducking envelope family (snapshot:/music_duck et al.);
  f1/f2 = 0 with 100 in the ua=3 group reads as curve/amount
  fields, but the field-by-field mapping needs the evaluation
  code and stays a pass-5 item.
For the skeleton this lands as: parameters are plain stored
values (finalvalue == value); no MODB/CTRL/CURV evaluation yet.

### 4. EVTB slot 3 is the IBSB (instrument bus) GUID

Raw-occurrence search (the pass-2 slot-4 method): every nonzero
slot-3 GUID occurs exactly twice in the banks - once in its own
EVTB and once in LISTIBSS - and the slot-3 set equals the IBSB
own-GUID set exactly (998 = 998, symmetric difference 0). The
10 events with a zero slot 3 are all named snapshots
(snapshot:/snowcave, music_reverb, vault, teleport_nearby, cave,
underwater, concentration, music_duck, hills, drugged), which
carry no instrument bus. IBSB nested enums are 3 (934) / 2 (64),
nested GUID zero in 40. EVTB object offsets from the reader
(0x10089770): slot0 event +0xc, slot1 (mostly zero) +0x54,
slot2 timeline +0x24, slot3 IBSB +0x34, slot4 MBUS +0x44;
`parse_evtb`'s docstring now says so. (Pass 3 tested slot 3
against MBUS headers, GBUS nested GUIDs, instruments, BEFB and
strings paths - IBSB headers were only in the resolver as *SB
bodies, never indexed by own GUID.)

### 5. Native backend skeleton

`runtime/fmod_native.c` implements the full FmodApi table
(including the seven new parameter entries) over an object model
mirroring the stub, plus a process-wide resolver table loaded
from `NOITAFORGE_NATIVE_TABLE` (TSV emitted by
`gen_native_table.py`; strict lookup returns 74 for unknown
paths, permissive stub-like behaviour when the env var is unset
or unreadable). Playback: Start precomputes the beat/marker
sequence with beatengine.c semantics, System_Update advances
playing instances by wall-clock delta and fires due callbacks
(markers before beats at equal positions, STARTING/STARTED on
start, STOPPED at stop/end, DESTROYED on release), and
GetTimelinePosition reports truncated milliseconds. Parameters
are stored per instance, clamped to range, with the pass-2
setter discipline (unchanged-value early-out) on bus, channel
group, instance and parameter setters alike.
`runtime/fmod.c` gains `NOITAFORGE_AUDIO=native` selection and
guest wrappers for the new APIs (guest parameter-description
struct marshalled field-by-field into a 32-byte guest layout;
names interned). Build lists in `tools/check.sh` and
`tools/build_all.py` link the new file; `runtime/README.md`
gains a row. Verification: fmodtest 50/50 in real-FMOD mode with
the skeleton linked in; clang -Wall -Wextra -Werror clean in
both header modes; direct-host smoke harness 23/23 (length
68272 for coalmine/03, energy ID 06effbf2/afd9e0a2 by index,
name and ID, clamping, missing-parameter 74); beat sequence
byte-identical to beatengine.c for coalmine/03 over 5.6 s.
Known skeleton gaps, in pass-5 order below: silent (no sample
playback - FSB decoding is the player POC's job), global
parameters are per-instance copies, no CTRL/CURV/MODB evaluation
(finalvalue == value), no nested-beat callbacks, no seek.

## Ranked next steps for pass 5

1. Wire actual sample playback into the skeleton: FSB5 sample
   decode (the nfplay player POC) behind instrument clips, so
   started instances sound. Until then the live corpus stays
   gated on the click-delivery lane; do not chase it.
2. Pin MODB/CTRL/CURV evaluation in the playback code
   (modulator object virtuals; the type-0 AHDSR float map and
   the EVIB-key property addressing from sections 1/3), then
   implement automation in the skeleton (finalvalue, seek-speed
   smoothing for SetParameterByName with ignoreseekspeed=0).
3. Share global (type-1) parameter values across instances like
   stock FMOD, and add nested timeline beats for EVIS targets
   (NESTED_TIMELINE_BEAT struct at bridge +16).
4. Identify the EVIB/SNAP entry key hash (per-GUID u32 stored
   beside its GUID; battery exhausted in passes 3-4) or read
   its consumer in the nested-spawn code (EVIB array at
   obj+0xcc) to learn what it is compared against.
5. Load banks natively in C (FEV walk + strings STDT) so the
   table file is a cache, not a prerequisite; then the live
   trace corpus scenarios 2-5 when click delivery lands.

## Pass 5 (2026-12-11, poc/audio)

Tools landed: a C FSB5/Vorbis decoder (`runtime/fsb5.c`, vendored
public-domain `runtime/stb_vorbis.c`, harness
`poc/fmod-engine/fsb5test.c`); CLIP/NESTEDCLIP/NSEG emission and
oracle description flags + seek speeds in
`poc/fmod-engine/gen_native_table.py` (1334 clips, 12 nested
clips, 16 silent-by-data clips over all 25 banks); unnamed-event
resolution in `resolver.py` (`event_info_by_guid`, resolver
oracle check re-verified 987/987 after the refactor); and sample
playback in the native skeleton (producer-thread voices into
2-second rings, `fmod_native_render()` mixer, dlopen'd AUHAL
output behind `NOITAFORGE_NATIVE_AUDIO_OUT`) with directional
seek smoothing, automatic Distance, shared globals, nested
beats and SetTimelinePosition. `engine/build.swift`'s LAUNCHER
list gains fmod_native.c/fsb5.c/stb_vorbis.c (pass 4 missed
the Swift engine list; its link failed on
FMOD_NATIVE_SKELETON without it). fmodtest passes 50/50; the
direct-host smoke harness (scratch) passes 32/32 offline and
renders through the real AUHAL device when enabled; ASan clean,
TSan reports no data races (exit-time thread-leak notes for
unreaped voices only).

### 1. Sample playback: C FSB5 decode verified, voices audible

`runtime/fsb5.c` ports the Python POC (fsb5lib/oggmux/
vorbis_tables/decoders) to C: FEV walk + SNDH (the item-5 FEV
half), FSB5 sample headers/chunks (frequency, channels, loop,
Vorbis CRC), PCM16 decode, Vorbis setup harvest from the game's
own fmod.dll at run time (PE32 refs walk, CRC-verified; 161
setups, matching the Python count; nothing derived is
committed), in-memory Ogg rebuild (granulepos from each audio
packet's byte-0 blocksize flag: (prev+cur)/4 capped at the
metadata frame count; header flush preserved), stb_vorbis
decode. Verification against the Python/ffmpeg oracle in
scratch: button_click_soft (mono Vorbis) decodes to exactly
its 28540 metadata frames and matches the ffmpeg decode of the
Python-rebuilt Ogg to <=1 LSB int16 over the common frames
(ffmpeg pads 964 extra frames; stb stops at the metadata
count); a stereo music sample (01_c09_action_117) decodes to
exactly 3347692 frames and matches over the first 5 s to
<=2 LSB; PCM16 vault_amb_single_25 (154173) and
rainforest_amb_single_22 (175840) are frame-exact (<=1 LSB,
the harness WAV writer's 32767 scaling); ui.bank sweep 29/29
frame-exact. All 2164 samples in the game are 48 kHz mono or
stereo, PCM16 or Vorbis, with zero LOOP chunks (census).

Playback wiring: the generator resolves every TLNB clip to
(bank, fsb, sample) - WAIT through WAV counting, MUIT/SPIT
playlists to their highest-weight item (stock picks weighted
random per spawn; documented v1 approximation), EVIT flattened
recursively with EVIB assignments seeding inner INST-tail
gates (outer runtime conditions ride along as up to two CLIP
conds matched by parameter ID at Start against target values).
In the skeleton each started instance spawns a voice per
gated-in clip: a producer thread decodes into a 2 s ring,
`fmod_native_render()` mixes the clip window
[mix0+pos, mix0+pos+len) at instance volume x master volume.
Offline smoke: ui/button_click renders bit-exact against a
direct fsb5 decode (maxdiff 0, RMS 0.0236 including tail
silence), event:/ambience (PCM16) renders audibly (RMS 0.169
over 0.5 s). AUHAL output (dlopen'd AudioToolbox, 48 kHz
float32 stereo set on the device; this machine's device
reported 48000 Hz 2ch) rendered 323072 callback frames during
the ~7 s device smoke with no underrun handling triggered.
Live launcher run (native mode, scratch save, AUHAL on, ~25 s
menu idle): clean boot, menu/main beats at 491/492 ms steps
(122 BPM, matching the pass-1 fmod trace), per-frame bus
polling absorbed (3916 bus_setVolume lines in ~17 s), five
producer threads alive in `sample` (rings full, waiting),
clean SIGTERM exit. An earlier clicks-quit run exited cleanly
at once with a short trace; the no-clicks run above is the
evidence of record.
Known v1 gaps: per-event bus gains are not applied (instance
and master only; the named-bus chain resolution through
GBSB nested GUIDs did not close - nested GUIDs are not GBSB
owns and not strings entries), backward timeline seeks desync
the ring (forward seeks skip correctly), playlist choice is
deterministic, voices are created per Start with no cap, and
reaping happens on Studio_System_Update only.

### 2. MODB/CTRL/CURV evaluation virtuals pinned; oracle automation landed

Vtables (main starts in .rdata, 22 slots, pitch varies because
secondary MI vtables interleave): the four real modulator
classes at 0x100eeb08, 0x100eeb60, 0x100eebb8 (dtor helper
0x10011560), 0x100eec10, over base vtables at 0x100eea28 /
0x100eea60 (mostly the 0x100d6d90 stub). Each class object
carries four vptrs (offsets 0x00/0x0c/0x18/0x24, constructors
at 0x1000f58c / 0x1000f64c / 0x1000f6da / 0x1000f8b6). Slot 6 is
the per-type evaluation virtual: 0x10010a60 -> 0x10010c60 and
0x10010a70 -> 0x10010dc0 are AHDSR phase machines (phase fields
at +0x34 / +0x54, segment times and endpoint snapshots around
+0x60..+0x88, curve fraction fed to helper 0x100b7ae0), and
0x10010aa0 is an interpolation evaluator (mode at +0x64:
0 = linear lerp between +0x58/+0x5c by +0x60, 1 =
exponential via log/exp helpers 0x100d97d8 / 0x100d92a2). All
write the current value to +0x38 and, when a target is linked
at +0x3c, dispatch through 0x10013360. Slot 7 is the second
per-type virtual (0x10011c30 / 0x10011e80 / 0x10011cb0 /
0x10011cc0). The MODB type -> class mapping (factory switch)
and the CTRL property-index semantics (0/1/3/4/22/1000+) are
not yet read; type-0 AHDSR float-by-float mapping therefore
stays census-level from pass 4.

What landed in the skeleton is the automation FMOD applies to
*parameters*, measured directly against the oracle hardening
probes in scratch (NOSOUND_NRT, wall-paced): finalvalue seeks
toward value per update at PRMB float 4 units/s rising and
float 5 falling (speed: 20 up = 0.21333/update at the 512-sample
NRT quantum, 7.7 down = 0.08213; magical intensity 5 / 0.88
and lowpass 0 / 2 confirm directionality on three more params;
0 in a direction snaps). Automatic Distance (type 1) rejects
sets with error 31, reports value 0, and finalvalue is the
Euclidean listener distance clamped to [min, max], sought at
the same directional speeds (300 and 1000-clamp verified;
diagonal single-sample reads race in NRT, wall-paced reads
settle). One anomaly stands: fx/fx_underwater intensity
(PRMB 3 / 5) snapped instantly in every probe - noted, not
explained. Description flags are fixed: the oracle reports 0
for every type-0 parameter and 3 (READONLY|AUTOMATIC) for
every type-1 across all 987 events, so the generator now emits
those instead of raw PRMB flags (the skeleton previously
passed PRMB u_a through verbatim).

### 3. Globals, nested beats, seek

Globals: the pass-4 brief assumed type-1 params are global;
the oracle census says otherwise - NO Noita parameter carries
FMOD_STUDIO_PARAMETER_GLOBAL (all type-0 flags=0, type-1
flags=3 automatic), and System_GetParameterByID returns 74
for the lowpass ID. Per-instance storage was therefore already
correct for today's banks. Sharing keyed by parameter ID for
flags&4 parameters is nonetheless implemented (value and
finalvalue, seek-swept once per Update) and verified on a
synthetic table in scratch (10/10: cross-instance visibility,
shared seek, local independence).

Nested beats: oracle beats on music/intro/00 fire
NESTED_TIMELINE_BEAT with the *target event's EVTB slot-2
(timeline) GUID* as eventid (3c4b486b-ed69-4181 for the unnamed
target - not its slot-0 GUID), beat properties in the nested
event's timeline, at the clip offset; nested/beat ordering at
equal positions varies in the oracle (skeleton: markers, then
nested, then beats, deterministic). The generator emits the
slot-2 GUID plus NSEG tempo lines for unnamed targets (which
have no EVENT/SEG records); smoke verifies nested beats at
0/666 ms with GUID bytes 6b484b3c... matching the oracle.

Seek: FMOD_Studio_EventInstance_SetTimelinePosition exists in
the 2.01.05 header but the guest exe contains no
setTimelinePosition import (string count 0), so no live guest
path needs it today. It is implemented in stub, native (pos
reset, event cursor resync with events at the seek
point firing next update, voice windows shifted) and bridge
(registered handler, inert for this exe) for completeness.

### 4. EVIB/SNAP key hash: node layout pinned, consumer still open

The EVIB element reader 0x1008e660 allocates a 32-byte
intrusive-list node per entry: self-links at +0x00/+0x04, the
parameter GUID at +0x08, the float value at +0x18, and the u32
key at +0x1c (initialized to -1, then read from file), after
which it calls 0x100cdf00 - a generic hash-map insert (map head
at this+0x1c, key word compared at node+0x30), i.e. bank-load
registration, not the runtime consumer. The playback-side
consumer (nested spawn comparing the key against a computed or
stored per-parameter word) was not located this pass: the
+0xcc accesses in the playback-timeline cluster are a flags
byte on playback objects, a different struct. The pass-4 hash
battery (incl. full SpookyHash) is not repeated; synthesis
remains unnecessary for playback because the generator
resolves (key, GUID) pairs from the banks themselves (EVIB
seeding, section 1) and the two anomalous energy CTRLs remain
the only known key consumers.

### 5. Native C bank loading: FEV walk landed, parser port ranked first

`runtime/fsb5.c` already walks FEV/PROJ/SNDH in C (the item-5
container half). The metadata half - STDT strings, EVTB, TLNB,
PMLB/PRMB, BUS/BEFB/PMEF (min/max), TRNB track ends, and the
WAIT/MUIT/SPIT/EVIT/WAV clip resolution - is a direct port of
`chunks.py` + `resolver.py` + the generator's ClipResolver,
with reader entry points known from passes 1-4 (EVTB
0x10089770 cluster, TLNB 0x10086000, PMLB 0x10084930, PRMB
0x10084bc0). That port (with a byte-count check against the
TSV: 966 events, 2158 params, 191 segs, 573 markers, 1334
clips) is the largest single remaining increment and leads
pass 6. Until it lands the TSV stays a required cache when
NOITAFORGE_AUDIO=native strict mode is used; permissive mode
without a table is unchanged.

## Ranked next steps for pass 6

1. Port the bank parsers to C (item 5 above) behind
   NOITAFORGE_NATIVE_BANKS so the TSV becomes a cache: STDT +
   EVTB/TLNB/PMLB/PRMB + MBUS/BEFB min-max + TRNB lengths +
   clip resolution, verified record-for-record against the
   generated TSV and the 987/987 oracle check.
2. Finish the modulator pin (item 2): read the factory switch
   (constructors 0x1000f58c et al.) for MODB type -> class,
   then slot 7, then implement type-0 AHDSR and CTRL/CURV
   property evaluation in the skeleton (dispatcher 0x10013360
   semantics; property indices 0/1/3/4/22/1000+).
3. Per-event bus gains in the mixer: resolve event -> named
   bus through GBSB nested GUIDs / BUS a1 chains (slot-4 MBUS
   alone does not name the bus), then apply bus x instance x
   master in render.
4. Live corpus in native mode (boot/menu trace diff native vs
   fmod, then scenarios 2-5 when click delivery lands):
   exercised events/params/beats and any stub-shaped gaps the
   game actually hits, incl. the fx intensity seek anomaly.
5. Voice hardening: cap concurrent voices, reap on
   release-path too, backward-seek ring resync (re-decode from
   clip start), playlist weighted-random choice, SNR-clean
   underrun policy when the producer falls behind.
6. EVIB-key consumer (item 4): find the nested-spawn compare
   site for node+0x1c, or accept bank-stored pairs permanently
   and synthesize nothing.

## Pass 6 (2026-12-11, poc/audio)

Tools landed: the C bank parser `runtime/fmodbank.c` (+ harness
`poc/fmod-engine/banktest.c`) behind `NOITAFORGE_NATIVE_BANKS` so
the TSV is a cache; BUS records and playlist weight/group CLIP
fields in the table format (generator, C emitter and native
parser together); per-event bus gains and weighted playlist
picks in the mixer; voice hardening (cap, reap, backward-seek
resync); and the direct-host smoke harness
`poc/fmod-engine/nativetest.c` (27/27 in banks and table modes,
ASan/UBSan clean; fmodtest 50/50 in FMOD_REAL_HEADERS mode).

### 1. C bank-parser port: TSV verification record-for-record

`runtime/fmodbank.c` ports chunks.py + resolver.py + the
generator's ClipResolver: STDT strings (events.py's node/parent
walk), EVTB, TLNB (+TRNB track ends), PMLB (+CTRO), PRMB,
GBSB/MBSB/RBSB/IBSB + BUS, BEFB/PMEF (MBUS PAN min/max), INST
tail conditions, EVIB, WAIT/MUIT/SPIT playlists, PLST, WAV
counting, plus CTRL/CURV/MODB/PROP/SEFB/SNAB/SCEF/MAP/SPIB
parsed and stored for the evaluation follow-up. Every parser
asserts exact consumption at fmt 135; deduplication is
first-wins in sorted-basename order like the Python resolver.

Record targets (Python TSV regenerated this pass): 966 events,
2,158 params, 191 segs, 573 markers, 1,334 clips, 12 nested
clips, 2 nsegs, 580+2 user props, 16 unresolved (SPIB). Chunk
census vs `chunks.py check` over all 25 banks: identical ok
counts with zero errors (INST-wait 3,729 / muit 821 / evis 76,
EVIB 76, TLNB 1,029, PMLB 2201, CTRO 2201, BEFB 701, PMEF 701,
PRMB 157, TRNB 541, TRTL 541, CTRL 2418, CURV 2418, EVTB 1029,
*SB/BUS 3528, PROP 1658, MODB 956, SPIB 16, PLST 837, SEFB 238,
SNAB 21, SCEF 2, MAP 124). Parameter IDs: the C SpookyHash port
matches every stored EVTB pair over the distinct EVTB records
(2,177/2,177; the Python oracle check counts 2,182/2,182 over
the 987 oracle events - different denominators, both 100%).
Field-by-field TSV comparison (C emitter vs Python generator):
5,818 records and 52,674 fields, zero mismatches (floats
compared float32-exact after the %.9g formatting). With the
pass-6 format extension: 8,451 records, 75,311 fields, zero
mismatches. The resolver oracle check after the
resolver/generator changes stays 987/987 on all four axes.

Integration: `table_load` prefers a readable
NOITAFORGE_NATIVE_TABLE (the cache), else parses
NOITAFORGE_NATIVE_BANKS through fmodbank into a tmpfile stream
fed to the existing TSV parser, with a lazy retry from the
directory a LoadBankFile path names. Permissive mode without
either is unchanged.

### 2. MODB type-to-class factory and slot 7 pinned; evaluation scoped

The factory is the function at 0x100b9610: it switches on the
MODB inner object's type field (+0x3c) through the jump table
at 0x100b9818 = [0x100b96bf, 0x100b973e, 0x100b9702, 0x100b9777]
for types 0..3. Mapping (alloc size, constructor, main vtable,
slot 6, slot 7):

- type 0 -> 0x90, ctor 0x1000f570, vtable 0x100eeb08,
  slot6 0x10010a60 -> 0x10010c60 (AHDSR-A phase machine),
  slot7 0x10011c30 (clocked: elapsed time from the linked
  object's +8/+0xc/+0x10/+0x14 timestamp pair, divided by the
  rate at +0x20; on change, stores the delta at +0x6c against
  +0x68 and calls the slot-6 body with this-0xc)
- type 1 -> 0x68, ctor 0x1000f890, vtable 0x100eeb60,
  slot6 0x10010aa0 (interpolation: mode at +0x64 - 0 = linear
  lerp +0x58 -> +0x5c by fraction +0x60; 1 = exponential via
  log/exp helpers 0x100d97d8/0x100d92a2 scaled by the
  constants at 0x100eec7c/0x100eec94; writes +0x38 and
  dispatches through 0x10013360 when a target is linked at
  +0x3c and the value changed), slot7 0x10011e80 (no-op,
  returns 0)
- type 2 -> 0x74, ctor 0x1000f630, vtable 0x100eebb8,
  slot6 0x10010a70 -> 0x10010dc0 (AHDSR-B), slot7 0x10011cb0
  (thunk: this-0xc then directly the slot-6 body)
- type 3 -> 0x80, ctor 0x1000f6b0, vtable 0x100eec10,
  slot6 0x10010a80 (ua gate: returns helper 0x100112f0's
  result unless [+0x34] == 4, then 0), slot7 0x10011cc0
  (clocked variant with the same elapsed-time head as type 0)

Base ctor 0x1000f750 initialises +0x34 = 4 (idle), +0x38 = 0
(current value), +0x3c = 0 (no target); the type-1 ctor sets
the interp mode from [holder+0x30] == 6. Data-side this matches
the pass-4 census: type 0 (AHDSR) targets are MBUS/GBUS
(111 + 10 of 127) - the snapshot ducking family - and type 1
(interp) targets instruments (821 of 829) with the rate-like
float.

Evaluation is NOT implemented this pass. Three pins remain:
(a) how a MODB attaches to its owner - g1 is referenced by no
*SB/BUS/PMLB set and MODU PRPS lists are empty, so attachment
likely rides the factory's holder argument ([edi+4]), not a
bank GUID; (b) where MODB floats are copied into playback
fields (slot 5 at 0x100105e0 is a list-link helper, not it);
(c) dispatcher 0x10013360's property semantics (over 600 bytes:
target-desc property enum word at desc+0x38 with jump table
0x100139ac, CTRL property indices addressing desc+0x30).
The C parser stores CTRL/CURV/MODB/CTRO records, so the
follow-up is runtime-only. The fx_underwater intensity snap
anomaly from pass 5 is still noted, unexplained (no new oracle
evidence this pass).

### 3. Per-event bus gains: slot-3 IBSB chain resolves 956/956

The chain the pass-5 notes left open is EVTB slot 3 ->
IBSB *SB record -> nested GUID -> strings path. Coverage over
the 956 named event:/ paths is complete: bus:/game_sfx 788,
bus:/music 96, bus:/Ui 51, bus:/music_intro_etc 14,
bus:/ambient 4, bus:/ (master) 3. The ten snapshots have a
zero slot 3. The named RBUS buses (lowpass, ambience+reverb,
reverb, distant_reverb, music_reverb, UNASSIGNED 2/3/4) nest
directly under master and are send/reverb siblings, not event
ancestors. BUS records (956) carry the path in the table; the
mixer applies instance x master x bus (0 when the bus is
paused), resolving the bus object the guest fetched by path,
case-insensitively (bank strings carry bus:/Ui, the guest asks
for bus:/ui). Harness: quarter bus volume scales the click
render to 0.15-0.35x RMS, paused bus renders silence.

### 4. Voice hardening

- Cap: NOITAFORGE_NATIVE_MAX_VOICES (default 64) bounds live
  producer threads; restarting an instance kills and reaps its
  previous voices first, and release joins producers
  immediately instead of waiting for the next System_Update.
- Backward seek: voices restart their rings from the clip
  sample at the seek point (producer reopens the decoder and
  skips, counters rebased via src_base; producers idle at EOF
  instead of exiting so a later resync still lands). The
  callback cursor rewinds in both directions.
- Weighted playlists: one weighted-random pick per group per
  Start (661 playlist sites, ~2,969 items, all equal-weight
  per site in Noita; NOITAFORGE_NATIVE_PLAYLIST_SEED pins the
  RNG). Seeded harness tally over 60 starts of
  acidshooter/death: 22/8/30 across its three candidates.
- Two bugs the new harness caught on first run and this pass
  fixed: the playlist "decided" mark (2) read as chosen in the
  creation loop, voicing every candidate; and producer exit at
  EOF making backward-seek resync a no-op. Both verified by
  the tally and the seek-render comparison (maxdiff < 1e-3 vs
  the direct decode from frame 4800).

### 5. Live corpus: stood down (another lane running)

No live run this pass: `pgrep -fl noitaforge` showed another
lane's instances (the noitaforge-engine clickfix runs in the
main tree) for the whole window, and the brief's run rule is
no instance, scratch save, frontmost once. The click lane
still does not leave the menu on main-based builds, so
scenarios 2-5 stay blocked there as well. The pass-5 native
menu evidence (beats at 491/492 ms, bus polling absorbed)
stands; the native-vs-fmod menu diff in banks mode is the
first live item for pass 7. Offline equivalence is covered by
nativetest in both load modes. The launcher itself relinked
cleanly with fmodbank.c in the LAUNCHER lists (rebuilt engine
tool, `build/engine build`: 100,216 functions, link stage
passed), and fmodtest passes 50/50 against the real FMOD
headers with the new file linked in.

### 6. EVIB/SNAP key: bank-stored pairs accepted permanently

New data points: EVIB keys are 11 distinct u32s, consistent
per parameter GUID, equal to neither the sheet index nor
either parameter-ID half in the target event (23/23 entries
tested). SNAP entry keys cluster per SEFB GUID around a base
value XORed with a small property-derived delta - e.g. base
2373591830 for properties 1000..1012 with XOR deltas
0,1,2,3,4,5,6,7,24,25,26,27,28 - consistent with a per-(guid,
property) map key computed at load. The runtime consumer of
the EVIB node key (+0x1c, reader 0x1008e660; 0x100cdf00 is the
bank-load insert) is still not pinned.

Decision: accept bank-stored pairs permanently for playback.
The C parser preserves EVIB (key, GUID, value) triples
verbatim and the generator seeds clip gates by GUID; the
runtime never synthesizes or compares the key. The only known
key consumers are the two anomalous energy CTRLs, which any
future evaluation maps key->parameter through the bank-stored
EVIB entries. SNAP entries are parsed and count-validated but
not stored (no snapshot evaluation exists yet).

## Ranked next steps for pass 7

1. Finish the modulator pin: MODB attachment (factory holder
   argument), the MODB-float to playback-field copy site, and
   dispatcher 0x10013360 property semantics (desc+0x38 enum /
   desc+0x30 indices); then implement type-0 AHDSR bus
   ducking and CTRL/CURV property evaluation in the skeleton.
2. Live corpus: native-vs-fmod menu diff in banks mode (no
   TSV) once no other instance is running, then scenarios 2-5
   when the click-delivery lane lands.
3. Snapshot evaluation on top of (1): SNAP/SEFB sends
   (music_duck, underwater through the lowpass bus).
4. Re-probe the fx_underwater intensity seek anomaly against
   the oracle with the automation model in place.
5. EVIB-key consumer hunt only if (1) needs it; bank-stored
   triples suffice otherwise (pass-6 decision above).

## Pass 7 (2026-12-11, poc/audio)

Tools landed: MODB/PROP/CTRL/CURV/MAP/SEFB/SNAB/CTRO records plus
EVENTMBUS/STRGUID/BEFBUS lines and instrument GUIDs on CLIP lines
in both TSV emitters (record-for-record parity, below); AHDSR
type-0 envelope evaluation, CTRL/CURV volume controllers, and
snapshot sends/lowpass in `runtime/fmod_native.c` (nativetest
33/33 in banks and table modes, ASan clean; fmodtest 50/50 in
FMOD_REAL_HEADERS mode); the live native-vs-fmod menu diff in
banks mode; and oracle re-probes closing the fx_underwater seek
anomaly. Commits: 0f68e2b (parser emission), 65fcf32 (bus-guid
emission), 4c0f969 (runtime evaluation).

### 1. Modulator pin finished; AHDSR + CTRL/CURV implemented

Attachment (was open in pass 6): every owner item (MBUS/GBUS/
RBUS/IBUS, SEFF, SNAP, WAIT/MUIT/EVIT/SPIT) carries a LIST/PRPS
sub-list of PROP bodies {key, h1, h2, guid, a1, a2} (reader
0x100852d0). Bank census over all PROP bodies (2,967; the C and
Python parsers both walk instrument PRPS lists now - chunks.py's
check count rises from the pass-6 1,658 bus-only count to 2,967):
key is the property index (the MODB ua space), h1/h2 are the
property descriptor's combine enum and mode words (desc+0x38 /
desc+0x3a in the dispatcher), guid is the shared MAP GUID for
that property class (42 distinct MAPs; the volume family shares
knots (-42,-80)..(10,10)), a1 holds CTRL GUIDs, a2 holds MODB
g1 GUIDs. Raw-occurrence cross-check: every MODB g1 occurs
exactly twice per carrying bank - its MODB body and one PROP a2
entry - and every type-0 g2 is the PROP owner's own-table twin
(MBUS 111, GBUS 10, SNAB 5, WAIT 1; type 1: MUIT 642, WAIT 159,
EVIT 20, MBUS 5). Playback-side, the factory's holder argument
is the playback owner object whose definition carries that PROP
list; caller 0x10012a30 reconciles the owner's definition GUID
array (16-byte MODB g1 entries) into the property node's
modulator list, and caller 0x100b9ee2 creates modulators per
entry through the factory at 0x100b96b7 with the descriptor as
argument - attachment is by PROP list, never by a GUID stored
on the owner chunk itself.

Float-to-field copy: the definition getter 0x100b7510 maps
property indices 14-17 (uc==0) / 18-21 (uc==1) to def floats
+0x40/+0x44/+0x48/+0x4c (file floats f0/f1/f2/gated) and
23-26 to def+0x50/+0x54/+0x58/+0x5c (f3..f6, times); index 22
is invalid. The playback setter 0x10010690 writes 14-17
directly and 18-21 through MAP forward conversion
(0x100b73c0, by-y) into playback fields +0x54/+0x58/+0x5c/+0x60
(attack start / peak / sustain / release end) and 23-26 times
0.001 (ms to s) into +0x64/+0x68/+0x6c/+0x70 (attack / hold /
decay / release times). Curves f7/f8/f9 become exponential
curve objects {a, b} at def+0x6c/+0x74/+0x7c via 0x100b7820 +
0x100b6530 (a = 6.95219755*v for |v| >= 0.00578 else 0;
b = 1/(exp(a)-1)); evaluation 0x100b66e0 is
(exp(a*f)-1)/(exp(a)-1), identity at a == 0. Segment cascade
0x1000fca0: attack (curve 0) -> peak-hold for tB -> decay
(curve 1) to sustain -> sustain level; slot-6 body 0x10010c60
handles release (curve 2) from the value snapshot taken by
trigger 0x10011a50; trigger 0x10011620 arms attack from the
owner clock. The MODB reader's file order interleave is now
fully mapped: f0..f9 + gated land at def
+0x40,+0x44,+0x48,+0x50,+0x54,+0x58,+0x5c,+0x60,+0x64,+0x68,+0x4c.

Dispatcher 0x10013360 semantics (property node = desc at +0x18
{key +0x30, combine enum +0x38, mode word +0x3a}, owner at
+0x1c, MAP at +0x20, cached value +0x30, flags +0x3c): the
combine helper 0x100130d0 switches on the enum - 0 min
(init +FLT_MAX), 1 max (init -FLT_MAX), 2 add-relative
(delta minus MAP-forward(0)), 3 add, 4 multiply (init 1.0),
5 replace. Mode word 0 = absolute: modulator contributions
scale by MAP range/100 (100 default without a MAP) and combine
against the controller-combined base. Mode 1 = relative:
modulator and controller values pass through MAP inverse
(0x100b7460) first, then add to the base with the -80 dB floor
(constant 0x100eec9c drops contributions at/below -80 after
inverse mapping in the mode-1 branch). Controllers (node+0x2c
list) are evaluated first through the same combine helper
(two accumulators split by sign, dispatcher 0x100134e9);
modulators (node+0x24 list) second; the final value applies
through owner setter 0x10012630 (cached-value early-out) or
the bit-3 flag path 0x10013b50. In Noita's banks key 0
(volume) always carries combine 2 / mode 1, key 3 (snapshot
gain) combine 4 / mode 0, key 1 (rate) combine 2 / mode 0,
keys 4/11/22 combine 4 / mode 0 resp. 1.

CURV evaluation pinned at 0x100b61b0 (float-x) and 0x100b6360
(int-x): last knot with x_i <= input wins; before the first
knot and at/after the last, the end y holds; segment shaping
by the start knot's type word - 0 exponential through its
tangent (same 6.9522 curve pair computed at load), 1 sine/
smoothstep blend by tangent (5 bank knots), 2 cosine variant
(no bank knots; linear in the skeleton), 3 hold. Controller
input is the linked parameter's finalvalue when the curve GUID
appears in a PMLB sheet's CTRO list (2,898 CTRO entries), else
timeline position in samples (the two anomalous energy CTRLs
with property key 604729004 included - they ride the same
path; no EVIB-key synthesis was needed because the CTRO/PMLB
chain carries parameter GUIDs directly).

Implemented in the skeleton: per-event AHDSR state machines
(trigger at Start, release on Stop with ALLOWFADEOUT draining
voices until the release segment ends), applied as the
mode-1 relative dB gain for MBUS key-0 envelopes
(inverse-MAP of the envelope value, -80 dB floor) and as the
mode-0 multiply factor (value x MAP range/100) for SNAP
key-3 envelopes; bus (MBUS key-0) and clip (instrument key-0)
CTRL/CURV volume controllers, parameter-input ones evaluated
per Update from finalvalue, timeline-input ones per render
block at the voice's timeline position; key 1/4/22 and
DSP-parameter (1000+) controllers are parsed and resolved but
not applied (no pitch/rate DSP in the skeleton mixer).
Harness evidence: AHDSR attack on misc/sun/size_3_loop
(596 ms attack) renders 3.9e-05 RMS at Start vs 0.075 after
the attack; blindness/create lowpass param sweep through its
bus curve renders 0.0553 at lowpass=0 vs 8.1e-05 at
lowpass=1. Parser parity with the new records: 22,110 records,
zero mismatches (normalized multiset compare; the pass-6
positional comparer cannot handle the new float-bearing tail
kinds, so pass 7 compares normalized record multisets - field
count and float32-exact values, order-insensitive within the
sorted tail).

### 2. Live corpus: native-vs-fmod menu diff in banks mode

The click lane was running at pass start (deferred twice);
pgrep came up empty later in the pass, so both runs executed
back to back in the audio worktree (launcher rebuilt via
build/engine build, scratch saves copied from the click lane's
save6, NOITAFORGE_CLICKS="45:quit", 70 s timeout, clean exits):
fmod mode trace 43,093 lines, native banks-mode trace 42,979
lines (NOITAFORGE_NATIVE_BANKS, no TSV - the C parser populated
the table; AUHAL output on). Diff: timeline beats identical
92/92 with identical positions (491/492 ms steps at 122 BPM);
bus polling absorbed at the same rate (10740 vs 10716
setVolume/setPaused pairs, <0.3% drift from frame timing); the
only missing native lines are cb_type 0x1 (CREATED x1),
0x2000 (SOUND_PLAYED x10) and 0x4000 (SOUND_STOPPED x7) for
menu/main - the skeleton fires STARTING/STARTED/STOPPED/
DESTROYED and beats/markers but not per-clip sound callbacks.
Scenarios 2-5 still wait on click delivery leaving the menu.

### 3. Snapshot evaluation on top of (1)

EVTB slot 1 is the snapshot's SNAB GUID (all 10 snapshots;
slot 1 is zero elsewhere - pass 2's "mostly zero" resolved).
SNAB entries {key, guid, u, f} split by u: u==0 are bus sends
(direct strings-bus GUID or via SEFB target; f is the absolute
internal-dB property value, applied as db2lin(inverse-MAP(f))
x snapshot envelope - the concentration snapshot test below
verifies the -80 entries; the music_duck f=-50 direct entry
therefore lands at the -80 clamp, an interpretation boundary
worth an audio-domain oracle check someday, as Bus_GetVolume
does not report sends and the menu-NRT RMS probe was too
quiet to distinguish -50 from -80). u>=1000 entries are DSP
effect parameter sets on BEFB effects (u=1000+index): the
underwater snapshot's single entry sets LOWPASS_SIMPLE
(type 20, on the master bus:/ MBUS a2 chain) cutoff to
380 Hz, implemented as a per-voice one-pole lowpass in the
mixer while the snapshot is active (master-bus sends apply
to every voice). SNAP-owned AHDSR (key 3, combine 4/mode 0,
the cave/hills pair) becomes the snapshot gain envelope
multiplying its sends, fading in/out over its 1 s segments.
Active snapshots register at instance Start and unregister at
stop/release/end. Harness: snapshot:/concentration active
renders button_click at 3.1e-06 RMS vs 0.0306 baseline
(its bus:/Ui send is -80). Reverb/EQ/echo effect params
(u>=1000 on non-lowpass effects) are parsed and resolved to
their owning buses (BEFBUS, 639 records) but not applied -
the mixer has no effect chains yet.

### 4. fx_underwater intensity snap anomaly: closed

Re-probed against the oracle with warm-up updates first
(the pass-5 probes evidently read finalvalue across the
first-update clock catch-up, which completes short seeks in
one step). With warm-up, fx/fx_underwater intensity (PRMB
seek 3.0 up / 5.0 down, range 0..1) seeks at exactly
0.0320/update up and 0.05333/update down - i.e. 3.0 and
5.0 units/s at the 512-sample NRT quantum (512/48000 s),
matching PRMB f4/f5 and the control param (materials/
magical intensity, 5.0 up: 0.05333/update). The skeleton's
directional seek model was already correct for this param;
no anomaly remains.

### 5. EVIB-key consumer: not needed

Item (1) never needed the key: controllers resolve their
parameter through the CTRO -> PMLB -> PRMB GUID chain and
modulators through PROP GUID lists, both bank-stored. The
pass-6 decision stands (accept bank-stored EVIB triples
permanently); no consumer hunt was run.

## Ranked next steps for pass 8

1. Live scenarios 2-5 when click delivery lands (menu diff
   above bounds the native menu surface; in-game traces will
   exercise bus controllers, AHDSR releases, and snapshot
   sends under real parameter traffic).
2. Per-clip SOUND_PLAYED/SOUND_STOPPED and CREATED callbacks
   in the native backend (the only trace-visible menu gaps),
   with the bridge's sound-info parameter struct verified
   against the oracle first.
3. Pitch (key 4) and rate/seek-speed (key 1, MODB type 1
   interp) application in the mixer - needs voice resampling
   or timeline-rate control; the interp evaluator
   (0x10010aa0) is already read.
4. Effect-chain sends beyond lowpass (reverb/EQ params from
   snapshot entries, BEFBUS resolution landed): needs a
   per-bus DSP stage design in the mixer.
5. GBUS-owned AHDSR attachment for events whose IBSB nested
   GUID is a GBUS own GUID (10 bodies; currently resolved
   only for MBUS/SNAP/WAIT owners) and the music_duck -50
   send-level oracle check (audio-domain probe with a loud
   music event).

## Pass 8 (2026-12-11, poc/audio)

Step 0 merged `origin/main` (411d235: scripted-click parse fix,
engine crash/thunk/msvcr120 fixes, docs) as 6e10f8c. One conflict,
`tools/build_all.py`: union of the LAUNCHER lists (`crash.c` from
main plus `fmod_native`/`fmodbank`/`fsb5`/`stb_vorbis` from
poc/audio); `engine/build.swift` auto-merged the same union and
`tools/check.sh` took main's click-delivery gate assertion.
Click verification on a started-once scratch save (host-GL build,
canonical `20:639,352;27:445,250`): `[input] guest polled press`
for both clicks and the trace leaves the menu within seconds
(`ui/button_click`, `music/menu/loading04`, ambience, materials,
player events; 312k trace lines in 70 s vs 43k menu-only) - the
pass-1 click blockage is gone.

Commits this pass: f771b22 (callbacks), e50f6b6 (GBUS AHDSR),
98c7a5d (release sound-stopped), 9581a6c (duck send dB),
e69e287 (marker-param starts), 1c191dd (pitch/rate resampling),
c5af449 (snapshot DSP stage). nativetest 59/59 in banks and table
modes (ASan/UBSan clean), fmodtest 50/50 in FMOD_REAL_HEADERS
mode, parser parity 23,577 records / 0 mismatches, engine build
100,216 functions link clean.

### 1. Live scenarios 2-5 (native vs fmod)

Scripted sessions on fresh copies of a started-once scratch save,
same click scripts per pair, `pgrep -x noitaforge` checked before
every run (stood down twice for other lanes). Two environment
notes: the machine slept through one pair (monotonic/SDL clocks
pause during sleep while the wall timeout kept running -
`caffeinate -i` wrapped thereafter), and the owner's real mouse
appears in the `[input]` logs (motions, occasional presses) -
scripted pushes are logged separately and are unaffected.

Scenario 3 (cast clicks every 6 s in-game, 110 s): the cleanest
pair. FMOD: 49 events started-ok, 43 distinct started, 16 params,
52 beats, markers 2. Native: 55 / 49 / 17 / 52 / 0-at-the-time
(marker start landed later this pass, section 2 note). Native's
started set is a superset (only-native: miner death, glass_potion
destroy, jetpack, jump/land gravel, game_paused; only-FMOD: none);
the runs diverge stochastically (different seeds), so this is an
exercised-subset comparison, not a diff. Params exercised are
nearly identical (intensity, lowpass, heavy_intensity, speed,
hills/temple/desert/cave, altitude_normalized, rain(_pan),
sky_light, size, intensity2, liquid_amount; startN differs by
timing). Beats: 52 = 52 with 42 common (event, position) pairs -
the menu segment beat-for-beat identical, in-game divergence
after. Callbacks in the native cast trace: CREATED 320,
STARTING/STARTED 320/320, STOPPED 258, DESTROYED 258,
SOUND_PLAYED 353, SOUND_STOPPED 214 (FMOD: 236/233/233/208/211,
1789/1742, plus START_FAILED x3 native never emits). The native
sound-callback shortfall tracks the 64-voice cap (most concurrent
material/explosion voices never spawn) plus pos-vs-render clock
drift; callback *kinds* now match at every site exercised.

Scenario 2+5 (spawn idle, quit at 200 game-seconds): FMOD run
577k lines (144 s game span; sleep-interrupted, still valid game
time), native 469k lines clean. Exercised union is the published
corpus: 101 FMOD events-ok / 60 native (different in-game
trajectories - the FMOD run's player fell into post-spawn terrain
with new_biome/pickup/wand/jetpack/damage events the idle native
run never reached), 17/16 params with near-identical ranges
(intensity to 2.84, speed to 3.08, size to 40, energy to 0.38 in
the FMOD run's longer music segment), menu beats again the 42
common pairs. Neither run activated underwater (scenario 4 stays
unexercised: clicks alone cannot walk/dive - `sdl2.c` scripts
mouse only, no keyboard - so swimming is unreachable scripted;
fx_underwater as an instance and its intensity seeks are
exercised at spawn). Music transitions beyond the menu->mountain
segment (51 beats on mountain/enter in the FMOD idle run) were
not reached in either run; idle-in-first-biome bounds scenario 5
to that segment plus menu/loading beats.

### 2. CREATED / SOUND_PLAYED / SOUND_STOPPED (item 2 of the brief)

Bridge struct verified against the oracle first: a C probe
against real FMOD 2.01.05 (NOSOUND_NRT and NOSOUND) shows the
SOUND_PLAYED/SOUND_STOPPED parameters do not match the public
`FMOD_STUDIO_SOUND_INFO` layout at the base offset (vtable-like
garbage under SDK offsets, `cbsize` nonsense, name pointing into
code), and the guest demonstrably ignores the fields - it ran
live for many sessions receiving NULL from the bridge. The bridge
therefore passes a valid zeroed 156-byte guest-layout struct
(name = interned string, mode, zeroed exinfo, subsoundindex), and
marshals the native backend's fields field-by-field (`intern()`).

Native backend: CREATED fires at the first Update after a
callback is registered (oracle-probed order: create, setCallback,
update -> CREATED; live trace agrees). Per voice, SOUND_PLAYED
fires when the timeline position crosses the clip start
(between STARTING and STARTED for pos-0 clips, oracle order) with
the FSB sample name, CREATESAMPLE mode and subsoundindex = sample
index; SOUND_STOPPED fires at clip end, instance stop, AHDSR
release completion, restart, and - oracle-probed last pass item -
on Release mid-playback (per sounding clip, before DESTROYED, no
STOPPED). Flags mark before firing (reentrancy-safe). Clips
already past their window at a forward seek stay silent.
Harness: button_click lifecycle counts exact (created/played/
stopped/destroyed, stop- and release-mid-clip, mask filtering),
soundinfo `button_click_soft / 0x100 / 19`.

Marker gap from section 1 closed here too: oracle probe pinned
that a marker-named parameter at maximum *before* Start sets the
initial timeline position (post-start sets do not seek; 0.5 does
not). `ei_start` now applies it (cursor resync keeps the marker
itself firing, voice windows shift by the initial position).
Loading04 start2 in the harness: marker at 13400 ms, first beat
bar 4 beat 2 at 13666 ms - identical to the live FMOD trace.

### 3. Pitch (key 4) and rate/seek-speed (key 1) (item 3)

Bank census (TSV): key 1 has 858 PROP records (697 MODB type-1,
180 with CTRLs of which 157 param-linked, curves output [-1, 1]);
key 4 has 224 (all CTRL, 184 param-linked, curves [0, 1], identity
MAP). Voices now carry a fractional source position with linear
interpolation (rate 1 reproduces the pass-5 1:1 copy bit-exactly).
Factors follow the pass-7 dispatcher pin: pitch multiplies
controller values (combine 4, MAP scale 1 on the identity MAP);
rate adds controller deltas minus MAP-forward(0) plus MODB type-1
values scaled by MAP range/100 (2/100 on the rate MAP). Parameter
factors compute per Update into per-clip arrays; timeline-input
factors evaluate per render block like key-0 timeline gains.
Seeks adjust the fractional position (forward: by delta*rate;
backward: producer resync as before).

Proof: `animals/boss_centipede/open_mouth` (single clip, MODB
float 20.0 -> predicted rate 1.4) renders with correlation 1.000
against the direct decode interpolated at 1.4x source positions
vs -0.05 at 1.0x. Potion-drink timeline pitch sweep falls
(zero-crossings 366 -> 135 first-to-last audible window,
matching the stock WAV trajectory shape 1625 -> 530 Hz).

Honest limits: MODB type-1 applies its file float as the
steady-state interp output - the 0x10010aa0 ramp (fraction
advance) is not modelled, so rate settles instantly instead of
slewing. Pitch uses the multiply-raw dispatcher formula; the
exact pitch base was not oracle-isolated (no single-clip
param-linked pitch event exists - all small-event key-4 ctrls
are timeline sweeps), so a systematic base error would show as a
constant ratio on those layers. Seek positions under rate != 1
are first-order approximations.

### 4. Effect-chain sends beyond lowpass (item 4)

Census of snapshot u>=1000 entries: SFXREVERB on bus:/reverb and
bus:/distant_reverb returns (hills/snowcave/vault/cave second
bodies), ECHO/FLANGE/CHORUS (drugged), MULTIBAND_EQ (cave, on
game_sfx/music_reverb chains), LOWPASS type 3 (teleport_nearby,
850 Hz on bus:/music). Three fixes landed on the way: disk type
3 is LOWPASS (2-param PMEF census; the old filter accepted
nonexistent type 2 and skipped type 3), BEFBUS carries PMEF
values in both emitters, and BEFBUS prefers the owner's own
named bus path over the nested parent (reverb returns resolved
to bus:/reverb not bus:/; parity rechecked 23,577/0).

Implemented: snapshot DSP resolves to per-effect definitions
(BEFB base params overlaid with entry params) and a master stage
applies SFXREVERB (Schroeder combs/allpasses, decay from
DecayTime with a measured damping compensation), ECHO,
FLANGE/CHORUS modulated delays and (master-only) MULTIBAND_EQ
biquads to the summed mix, wet scaled by the snapshot envelope.
Named return buses add wet in parallel fed by the full mix.
Harness: teleport HF energy 5.12 -> 0.65, hills reverb tail
0 -> 3.2e-04 RMS, drugged echo tail 0 -> 0.016. ASan caught a
mod-delay/echo ring indexing overflow (frame vs float index),
fixed and re-verified clean.

Scoped honestly, not implemented: static bank bus chains beyond
snapshot overrides (PAN position/distance beyond min/max,
serial bus EQ/compression/limiters) need a per-bus summing stage
the per-voice mixer does not have; per-voice SEFB send routing
into returns (the stage feeds returns from the full mix);
MULTIBAND_EQ on non-master buses; reverb early/late/HF-shelf
params; snapshot DSP param *interpolation* between base and
snapshot values (values apply at snapshot envelope weight only).

### 5. GBUS AHDSR and the music_duck send (item 5)

GBUS pin (was: attachment unknown for the 10 type-0 bodies):
each GBUS-owned type-0 MODB's owner GBUS nests under exactly one
event's slot-4 MBUS (teleport/runestone/wall/bullet_disc loops,
verified by bank walk: IBSB-nested and BUS-array routes reach
none of them, slot-4 nesting reaches exactly one event each).
New GBUSNEST records (1,467 GBUS own -> nested guid) in both
emitters; the runtime resolves MBUS+GBUS PROP entries per event
through the nesting match. Harness: teleport_loop attacks from
1.9e-06 to 0.0217 RMS across its 300 ms GBUS attack. Side effect
recorded: blindness/create lowpass=0 RMS drops 0.055 -> 0.015
because its GBUS child carries a second key-0 controller
(distinct curve; bus-chain order application).

music_duck oracle check (WAV renders of coalmine/03, duck from
6 s): pre-duck windows identical (0.08707 both), post-duck ratio
0.00303 = -50.4 dB. Entry f is a direct dB level, not a
MAP-inverse input (which clamped -50 to the -80 floor at
db2lin = 1e-4). Fixed to direct dB (all bank send values lie in
[-80, 0]); harness ratio on mountain/enter 0.00405.

## Ranked next steps for pass 9

1. Live scenarios with the pass-8 backend (marker starts,
   pitch/rate, DSP stage landed offline): rerun the cast/idle
   pair native-vs-fmod and publish the diff - especially
   cb_sound counts under the voice cap and marker delivery on
   loading/music instances (expected to close the 2-vs-0 gap).
2. Per-voice send routing into return buses (SEFB sends from
   buses into reverb/echo returns) replacing the full-mix feed;
   then static bus chains (PAN 3D position/gain, serial EQ/
   compression on named buses) behind a per-bus summing stage.
3. MODB type-1 interp ramp (0x10010aa0 fraction advance) for
   rate seek-speed smoothing; oracle-isolate the pitch base
   with a param-linked pitch event render (ambience layers).
4. Voice-cap policy under load (cap 64 binds hard in combat;
   consider stealing / virtual voices with silent sound
   callbacks) and START_FAILED emission parity (FMOD x3 in the
   cast trace, native never).
5. Water scenario needs scripted keyboard (sdl2.c click-only
   today) - a bridge-lane item; until then scenario 4 stays
   unexercised beyond fx_underwater instance traffic.
6. Snapshot DSP param interpolation (base -> snapshot values
   over the snapshot envelope attack) and MULTIBAND_EQ on
   non-master buses once (2) lands a per-bus stage.


## Pass 9b (2026-12-11, poc/audio2)

Worktree `noitaforge-audio2` (branch poc/audio2 off 5bee2d0). The
sibling poc/audio lane was left untouched throughout.

### 1. Scripted keyboard injection (item 1: done, proven live)

`sdl2.c` `scripted_input` now speaks keys beside the unchanged click
grammar: `t:key:NAME` tap (down, up +100 ms), `t:keydown:NAME` /
`t:keyup:NAME` holds, `t:key:NAME:down|:up` suffix forms, all also in
NOITAFORGE_CLICKS. A new NOITAFORGE_KEYS source ("t:NAME[:down|:up]")
merges with clicks by time (clicks win ties). Names resolve via
SDL_GetScancodeFromName/GetKeyFromName plus LSHIFT/ENTER/ESC-style
aliases; events fill both scancode and sym (the game imports no
GetKeyboardState - PollEvent is its only keyboard path). Delayed
events (click press/release, tap keyup) now share one queue fired one
per PollEvent, due events first, as before. `[input]` logging gains
push/guest-polled keydown/keyup lines; click lines are unchanged.
sdltest covers keydown/keyup/tap timing and the click queue (ok, 0
failed; the harness drains polls because SDL_PollEvent can lag a
just-pushed event by one call).

Live proof (both backends, same script, scratch started-once save,
75 s): clicks at 20/27 leave the menu; keydown D held 40-52 s, W taps
at 52/56, A held 60-68 s. Guest-polled log shows every scripted key.
Trace timing (t0 = first trace line): zero step/jetpack creates
before 40 s in both backends; 27 (fmod) / 34 (native) step+jetpack
creates in the 40-60 s window; jetpack creates at 52.4/56.4 s,
0.4 s after the W taps; 25/27 more steps while A held. Distinct
getEvent-ok 59 fmod / 62 native, params near-identical (17/18,
startN timing aside). Movement is proven; the owner's real T keys
and mouse presses also appear in the logs (pass-8 caveat).

### 2. Scenarios 2-5 (item 2: proof pair only; paired runs not run)

The proof pair above is a wander+music segment in both backends
(menu -> mountain/enter music at 46.5 s fmod, steps in water
(step_water x8/x18) while walking). The dedicated paired
wander/combat/water/music runs were NOT executed: the sibling lane
held a live game at the first attempt (pgrep gate), and the pass was
cut short. Water beyond step_water (player/underwater create,
snapshot:/underwater) was not reached in either proof run; fx_underwater
traffic at spawn only, as in pass 8. Queued scripts (scratch
audio10/run9b.sh): menu clicks + D-walk through cast clicks every
6 s + W taps + S-descend dive attempt + A return, fmod/native pair.

### 3. MODB type-1 ramp (item 3: semantics pinned, implemented for key 1)

The "ramp" is not a time ramp. Type-1 slot 0 (trigger, 0x100119c0)
applies the def float through the slot-1 setter (0x100109b0 keys
12/13): uc=0 builds range [-f/2, +f/2], uc=1 builds
[MAPfwd(-f), MAPfwd(0)] (no MAP: [-f, 0]); the fraction is a uniform
draw in [0,1) from the owner xorshift128 at holder+0x2d0 scaled by
2^-31 (constant 0x100eec68); slot 6 (0x10010aa0, twin 0x10011460)
interpolates linearly (mode 0) or geometrically via logf/expf with
the pi/100 scaling cancelling (mode 1, ctor gate descriptor key==6;
slot 7 is a no-op, slot 1 a no-op). So each trigger picks one random
value in the range, held for the voice. Pass 8's steady-state file
float was wrong: e.g. centipede/open_mouth f=20 uc=0 gives rate
uniform in [0.8,1.2], not constant 1.4.

Implemented for the applied case (key 1 clip modulators):
ClipModb1Def gains uc; ei_start draws one output per clip modulator
(shared seeded PRNG - same uniform distribution as stock, different
sequence; NOITAFORGE_NATIVE_PLAYLIST_SEED pins it) and the Update
rate path consumes the draw. Harness evidence (nativetest banks):
12 open_mouth starts fit rates in [0.87,1.18], 11 distinct, mean
1.024 - the distribution landed. HONEST LIMIT: the correlation-fit
check itself fails (corr_ok 0/12, best corrs 0.22-0.84 vs pass 8's
single-render 1.0 at constant 1.4); the fitted-rate scan is kept as
the failing check rather than tuned. Likely window contamination or
render-alignment drift across repeated starts - unresolved.
Key-6 geometric mode is implemented in the draw helper but no
key-6 modulator is applied by the mixer today (keys 5/6/7 PAN-style
triplets, 15 banks bodies, f=100: stock logf of the negative uc=0
end is NaN there; guarded to linear). Type-0 AHDSR was already
modelled (pass 7); its slot-7 clocked advance was not re-read.

### Ranked next steps for pass 10

1. Paired scenario runs (wander/combat/water/music) with keyboard
   scripts above; publish exercised subset + trace diffs. Water
   dive (S-descend in the mines pool) is the open scenario.
2. MODB type-1 fit: why repeated-start renders correlate weakly
   (isolate one render's alignment; check for extra clips/voices
   in the window) before trusting the draw distribution beyond
   the rate scan.
3. PAN keys 5/6/7 (and with them mixer PAN application) if the
   key-6 geometric path is ever to be exercised against stock.
4. Voice-start trigger fidelity: stock draws per clip spawn;
   native draws per instance Start (approximation, documented).

## Pass 9c (2026-12-11, poc/audio2)

Worktree `noitaforge-audio2` (branch poc/audio2 off 93c6fba). Implements
the pass-9a §2 scoped plan (voice-cap stealing + START_FAILED parity),
harness-first, then the one live cast-scenario rerun of the pair.
Sibling lanes (poc/audio, poc/metal, main) untouched throughout.
Commits: adf4564 (stealing), 29d0818 (START_FAILED), this docs commit.

### 1. Voice-cap stealing (pass-9a plan item 2)

`voices_start` no longer skips gated-in clips at
NOITAFORGE_NATIVE_MAX_VOICES: at the cap the clip steals the oldest
live non-looping voice (the VOICES list is newest-first, so the last
match scanning from the head is the oldest). The victim is unlinked
from both lists and marked under VOICE_LOCK; its instance gets
SOUND_STOPPED (marked before firing, reentrancy-safe; only when
SOUND_PLAYED had fired - the file-wide convention), the producer is
joined and the voice freed outside the lock, and the new voice takes
the slot. Only looping voices are never stolen; if every live voice
loops the clip is skipped as before. The steal happens only after the
new voice's decoder is open, so a sample that fails to load never
steals. Cap, reap and weighted-playlist behavior unchanged; the reap
free path now shares the new `voice_destroy` helper. `voices_start`
returns the voiced count (the START_FAILED trigger below).

Not probed against stock: the steal is global, so a multi-clip event
that overflows the cap alone can steal its own earlier voices (ambience
voices up to 30 clips per Start; never at the default cap of 64 unless
35+ other voices are live).

### 2. START_FAILED (pass-9a plan item 3)

`FM_EVENT_CALLBACK_START_FAILED = 0x40` joins runtime/fmod.h (SDK value
verified against build/fmod_api/inc/fmod_studio_common.h). The native
backend fires it when a Start has clips but voices none - and it
REPLACES STARTING/STARTED. The brief's "(or no clips)" half and
"after the create/started checks" ordering are contradicted by the
evidence below, so the stock-verified exclusive semantics are
implemented instead (flagged per the brief):

- Live pair (section 4): FMOD CREATED 966 = STARTING 562 +
  START_FAILED 404 exactly; a failed instance's full stock sequence is
  CREATED, START_FAILED, release, DESTROYED - no STARTING/STARTED.
  The pass-8 trace splits the same way (236 = 233 + 3).
- Oracle probes against 2.01.05 (scratch probe_sf/scan_sf, NOSOUND_NRT,
  full mask): a scan of all 956 named events at default parameters
  fired START_FAILED nowhere; event:/explosion (no timeline clips)
  starts with SOUND_PLAYED/STARTED through its EVIS layers; snapshots
  start with plain STARTED. So stock fires on runtime condition
  failure, never for clip absence - the pass-8 cast trace's three
  START_FAILEDs and this pair's 404 were gated instruments (land 264,
  zombie/jump 74, generic/jump 64, liquid_droplet 2), not clip-less
  events.

The bank tables carry zero clip conditions today (clips_cond=0 in both
emitters; the runtime gating stock applies comes from data the native
tables do not carry), so the trigger stays dormant on real data until
conditions land. The bridge passes the type through generically (no
params); no bridge change needed.

### 3. Harness (verified before the live rerun)

nativetest grows three things: the cap=2 stealing case (three one-clip
button_click starts: oldest instance SOUND_STOPPED once, middle
untouched, newest plays, counts exact, releases do not double-fire);
the stock-parity negatives in the main suite (no START_FAILED for
clip-less event:/explosion or snapshot:/concentration starts, with
STARTING/STARTED still firing); and a new `gated` mode loading a
synthetic table (temp file) with one clip whose INST-tail condition
fails at the parameter default (START_FAILED alone, no voice) and one
that passes (normal path, voice, no START_FAILED) - the real banks
cannot exercise the trigger.

Results (NOITAFORGE_NATIVE_MAX_VOICES=2 as briefed): banks and table
modes 68 passed, 1 failed each - the failure is the pass-9b modb1
correlation check (corr_ok 0/12), failing identically at HEAD (59/1
baseline verified by building HEAD's sources); ASan/UBSan runs of both
modes and of gated report zero sanitizer diagnostics; gated 12/12.
fmodtest 50/50 in FMOD_REAL_HEADERS mode (build/fmod_api symlink
present from the main tree).

### 4. Live cast-scenario rerun (native vs fmod)

One pair, this worktree, rebuilt launcher (engine build, 100,216
functions). Script: canonical menu-escape clicks 20/27, cast clicks
every 6 s at 33-105, quit at 110, timeout 150, caffeinate -i, fresh
copy of the started-once save per run, pgrep -x gate clean before
each, frontmost once at window birth. Both exited 0: fmod 438,408
trace lines, native 289,249.

Counts (fmod / native): CREATED 966/750, STARTING 562/750, STARTED
562/750, instance STOPPED 540/640, DESTROYED 944/640, SOUND_PLAYED
2247/702, SOUND_STOPPED 2203/287, START_FAILED 404/0.

The pass-8 gap (353/214 vs 1789/1742) did NOT close to tracking: the
shortfall is no longer mainly the voice cap, and the composition is
now measured:

1. Cap pressure was ~zero: the whole native run shows exactly 2
   steal-stops (fingerprint: SOUND_STOPPED fired inside another
   instance's Start). Concurrency stayed under 64 in this trajectory,
   so stealing was dormant - pass 8's "most concurrent voices never
   spawn" attribution does not reproduce here.
2. FMOD's PLAYED is dominated by ONE air_whoosh instance: 1 start,
   1326 SOUND_PLAYED / 1316 SOUND_STOPPED over 83 s (~16/s sustained
   re-trigger churn; the game held lowpass=0 constant on it, no
   REAL_TO_VIRTUAL/VIRTUAL_TO_REAL/RESTARTED callbacks fired; the
   mechanism is unidentified - candidate: the TLNB a1 window-recreate
   path). That is 59% of FMOD's PLAYED and 60% of its STOPPED.
   Native voices each gated clip once per Start (25 PLAYEDs from 5
   starts). Not a voice-cap issue: a re-trigger model native lacks.
3. Native plays 441 sounds stock gates out at runtime (land 255,
   zombie/jump 93, generic/jump 93 PLAYEDs vs stock's 404
   START_FAILEDs on the same events): the native tables carry no
   runtime condition data, so every clip passes its gate.
4. Native's SOUND_STOPPED shortfall (287 vs 702 PLAYEDs): natural-end
   stops are lost when the mix-clock reap frees a voice before the
   pos clock crosses the clip window end. Demonstrated on a same-batch
   land pair: 0x1000c87 kept its SOUND_STOPPED at +429 ms (window
   414 ms, on time); 0x1000c37 lost it - voice reaped early, its
   instance STOPPED landed 100 ms late at +514 ms with the voice
   already gone. The reap is the only free-without-callback path.
   No >0.5 s stalls exist in the window (max frame gap 190 ms), so
   the dt-clamp explanation is out; the per-instance pos-rate skew
   (one instance ~19% slow, its neighbor on time) is unresolved.
   Pre-existing (pass 8's "pos-vs-render clock drift"); the harness
   cannot catch it because the mix clock is frozen without render
   calls. Pass-10 item.

Verdict on the brief's confirmation item: NOT confirmed - the counts
do not track FMOD's closely yet, and the honest finding is that the
remaining gap is dominated by (2) the unidentified single-instance
re-trigger churn, (3) the missing runtime condition data, and (4) the
clock-skew STOPPED losses, with the cap/steal policy no longer the
binding shortfall in this trajectory. The runs also diverge
stochastically as always (different seeds: 966 vs 750 created).

### Ranked next steps for pass 10 (updated)

1. Reproduce the natural-end STOPPED loss offline (section 4.4): a
   harness case that advances the mix clock (render calls) alongside
   the pos clock (Updates) until a voice is reaped before the pos
   crossing, then pin the skew source (per-instance pos-rate anomaly
   with no stall) and fix the reap/stopped-callback race.
2. Identify the air_whoosh single-instance re-trigger churn (section
   4.2) in fmod_playback_timeline (the a1 window-recreate path at
   0x100cb680 is the candidate) and model it natively; until then
   native cannot match stock's SOUND_PLAYED volume on sustained
   parameter-driven events.
3. Runtime condition data: the stock START_FAILED class (404 in this
   pair) is gated instruments whose conditions native tables do not
   carry (clips_cond=0). Trace where stock's gating reads from (INST
   tails are empty on these events' clips; TRNB gated tracks or
   parameter-sheet instruments are the suspects) and carry it, so
   native stops playing gated-out sounds and START_FAILED stops
   being dormant.
4. Paired scenario runs beyond the cast pair (wander/combat/water/
   music) per the pass-9b ranking; water dive still needs the
   keyboard script.
5. MODB type-1 fit and the PAN keys 5/6/7 per the pass-9b ranking
   (unchanged).

## Pass 10 (2026-12-11, poc/audio2)

The pass-9c §3 follow-up traced stock's gating: it is NOT clip
conditions. Census proof: zero tail-bearing instruments are TLNB
clips (all 238 tail-bearing INSTs - 141 MUIT, 63 EVIT, 34 WAIT -
are PMLB parameter-sheet instruments, a separate playback path
native does not model; timeline clips carry no INST-tail
conditions in Noita's banks, which is why clips_cond=0 is correct
data, not a generator drop). The live START_FAILED set (generic/
land, zombie/jump, generic/jump, liquid_droplet) gates on two
EVTB fields the tables never carried, oracle-pinned against stock
FMOD 2.01.05 (NOSOUND_NRT probes, scratch):

- EVTB f_c is a per-description start cooldown (minimum DSP-clock
  seconds between successful Starts). Discriminator: every probed
  limited event has f_c > 0, every unlimited one f_c = 0. Burst
  starts succeed once; generic/land (0.02) alternates success at
  exactly two Updates between starts; zombie/jump (1.4) needs 200
  spaced Updates; a failed attempt does not reset the timer; the
  timer survives stop+release of the holder.
- EVTB u50 + u_b are a concurrent-instance cap with stealing:
  u50 = max playing instances (INT_MAX = unlimited), u_b = 0
  fail-new (START_FAILED at cap), 1 unlimited in probes (2 of the
  7 events), 2 steal oldest, 3 steal quietest (volume x distance
  attenuation, oldest on ties). Victims get SOUND_STOPPED (if
  played) + STOPPED before the new STARTING. Cooldown is checked
  first (a cooldown-blocked start never steals).

Emission: EVENT lines gain trailing max_instances / steal_mode /
cooldown fields in both emitters (gen_native_table.py and
fmodbank.c; old 7-field tables still parse, defaulting to
unlimited). Parser parity re-verified: 23,577 records, zero
mismatches. Native: start_gate in ei_start enforces cooldown on
the accumulated Update clock (DSP_SEC) and the cap over the live
instance registry; blocked starts fire START_FAILED exclusively
and owe a CREATED at release (6ab0d95). Harness: gated mode grows
cooldown/cap-fail/steal-oldest cases (24/24); banks and table
modes hold the 68/1 baseline (the one failure is the pre-existing
pass-9b modb1 correlation check); ASan clean in gated and banks
modes; fmodtest 50/50.

Native is now the default backend (d1e64be): NOITAFORGE_AUDIO
unset selects the native skeleton in runtime/fmod.c,
NOITAFORGE_AUDIO=fmod is the opt-in FMOD fallback. The setup
window's audio switch lives in the main tree and was not touched
here (this branch's SetupApp.swift has no backend gate).

Live validation (one cast pair, rebuilt launcher, scratch saves,
pgrep gate, frontmost once, caffeinate; native run with
NOITAFORGE_AUDIO unset): both exited 0 and the native log shows
the default-backend line. Menu beats identical (491/492 ms steps
at 122 BPM, positions match). The SF set now gates natively:
generic/land START_FAILED 138 / STARTED 54, zombie/jump 21/6,
generic/jump 18/9 (the fmod run's trajectory had no jump bursts;
land there: 40/8) - burst gating on both sides,
counts trajectory-dependent as always. button_select: 1 start in
both traces (the pass-9a 15-vs-0 diff did not reproduce; treated
as that run's trajectory artifact). menu/main SOUND_PLAYED 2
native vs 5 fmod in this pair's menu segment (pass-1's 85 s menu:
15): diagnosed to the unresolved SPIB scatterer clip (pos-0,
16 scatterers game-wide, clip_unresolved=16) whose children
stock spawns over time; native plays the two pos-0 WAIT layers.
Pre-existing gaps unchanged: air_whoosh re-trigger churn
(fmod 1332 PLAYED from 1 instance here vs native 25 from 5),
natural-end SOUND_STOPPED losses (generic/jump 3/9), and the
PMLB parameter-sheet layer path (explosion-family layers by
size/intensity/distance conditions; native is silent there).

Live re-verification after the CREATED flush (6ab0d95, rebuilt
launcher, D-walk cast run, native default): generic/land
CREATED 378 = STARTING 63 + START_FAILED 315, PLAYED = STARTED
= 63 (no gated sound played; gate ratio matches stock's 83%),
failed-instance sequence start -> START_FAILED -> release ->
CREATED (flush) -> DESTROYED, menu beats identical, clean exit,
pgrep clean. Two earlier short cast-only runs produced no land
bursts at all (seed-dependent trajectories).

## Pass 11 (2026-12-11, poc/audio2, offline)

Deferred pass-9c items 2-3 (sheet layers, scatterers, air_whoosh
churn), oracle-pinned and harness-verified; live confirmation
pending (display held by another lane).

### 1. PMLB parameter-sheet layers (87d41f5)

Inventory: 91 events carry sheet instruments (230 total, all with
INST-tail conditions); ~70 of them have no timeline clips at all
(explosion family, collision/*, miner/goblin/shaman deaths,
materials flows) and were silent natively. Oracle probes pinned
the semantics: sheet layers evaluate continuously on the owner's
parameter finalvalues (mid-playback sets spawn/stop layers;
seek-swept values spawn in waves; a start with no layer in range
still fires STARTED, never START_FAILED). Loop retrigger: layers
whose flattened target timeline carries a TRNB track retrigger on
natural end while the condition holds (liquid_flow, ~4.8 s
period); trackless targets play once per entry (explosion).
Sheet-only parents STOP themselves when idle (no live voice, no
loop layer pending).

Emission: sheet-derived clips are CLIP lines with layer>0 (loop
flag from target tracks), snapshot-target layers are SHEETSNP
records - both emitters, parity 24,301 records (incl. scatterer
records below) / 0 mismatches. Runtime: sheet_update runs at
Start and after finalvalue seeking in every Update, spawning via
the shared voice_spawn_clip (pass-11 refactor of voices_start's
spawn block), resolving snapshot sends through hidden per-layer
instances with the target snapshot's AHDSR envelope. Timeline
START_FAILED now keys on ntimeline only. Sheet playlist/MODB
draws use an isolated PRNG stream (the shared stream's timeline
sequence is preserved byte-for-byte - found via a pitch-sweep
regression in banks mode, since fixed and re-verified).
Harness: gated 34->37/37 (activation transitions, loop vs
one-shot discrimination, snapshot send gate), banks/table 71/1
(the 1 is the pre-existing modb1 correlation check; new real-data
checks: explosion at size=150 renders RMS 0.182 from sheet layers
where a timeline-only backend is silent).

### 2. SPIB scatterers + air_whoosh churn (b2a9673)

All 16 scatterers carry exactly one MUIT child playlist; SPIB
fields read as: pair_a/pair_b = spawn interval seconds, gate5e =
spawn probability percent, u_a carried unenforced (air_whoosh
runs ~5 concurrent children at u_a=2, so it is not a hard cap -
unidentified; gate39 likewise unidentified). Oracle timing:
air_whoosh PLAYED gaps steady at 5-7 Updates (52-74 ms pair =
the live trace's 1326 PLAYED/83 s churn - the pass-9c §4.2
mystery was the scatterer, not the TLNB a1 window path);
menu/main gaps fit interval x probability-30% (gate5e=30).
Runtime: SCATDEF records + layer<0 candidate clips; spawns on
the DSP clock while the parent position is inside the clip
window, first child at Start. Harness: synth scatter case
37/37 gated; real air_whoosh plays 21 sounds over 240 paced
Updates in banks/table modes (was 5 starts / 25 PLAYED in the
pass-10 live pair vs stock's 1332 from one instance).

### Live results (release run, rebuilt launcher)

Menu idle pair (45 s): menu/main PLAYED fmod 10 vs native 9
(was 2 pre-scatterer); beats identical 92/92 positions.
Cast pair (110 s): air_whoosh PLAYED fmod 1334 (1 instance) vs
native 680 (6 instances, churn reproduced; natural-end
SOUND_STOPPED shortfall remains, pass-9c §4.4);
liquid_flow 39 vs 41 (loop cadence matches); explosion_small
native PLAYED 1 + STOPPED 1 (sheet-only auto-stop live);
menu/main cast-segment PLAYED 5 vs 5.
First cast-native run exposed ambience over-spawn (PLAYED 554
vs stock 29): the 12 ambience scatterers carry key22 PROP
controllers (CTRL/CURV from their biome parameter, curve
0 -> 0, ~1 -> 1) scaling spawn probability - at defaults all
12 are gated off. Implemented (4092e0f; SCATDEF carries the
SPIB guid, runtime resolves the key22 curve+driver in
mod_resolve, spawn probability = gate5e x clamp(curve(final))):
oracle ambience probes (defaults 13 PLAYED = timeline only;
temple=1 +4-6) and the harness gate check (default 13 vs
temple=1 15) pin the model; live cast re-run: ambience PLAYED
22 vs stock 29. Cave snapshot-sheet sends are not directly
observable in traces (guest never starts snapshots; sends
have no callback) - covered by the synth RMS gate instead.
No START_FAILED bursts occurred in the final cast trajectory
(seed-dependent; gating live-verified in pass 10).

Honest limits of the gate: steal-quietest gain is volume x a
linear min/max attenuation approximation (stock's PAN curve is
not modelled); the cap counts instances (voice-count probing was
inconclusive); restart-in-place skips the gate; u_b=1 is treated
as unlimited on two probed events; a clip-condition-failed start
still consumes the cooldown slot (accepted-start recording);
cooldown clock is Update-accumulated wall time, stock's is DSP
samples (equivalent live, not in headless harnesses without
Updates). Ranked next: PMLB sheet layers (audible explosion
family), scatterer spawning, air_whoosh churn mechanism.

## Pass 12 (2026-12-11, poc/audio3): owner silence bug - loop beds

Owner report on the merged native default: menu wind audible,
"100s of sounds/music not working", no errors, AUHAL running.
Root cause (WAV-proven): 991 of 2764 timeline clips are loop
beds whose TLNB window is longer than their sample (ambience
music beds: len 6960750 vs 233k-1.1M frame samples). The voice
producer idled forever at sample EOF, so every bed went silent
after its first pass; only scatterer one-shots and short SFX
survived - exactly the reported symptom (wind spawns audible,
everything continuous dead). Killed hypotheses with evidence:
bus/master volumes are sane in traces (music 0.8, master 1.0),
snapshot sends resolve sanely (cave/hills/vault have no sends),
IBSB bus resolution works (pass-6 gain test), MASTER_VOLUME
defaults 1.0. Harness never caught it because every RMS gate
rendered clips with len <= frames after a 400 ms producer-fill
sleep, and live verification was trace-only (callbacks fire
whether or not the ring has audio).

Fix (3521866): producer loop-fill - at EOF, voices whose clip
window exceeds the sample reopen the decoder and append the
next pass into the ring (monotonic write position), parking at
EOF only once the mix clock passes the window end.
Instrumentation (44554d5): NOITAFORGE_NATIVE_AUDIO_WAV dumps
the mixed output (float32 WAV, header patched per block) -
trace callbacks prove starts, this proves sound. Regression
coverage in nativetest: gated loop-fill second-pass RMS case
(37->39 checks), game-pattern master-volume gate (GetBus +
bus_setVolume + master channel group + IBSB-routed Start,
RMS asserted both directions). Live before/after (menu idle
65 s, native default, WAV measured): before, 32/64 s audible
with 15 s exact-zero stretches aligned to loop1 EOF + sparse
scatterer gaps; after, 64/64 s audible (RMS 0.009-0.027).
World cast (D-walk, 115 s): 114/115 s audible, world segment
RMS 0.17-0.36; 1275 PLAYED incl. sheet-layer collision family
(glass/rock/wood/gold/meat) voicing. One cast attempt stayed
in menu (click flakiness, seed-dependent) - repeated-escape
script used for the world run. Residual: natural-end
SOUND_STOPPED shortfall on scatterer churn (pass-9c §4.4,
unchanged); loop restart is a hard loop-point splice (no
crossfade), like stock's default.

## Pass 13 (2026-12-12, poc/audio3): audio bench + defect catalogue

Owner round-2 verdict (loop-fill build): "many sounds not
correct, bunch of reverb on other things". Response: stop
fixing from reports; build the measurement loop.

### Tier 1 bench (9383473, 712ab60; poc/fmod-engine/audiobench.c)

One driver, two links: `-DBENCH_NATIVE` (native skeleton,
offline render) and default (real FMOD dylibs, WAVWRITER_NRT
capture - no device, no window, background-safe). Enumerates
every event via per-bank GetEventList (cross-backend list
agreement is itself checked: missing-event verdicts), triggers
each at defaults / params-max / params-mid, renders a fixed
window + 1 s tail, records RMS/peak/onset/tail/band/envelope
buckets + PLAYED counts (+ sample names natively). FMOD-side
segments are sliced from the single WAVWRITER file by
silence runs, anchored to expected boundaries from per-segment
update counts (NRT quantum is variable; greedy slicing
misaligns - measured and fixed). Compare mode emits verdicts
(pass / missing / silent-native / silent-fmod / both-silent /
tail / envelope / onset / band / nan) with tolerances
calibrated on an FMOD-vs-FMOD rerun (noise floor: pass 1935 +
both-silent 123 of 2716 identical-backend rows; envelope/band
residuals there are FMOD's own playlist/scatterer RNG variance
- no seed API exists in 2.01.05). "Match" = within these
tolerances, explicitly not bit-exact. Subset runs by pattern
run in seconds; full matrices ~3 min (FMOD) / ~10 min
(native) nice'd in the background:
  audiobench-native OUT.tsv BANKDIR FMODDLL [pattern]
  audiobench-fmod   OUT.tsv BANKDIR -        [pattern]
  audiobench-fmod compare FMOD.tsv NATIVE.tsv MATRIX.tsv

### Tier 2 record/replay (22255da recorder, c92d0c7 replayer)

The bridge trace is the recorder (all replay-relevant calls
logged with args + ms timestamps; getBus now logs the handle -
legacy traces reconstruct bus handles by first-appearance
order). poc/fmod-engine/replay.c re-drives a trace against the
native skeleton offline at ~realtime pacing and dumps the mix
via the pass-12 WAV knob. Proven on the owner's smoke trace
(33/35 s audible, shaped like the live menu) and on the
crashed scn-nativeA world trace (replays clean to rc=0 - the
live crash is NOT in the native call sequence; it follows our
STOPPED callback into guest code, needs a live repro to chase,
recorded as open). Replay does not reproduce wall jitter or
load-dependent stealing; scatterer/sheet timing comes from
recorded offsets. Capture needs: ONE batched live launch
(menu idle + D-walk + casts in a single session, FMOD side so
the WAVWRITER oracle stream is canonical), only on explicit
owner go-ahead.

### Catalogue (bench2 = pre-fix fixes, bench4 = current)

Verdicts native-vs-FMOD, AB-noise-filtered ("real" = native
fails where FMOD-vs-FMOD passes): silent-native 219 -> 1,
nan 6 -> 0, envelope 1158 -> 1086, band 357 -> 512 (metric
sensitivity to resampler HF rolloff - see below), tail 27 ->
60 (AB tail also 88: slicing/tail-window noise dominates).
Fixes landed with gates this pass: mode-1 -80 dB contribution
DROP (7209f27; bat/damage at lowpass=max FMOD-audible vs
native-silent - the dispatcher drops contributions at/below
-80 instead of muting), per-registration snapshot DSP state +
sheet-snapshot dedupe + fb clamp + output sanitizer (f69e614;
the 9 cave sheet registrations chained 9 series reverbs through
ONE shared feedback state - resonant blowup to NaN in ~2.4 s,
poisoning the process-global state forever after: in-world
total silence from the first hills/cave activation, matching
the owner's "nothing works" in world while menu wind (no
snapshot active) played), nested sheet-only targets flattened
(4e106ce; lantern/_destroy -> collision/glass now voices),
bench DSP-clock-from-render (4e106ce; variant cooldowns were a
bench artifact - wall-clock dt froze at 50x render speed),
MBUS pair_a bus gain + INST f80 clip gain (34e3525; spray/loop
ratio 18x off -> 1.14x; orb/rocket GBUS-pair evidence was
PAN-at-origin + slice artifacts - GBUS pairs NOT applied,
button_click GBUS -24 is not applied by FMOD either, pair
semantics for GBUS remain unresolved and documented as such).

### Remaining classes (labelled honestly)

- envelope 1086 / band 512: gain staging residuals - static
  bus chains (PAN gain/extent at real distances, serial
  EQ/compression/limiters) unimplemented (pass-8 documented
  gap), seeded-param clip ctrls on flattened nested clips
  (lantern class: voices spawn but gains evaluate on owner
  params instead of EVIB seeds - played>0 rms~0 rows).
- tail 60 real: snapshot reverb scope - master stage feeds
  returns from the full mix (pass-8 documented approximation);
  owner-reported "bunch of reverb on other things" lives here.
  Per-voice SEFB send routing is the known fix direction.
- band metric itself: linear-interp resampling HF rolloff vs
  FMOD decode - cubic interpolation is the candidate fix.
- air_whoosh STOPPED reap race (pass-9c §4.4, unchanged);
  SPIB u_a/gate39 semantics (unresolved, unenforced);
  live crash after liquid_flow STOPPED (replay-clean offline).

### Loop-region verdict (orchestrator fact-check)

Zero LOOP chunks in all 2164 game samples: FMOD loops whole
files for this content, exactly what pass-12 loop-fill does.
Loop-region fidelity is not a divergence source here.

## Pass 14 (2026-12-12, poc/audio3): owner-silence root cause

Owner re-listened to the pass-13 binary (owner-exact config:
GAME_DIR + OUT=1 + normal save, menu): "still silent, no
change". Branch discrimination by live measurement (scratch
save copies; owner-exact env vs measured env):

- Device branch REFUTED. AUHAL pull counters (ed524bd,
  NOITAFORGE_NATIVE_AUDIO_DEBUG) show callbacks at full pull
  rate serving ~98% nonzero frames in every live run; device
  format negotiated 48 kHz stereo = the default output
  (MacBook Pro Speakers). The owner heard wind through this
  same AUHAL path in pass 12, so the handoff works when the
  mix has audible content.
- Mix branch CONFIRMED. Owner-exact live run (no BANKS /
  FMOD_DLL env - both fallbacks proven working: bank dir from
  the LoadBankFile path, voices PLAYED): menu secs 0-6 RMS
  0.0013-0.0043. FMOD-live oracle (same harness, real FMOD
  backend, bridge WAVWRITER tap): menu RMS 0.011-0.014.
  Pass-12 native menu (menuN2): 0.009-0.027 continuous.
  Native pass-13 menu was ~6x (-15 dB) too quiet - inaudible
  on laptop speakers, hence "silent".
- Root cause: pass-13 applied MBUS pair_a as a dB bus gain
  (34e3525). menu/main pair_a=-11 (130 events carry pair!=0;
  top value -11 x35). menu/main has no named bus, so nothing
  compensated. The FMOD-live oracle disproves pair-as-gain
  for this event directly (FMOD level equals pair-less
  native level). Pair semantics remain unresolved; GBUS
  pairs already proven non-gains in pass 13.
- Fix (4fe0767): both emitters emit EVENT busgain 0.0 (field
  kept for format stability); INST f80 clip gain retained
  (spray/loop oracle -24 dB exact). Gates: emitter parity
  exact (24,309 records); nativetest gated 39/39; bench
  menu/main native RMS 0.0036 -> 0.0096-0.0108 (FMOD-live
  0.012); spray/loop unchanged; live owner-exact rerun
  (owner2) menu secs 0-5 RMS 0.0088-0.0192.
- Guest menu fade-out (ei_setVolume steps + stop at ~3-9 s)
  reproduces identically under FMOD and native in this
  harness (synthetic/host mouse transition) - not a native
  divergence. Harness note: real host mouse input passes
  through the diagnostic windows; keep hands off during runs.
- NaN fix holds LIVE with OUT=1: diag-worldD 75 s WAV finite
  throughout (world peaks clip ~1.5 - gain staging still in
  the envelope class, not NaN). worldD again exited 14 right
  after liquid_flow STOPPED (open; replay-clean offline).
- AUHAL counters stay behind NOITAFORGE_NATIVE_AUDIO_DEBUG
  as permanent device-path instrumentation.

Residual: full bench matrix rerun + catalogue recompute
(130 pair-carrying events restaged to pass-12 levels + f80);
pair_a/pair_b semantics; live crash; envelope/band classes.

## Pass 15 (2026-12-12, poc/audio3): bench rerun, prefill fix, owner-listen analysis

### Bench matrix reruns (bench5/6/7 vs FMOD bench5, AB floor bench5-vs-bench2 pass=2350)

pass-13 bench4 -> bench5 (pair revert) -> bench6 (+prefill)
-> bench7 (+snap blend): pass 288 -> 290 -> 319 -> 318;
envelope 1528 -> 1485 -> 1401 -> 1400; band 601 -> 607 ->
657 -> 657; tail 136 -> 180 -> 180 -> 181; silent-native
3 throughout; nan 0. The pair revert is bench-neutral
(bench has no guest bus volumes; live-proven in pass 14).

### Played-but-silent class ROOT-CAUSED AND FIXED (1628bd9)

145 rows / 51 events (lantern/destroy, liquid_droplet,
button_select, most bullet_* creates) voiced (PLAYED fired,
sample named) yet RMS exactly 0. Mechanism: mix-window race.
Short clips at small timeline positions end inside the first
512-frame render blocks after spawn; the async producer
thread has not decoded yet, the mixer underrun-breaks, and
the window passes forever. Deterministic offline (bench
renders microseconds after spawn), probabilistic live under
CPU load (dropped one-shots). Fix: synchronous first-fill
(2048 frames) in voice_spawn_clip before the producer thread
starts; producer continues from the advanced decoder.
Gate: played-but-silent 145 rows/51 events -> 2 rows/2
events (excavationsite/02 var1, smokecave/02 var1);
subsets lantern 0 -> 0.0053-0.0097 RMS, bullet_smg 0 ->
0.0053, liquid_droplet 0 -> 0.0019; nativetest gated 39/39.

### Snapshot send blending (e1ed3b1)

snap_send_gain multiplied dry bus gain by send_gain*env:
a registered snapshot with env~0 zeroed every bus it points
at. Sends are bus-volume overrides; correct blend is
(1-env)+env*gain. Bench-neutral (no registration leaks
across bench rows; bench7 ~ bench6); nativetest snapowner
gate still passes. Debug instrumentation for the live path
landed in 13c1596 (NOITAFORGE_NATIVE_DEBUG_SNAP: register/
unregister + throttled send-factor/LP-cutoff lines).

### Owner instrumented listen (build/nf-listen.wav/.trace)

His session: menu audible, then ~9 s at ~-140 dB (every
sample nonzero at ~2e-8 - resolves the AUHAL-nz "contradiction":
the counter counts any nonzero float; RMS printing rounded
to 0.0000), then audible chime at esc menu. Bisect:
- H1 (pair revert overcorrected): REJECTED. busgain 0.0 is
  unity gain; bench5/6/7 confirm no bench regression.
- H2 (bus update path): guest sets ambience+reverb/ui bus
  volumes to 0 at world load and ramps back over ~5 s
  (trace-verified; stock-equal behaviour). Native follows
  the ramp (WAV recovery aligns). Bus identity/update code
  verified correct; game_sfx/music buses untouched by guest
  yet silent in his WAV => a global factor, not bus drive.
- H3 (missing ambience/music starts): REJECTED. event:/ambience
  and fx/underwater+drugged start at world load (rel 7.3 s);
  guest-side fine.
- Replay of his trace (pre/post-prefill binaries, DSPCLOCK
  on/off) renders the world section LOUD - the live factor
  does not reproduce offline. Zero snapshot registrations in
  replay (SHEETSNP conds unsatisfied at defaults; fx nested
  snapshots have no registration path in the skeleton beyond
  sheet layers). Remaining hypotheses: closed-loop guest
  reaction to a wrong query return, or realtime thread race
  on snapshot/bus state. Next diagnostic: owner re-listen
  with NOITAFORGE_NATIVE_DEBUG_SNAP=1 added (captures
  [snap] register/send_gain/lp_cutoff lines in the window).
  BlackHole loopback NOT needed: his WAV itself measures the
  -140 dB window (mix-side, not device-side).

### Remaining classes (bench7, AB-filtered, session-weighted)

envelope (top: generic/land param-gain insensitivity -
675 session starts; poison/tick ~100x too quiet; jetpack/
step/jump too loud - param-ctrl resolution on
duplicate/orphan params is the family), band (resampler
HF rolloff), tail (reverb scope). Distance/PAN gain still
bench-invisible (origin) and unimplemented live.

## Pass 16 (2026-12-12, poc/audio3): owner DEBUG_SNAP listen - hypothesis killed, telemetry added

Owner re-listened with the 13c1596 build: identical pattern
(menu audible, world ~9 s at -140 dB, chime recovery).
Prefill + snap-blend did not remove it (as suspected, the
factor is elsewhere).

Snapshot evidence from his stderr: music_reverb registers
menu phase (env=1, sends=1); snapshot:/cave (x3-4) and
snapshot:/hills (x1) register in the silent window with
env=0, sends=0, lps=0, fxs=2. Census of those FX: cave =
reverb on bus:/reverb (parallel return; wet param -15.5 dB,
dry param 0.0 dB) + echo on bus:/game_sfx (parallel); hills
adds a distant_reverb. At env=0 every wet term is 0 and dry
is untouched (parallel) or unity (serial dry param 0.0 dB).
The master-stage polarity-cancellation hypothesis is dead
on the math: registered cave/hills are inert in the current
skeleton, and sends=0/lps=0 clears the pass-15 suspects for
this window too. Offline forced-registration probes agree
(nothing ducks). The 44.1 kHz device negotiation this run
is ruled out: identical silence at 48/48 in prior runs, and
the render path is format-independent float32.

[snap] unregister storm explained: instrumentation artifact.
The pass-15 debug print sat at snap_unregister entry, which
fires on every instance stop/release (trace: 13-94/s in the
world section; instances are unnamed Objs). Now gated on an
actual removal. Side find fixed in 414dc61: ei_start called
snap_register(o) without dedupe, so a restarted snapshot
instance stacked duplicate registrations (master FX applied
N times); registration now removes any prior entry first.

loading05 probe (loadprobe): defaults silent (both backends
agree; bench var0 loudness is segment bleed), start1=1
(guest live values) audible-quiet 0.0064, start1=0.5 and
all-mid collapse to exact 0 - the param-gain evaluation
family (next fidelity target), NOT the global live factor.

Live mechanism status: not reproduced offline by replay
(either binary, either DSP clock), bench, or forced probes.
Remaining: closed-loop guest reaction to a query return, or
a realtime race on gain state. Next owner listen adds
NOITAFORGE_NATIVE_DEBUG_GAIN=1 (146a5f3: per-second minima
of total/busctrl/bus/snap-send/LP factors, verified printing
in probe): the collapsing factor will name itself in the
silent window. BlackHole loopback remains unnecessary (his
WAV itself carries the -140 dB window).

## Pass 17 (2026-12-12, poc/audio3): release semantics + per-clip GBUS ctrls

Owner telemetry listen (DEBUG_GAIN) named the collapsing
factor exactly: min_busctrl 4.26e-08 (sec 6) -> ~1e-16
(secs 10-13) while master/bus/snapf/LP stayed healthy; the
WAV floor peak equals min_total. Two root causes, both fixed:

### 1. Release killed voices instantly (1127195)

Trace lifecycles: owner session start->release median 0.0 ms
on every family (button_select x54, air_whoosh x116,
jetpack x29, collisions) vs diag-worldD medians 67 ms-39 s.
The guest's one-shot pattern is start+release same frame;
stock FMOD lets sounds finish. Skeleton ei_release killed
voices and freed the instance immediately => total silence
for every release-style event (UI hover/click, loading
music, one-shot collisions, scatterer parents). Fix: release
marks the instance, detaches sheet/scatter/snapshot
spawning, and destruction (STOPPED-pending flush, CREATED
flush for START_FAILED instances, DESTROYED, free) defers to
the studio_update reap pass once all voice windows passed
(instance_voices_done vs MIX_FRAMES). A/B probe: button_select
immediate-release RMS 0 -> 0.0067; button_click 0.0165;
loading05 (start1=1) 0.0064 with immediate release.
nativetest adaptations: pump-to-destroy before release
assertions, drain/Stop hygiene between cases (gated 39/39;
banks 75/3 - modb1 corr pre-existing, modb1 range + pitch
sweep are state-sensitive checks flipped by the longer
voice lifetimes; audio behavior verified by probes).

### 2. GBUS busctrls attached per-event, summed over ~30 ctrls (f5b9dc4)

Per-event telemetry in replay (gain-ev) reproduced the exact
live minima on event:/ambience (1692 voices/s). Ambience
carries ~30 key0 busctrls (MBUS + GBUS descendants); native
summed every GBUS descendant's contributions onto every
voice. At guest/live finals several ctrls sit just above the
-80 dB drop cliff (curve outputs -39..-41.9 -> map_inv
-62..-70 dB ea) and the sum reached -147 dB (sec 6) to
-310 dB (secs 10-13) as biome params swept through the notch.
Stock attaches GBUS PROP ctrls per playback-owner chain
(dispatcher attachment, pass 7 ledger): each clip voice gets
its INST nested_guid GBUS chain (1-3 ctrls) plus the MBUS
ctrl. Fix: emitters resolve per-clip chains (INST nested ->
GBUSNEST parents -> MBUS) and emit CLIPBUS records (959,
parity exact); runtime restricts event-global busctrls to
MBUS-owned and evaluates chain ctrls per clip into
clip_gains. Gates: parity 25,268 records exact; ambience
guest-finals probe min_busctrl 4.26e-08 -> 1 (RMS 0.0097
first-block artifact -> 0.113 sustained; FMOD oracle at the
same finals is quiet-but-audible, bench ambience ratios now
envelope-class loud-side, not silent); air_whoosh live-vals
min_busctrl 0.0011 -> 0.25; replay of the owner trace:
ambience min_busctrl 1 (was 4.26e-08), menu secs 2-7 RMS
0.020-0.045, world secs 8-17 RMS 0.19-0.44 (was -140 dB
live). Gated suite 39/39.

### Menu family verdicts (owner correction folded in)

- ui/button_select + button_click: release bug (above).
  Audible in replay secs 2-6 post-fix.
- music/menu/loading05: release bug + sheet start1 gate
  (probe start1=1 audible 0.0064; start1=0.5 collapses -
  param-gain notch family, still open as envelope class).
- music/menu/main: voices spawn (276-564/s in replay once
  sheet layers activate); silence was release + busctrl
  stack. Post-fix replay menu section RMS 0.020-0.045.
- music_reverb registration at collapse onset (sec 6) is
  coincidental timing (menu->world transition); min_snapf
  stayed 1 throughout - not involved.
- Voice churn 126->1692/s is ambience sheet voices counted
  per render block (86 blocks/s x ~20 layers), not a leak;
  reap/steal unaffected by the collapse.

### Residuals

Sheet-layer gain staging at defaults (native ambience
over-present vs stock: bench var0 0.119 vs FMOD 1.2e-05 -
sheet conds pass vacuously where stock gates layers off);
param-gain notch family (loading05 start1=0.5 exact 0;
generic/land inv sensitivity); band/tail classes unchanged.
Confirmation listen recommended (same env as pass 16 +
DEBUG_GAIN) to verify live.

## Pass 18 (2026-12-12, poc/audio3): owner-exact decode regression + writer health

Owner confirmation listen on pass-17 binary: gains healthy
everywhere (min_busctrl=1), device fed nonzero, ears heard
only wind - a regression vs pass 12. Recorder also died:
WAV stopped at 1.65 s, trace at 3.3 s of a ~20 s session.

Root cause (hypothesis a, CONFIRMED): the owner's env sets
no NOITAFORGE_NATIVE_FMOD_DLL (dropped from his instructions
after pass 12). Vorbis setups harvest ONLY from that env
path; without it every Vorbis voice fails spawn silently.
Codec split per family (dll-unset probes): menu/main +
ambience are PCM (decode fine - the audible wind), while
air_whoosh, button_select/click, liquid_flow, jetpack and
the collision families are Vorbis (silent, healthy gains:
no voice ever exists to gain-stage). Fix (fe5784e): resolve
the dll from NOITAFORGE_GAME_DIR/fmod.dll, else the bank
dir's game root (<game>/data/audio/Desktop -> <game>), and
stop latching the harvest pool empty when the first decode
sees a NULL path. Verified: all four Vorbis families at
dll-unset RMS identical to dll-set; owner-exact replay
(dll unset, GAME_DIR set) decodes and sounds.

Writers (47195d3): both files stopped mid-session at
different times (pass-17 listen: WAV 1.65 s / trace 3.3 s;
pass-16 listen's trace survived 19.9 s) - host fds dying
under the FILE*s (guest file-API translations closing host
descriptors is the standing explanation; not directly
observed). Both writers now check fwrite/fflush/ferror per
block/line and reopen (WAV "r+b" append with header patch,
trace "a") with a stderr note, instead of losing the rest
of the session silently. Verified against /dev/full.
Level telemetry (same commit, NOITAFORGE_NATIVE_DEBUG_GAIN):
[level] per-second output RMS/peak measured on the final
mix buffer plus per-event lvl= output sums in [gain-ev] -
the number that matters, measured at the output.

Hypotheses (b) release gain-freeze: released voices keep
live gain computation (inst_mod_update continues while
playing; probes audible). (c) prefill/pacing: replay at
~realtime pacing reproduces levels faithfully (pass-17
replay RMS matches owner-exact replay menu section);
1692-voice counts are per-block iterations (~20 concurrent
ambience voices), no starvation signature. (d) summing/
steal: cap=64 with ~40-80 concurrent live voices is at the
edge - steal-oldest can kill bed voices under churn, but
the dominant silence was decode (no voices at all for
Vorbis families). (e) regression bisect: the decode env
gap dates to the pass-13 instruction change (owner config
dropped FMOD_DLL after pass 12); pass-17 fixes (release,
per-clip) verified not to regress audibility in replay.

Gates: gated suite 39/39; dll-unset probes audible per
family; owner-exact replay of the (truncated) trace:
[level] menu secs RMS 0.028/0.017 with [gain-ev] lvl for
button_select 0.016 - menu section audible under his exact
env. Note his latest trace spans only 3.3 s (writer death
before this fix), so the world section could not be
re-proven from it; the pass-17 full-trace replay (19 s,
dll-set) already proved world audibility post-release/
per-clip fixes. Confirmation listen: same env as before
(GAME_DIR + OUT=1 + WAV/TRACE/DEBUG_GAIN) - no FMOD_DLL
needed anymore by design.

## Pass 19 (2026-12-12, poc/audio3): master chain, timeline loops, staging splits

Owner pass-18 listen: menu hover/UIs audible, but no music,
world-start clipping, some sounds inaccurate/missing.

### 1. Static master-bus chain applied (4f959b9)

The bank's bus:/ chain (MBUS a2, in order) was entirely
unimplemented: LOWPASS_SIMPLE 17 kHz -> FADER +10 dB ->
COMPRESSOR(-5 dB, 2.1:1, 62/88 ms) -> COMPRESSOR(-14 dB, 2.1:1)
-> FADER +8 dB -> LIMITER(52 ms, -1.3 dB ceiling) ->
LOUDNESS_METER. Emitters now write MCHAIN records (chain
order); the mixer applies them after the snapshot stage.
Proof it is stock and in this order: FMOD enumeration of the
bus:/ DSPs after routing matches the a2 list reversed by
index (loudness, limiter, fader+8, comp-14, comp-5, fader+10,
lowpass); bypassing those DSPs in FMOD drops mountain/enter
steady RMS 0.019 -> 0.0022 (bench5 FMOD row: 0.0196), i.e.
~+18 dB of makeup on quiet material; fire_gas peaks pin at
0.86099 = the -1.3 dB ceiling in FMOD bench, native probes
and replay. Consequences: menu music sat ~18 dB under stock
(the "no music" report; replay menu/main lvl ~0.0037);
world-start sums peaked 1.24 in replay / 2.017 live with no
ceiling. Post-fix replay19d: every second caps at 0.860994
(menu secs RMS 0.027-0.28, world 0.19-0.45).
Full bench19 vs bench5-FMOD: pass 318 -> 239, envelope
1400 -> 1242, band 657 -> 511, tail 181 -> 576. The pass drop
is not a chain regression: 365/403 new-tail rows are
loop-region events whose FMOD bench segments are truncated
at loop-wrap silence runs by the slicer (FMOD live loops
them: torch_stand/loading02 class probes), and sequential
bench rows share DSP/voice state (fire_gas variants go
identical in the full run, distinct isolated). Isolated
probes track FMOD better with the chain (button_select
subset RMS ratio 0.22 -> 0.55). Banks suite 70 passed /
8 failed: the 4 new fails are absolute-level expectations
shifted by the chain (click/seek waveform diffs, AHDSR
attack levels, paused-bus LP-state residual 3.5e-06).
Gated suite 39/39; emitter parity 25,489 records exact.

### 2. Timeline loop regions (c16a34a)

Empty-name TLNB markers (pos, aux>0) are loop regions
(214 events; FMOD class-proven on loading02: region
[5 s, 29 s] repeats with a 24 s period). Emitters pass aux
through; the runtime wraps the playhead, refires
beats/markers, respawns layer-0 clips, and never wraps a
releasing instance. Native long probes: loading02 secs
30-33 repeat secs 6-9; torch_stand_loop sustains past 35 s.
Mountain/enter carries NO such marker: its FMOD sustain
(steady 0.019 RMS, 0.4 s gated burst/trough cycle) matches
neither sample10 nor sample11 decodes at any offset/scale,
and its loop signal remains unidentified (u54 class tests
inconclusive). Native now plays the sample's true decaying
content without looping it - documented residual, not a
guess-implemented loop.

### 3. Mixer window, ctrl drop, distance (960f0c2, 2e1913f, 296c047)

Window skip keys on source position, not the mix clock:
producer lag froze spos while g0 marched past the window,
discarding long voices forever (mountain sustain died at
~2.2 s this way); behind-schedule voices now play late
audio blockwise. The -80 dB ctrl drop applies only to
MBUS-owned event busctrls; instrument clip ctrls and
per-clip GBUS chain ctrls keep the full -80 dB (stock
ambience at defaults is silent for exactly this reason;
native previously played those layers at unity). 3D
distance attenuation (EVTB min/max, linear - the
steal-estimate curve) now applies in the render gain;
bench at origin unaffected, replay sec14 peak 1.87 -> 0.45
pre-chain. Env-gated diagnostics: NOITAFORGE_NATIVE_DEBUG_PROD
producer EOF logging, FSB5_DUMP_OGG decode dump (207d6a1).

### Residuals

Sheet-layer gating at defaults/variants (native ambience/
menu over-present where FMOD gates layers off - bench
envelope class); same-content bench rows median ~2x hot
pre-chain (clip/bus staging residual); per-bus static
chains beyond master unimplemented (per-bus PAN/EQ/lowpass
aside from min/max distance); mountain sustain loop source
unidentified; live crash after liquid_flow STOPPED still
open; SPIB u_a unenforced. Confirmation listen: same env
(GAME_DIR + OUT=1 + WAV/TRACE/DEBUG_GAIN), no FMOD_DLL
needed. Expect audible menu music, capped peaks, sustained
loading music. If the mix still runs hot/pumped, the next
lever is the sheet/clip staging residuals above - the
master chain itself is FMOD-proven.

## Pass 20 (2026-12-12, poc/audio3): overnight sweep, recalibrated catalogue

Owner asleep, instructed to go all out: recalibrate the
tools first, then work every remaining family. No live
runs were taken (see crash section for why).

### Tooling recalibration (1544464, fc15202, ef56bd8)

Three measurement artifacts were poisoning the catalogue.
(a) The FMOD bench slicer anchored boundaries on cumulative
update counts times a global quantum, so drift accumulated
over 2716 rows and picked wrong separators late in the
file, and internal silence runs (loop wraps, quiet intros)
truncated segments. It now slices from recorded per-row
poll/segment update counts with local anchors snapped to
nearby silence runs. Torch_stand and magic_loop FMOD rows
went from silent/truncated to correct; assassin var0 went
to true zero (its old row was global-param carryover plus
mis-slicing). (b) The FMOD poll exited on PLAYING state,
which flips before async sample load completes, so large
sample events could capture silent. The bench now waits
for GetSampleLoadingState == LOADED before Start. (c) The
banks suite expectations for bus pause, click waveform,
backward seek and AHDSR attack were rewritten chain-aware
(correlation instead of sample-exact diffs, relative
thresholds), each checked against FMOD or fresh-process
measurements first (bus quarter ratio is exactly 0.250 in
a fresh process; the in-suite 0.119 is documented state
carryover). Banks suite is back to 74 passed / 4 failed,
the known fragile four (modb1 rate, pitch sweep, reverb
tail, echo tail). Gated suite 39/39 throughout.

On chain accounting (both sides): the FMOD oracle renders
the master chain (proven pass 19 by DSP enumeration and
bypass measurement) and native now applies the same bank
chain, so bench comparisons are apples to apples.

### Verdict trajectory

Bench19 (pass 19 code, old slicer): pass 239, envelope
1242, band 511, tail 576, onset 12, silent-native 3.
Bench20 (same code, new slicer oracle): pass 328,
envelope 1283, band 453, tail 549, onset 17.
Bench22 (pass 20 fixes, same oracle): pass 512,
envelope 1053, band 617, tail 383, onset 68,
silent-native 0, silent-fmod 17, both-silent 124.
306 rows gained pass from bench20, 119 lost pass (mostly
band/onset reclassification as levels moved; overall
envelope and tail both improved substantially). Onset
worsened (17 to 67) with the start-time gain evaluation;
buckets are onset-aligned in compare, so this is mostly
first-bucket timing on quieter rows, listed honestly.

### Bus pair gains restored (74f060a)

Pass 14 reverted MBUS pair_a as a gain on live evidence
that turned out confounded by the release and busctrl
bugs found in pass 17. Grouped bench evidence now settles
it: events with MBUS pair_a -11 sit at median native/FMOD
ratio 6.07, which is the pair 0 baseline (1.70) times
3.55 (the -11 dB factor) almost exactly. GBUS pair_a
values run to -80 dB and are per-clip chain gains (jetpack
GBUS is -27). Emitters now emit the MBUS pair on EVENT
records and summed per-clip GBUS chain pairs as CLIPPAIR
records (3710 records, parity exact at 29,199). Results:
jetpack probe RMS 0.314 to 0.0196 (FMOD isolated 0.0228),
menu/main probe 0.090 to 0.025, generic/land GBUS pair is
-31 dB which closes its 11x hot defaults (isolated FMOD
defaults RMS 0.0032). This was the single biggest lever
in the sweep.

### Parameter gains at Start (b89a9d8) and swapper (f1a478d)

Clip and busctrl gains initialized to unity at Start and
only recomputed at the first Update, so the first render
block always played at full gain. The bench renders
4096-frame blocks, which turned that into an 85 ms burst
on every gated event (ambience var0 RMS was mostly this
burst). Start now snaps finals to values and evaluates
gains once, matching stock initial-finalvalue semantics.
Ambience defaults sec0 RMS went 0.0124 to 2e-06.
Swapper/create was the last silent-native seat: its 30 ms
clip window was jumped over by coarse bench Updates, so
SOUND_PLAYED never fired although the audio sounded.
Played now fires when the voice actually rendered
samples, which keeps seek suppression intact. Silent
native rows: zero.

### Families worked, with verdicts

- Param-gain insensitivity (generic/land, jetpack, step,
  jump): mostly the missing pair gains above. Remaining
  piece: MBUS lowpass key0 ctrls (curve 1 to -42) have no
  CTRO linkage, so native evaluates them on the timeline
  while FMOD evaluates them on the lowpass param (isolated
  FMOD land: lowpass 1 halves RMS). The linkage record
  for these ctrls was not found in CTRL/PROP/CTRO data;
  left as a documented residual, worth about 2x on
  lowpass-param events, not the 10x class.
- Band: tried Catmull-Rom cubic resampling, measured it
  slightly worse (native is HF-heavy, ratios 3 to 7x on
  boss/spearbot/robot, both directions at defaults), and
  reverted it. Band failures at var0 are content and
  layer differences, not interpolation. Left documented.
- Sheet gating: ambience dynamics verified correct in
  replay (hills param ramp in trace drives levels from
  3e-06 to 0.0018 across secs 9 to 25; isolated hills=1
  is loud). Menu/music bench rows remain window limited:
  the 10 s bench window of a 457 s event captures intro
  content only, and FMOD is quiet there at every variant
  (0.0026 RMS) while native plays its layers. Not
  actionable offline; owner ears on the live menu are
  the gate (replay20 menu section is audible and tame).
- Snapshot reverb scope: bench20/22 tail rows in music
  families are level-in-tail (sheet content), not foreign
  snapshot bleed, because single-event bench renders
  cannot register other events' snapshots. The live
  full-mix snapshot stage remains the known approximation
  for the owner's reverb-on-other-things report; proper
  per-voice send routing is the remaining work and needs
  the owner's ears to judge.
- Mountain/enter: hunted exhaustively. FMOD output is an
  exact 2.000 s loop (96000 frames) starting around sec 2,
  steady 0.017 to 0.021 RMS to at least sec 15, with
  monotonic timeline position (no wrap to 16.6 s). There
  is no loop marker, no TRNB track, no PROP or AHDSR on
  any owner, no FSB loop points, and the looped content
  matches no decode window or rate of the entry samples
  or of sample10 (best correlation 0.49). Native plays
  the entry burst plus the true decaying sustain and
  then silence. The loop signal is still unidentified;
  guessing a loop here would risk looping wrong content.
- Played-but-silent and missing: silent-native is zero.
  Silent-fmod 17 rows are events FMOD bench renders
  silent at defaults while native sounds (gated-off in
  stock at bench params); both-silent 114 unchanged.
  Duplicate path rows across banks (2774 FMOD vs 2716
  native) are enumeration duplicates, verdicts computed
  against the first match.
- Per-bus static chains: master done (pass 19), pair
  gains done (pass 20). Remaining per-bus pieces are the
  PAN effect (3D direction, distance gain done pass 19),
  per-MBUS lowpass/EQ static filters (e.g. liquid_flow
  bus lowpass at 2000 Hz, currently only snapshot LP is
  applied), and SEFB send routing. None showed a bench
  signature beyond the band family above.

### Crash investigation (liquid_flow STOPPED)

Offline only; no live run taken. The trace shows
liquid_flow_tiny sheet retriggers (STOPPED then PLAYED
about every 5.2 s) with only param sets in between, and
the replayer runs the full trace clean. Code audit of
the callback paths found the locking sound: SOUND_STOPPED
fires after VOICE_LOCK is released in kill paths, voice
destroy joins the producer thread, and deferred release
keeps the instance alive through its own callbacks.
Remaining suspects are guest-side reentrancy during
callbacks and realtime thread races that offline replay
cannot reproduce. Reproducing needs interactive gameplay
automation I do not have tonight, and the current binary
differs a lot from the crash-era build, so: owner repro
next session with the same trace env plus DEBUG_GAIN,
and keep the stderr tail. That is the honest status.

### Replay20 (owner trace, owner-exact env)

Peaks capped at 0.860994 every loud second. Menu section
secs 2 to 8 RMS 0.014 to 0.042 (tame, music under UI).
World secs 9 to 20 at the limiter ceiling with RMS
0.20 to 0.42 as before. Ambience follows the guest hills
ramp correctly. Loading02 content present secs 9 to 11.

### Residuals for the owner

Mountain sustain loop (unidentified signal, documented
above); band/content differences on boss and robot
families; music long-event bench rows are window limited
and not a reliable oracle; snapshot reverb scope needs
ears; liquid_flow crash needs a live repro with the
current binary. Confirmation listen: same env as pass
19 (GAME_DIR plus OUT=1 plus WAV/TRACE/DEBUG_GAIN), no
FMOD_DLL needed. Expect notably tamer world start (pair
gains took the generic animal/material layers down
10 to 30 dB where the bank says so), correct jetpack
and land levels, and menu music still audible.

## Pass 21 (2026-12-12, poc/audio3): final bounded round, two threads closed

Scoped strictly to the two remaining actionable classes
from bench22, gate-or-stop on each. One fix landed. Both
threads otherwise end as documented stones, not churn.

### Thread 1: envelope / lowpass ctrl linkage (fix landed: d828693)

Pass 20 left this as "CTRO linkage not found". That was
wrong: the linkage exists (land MBUS lowpass curve links
in animals.bank PMLB 9b87a0c0 to the lowpass param guid,
and the runtime resolves it). My pass 20 lookup raced
file order (PROP records precede CTRO records in the
table) and reported a false missing. Correction noted.

The productive angle was adjacent: playlist (MUIT)
instruments carry their own INST f80 clip gain, and the
emitters only applied the candidate WAIT instrument f80.
Step_gravel MUIT f80 is -28.5 dB, land_gravel -16.5,
jump_gravel -8.5; 294 MUIT instruments game-wide have
nonzero f80. Clip gain now sums clip-instrument and
candidate gains in both emitters (parity exact). Gate:
isolated probes match FMOD oracle levels (step probe
level now in the FMOD range instead of 23x hot) and the
bench subset moved step/land/jump rows from envelope to
band/pass (land var2 passes; levels at ratio ~1.0).

What remains in this thread, honestly bounded: the
(1.0 to -42) lowpass curve family itself. Linkage
resolves, but FMOD's measured effect at param max is
about -6 dB while the DLL-pinned mode-1 semantics
predict either dropped-to-unity (native today) or
-35 dB. Neither matches, the effect is bounded at
roughly 2x on lowpass-param extremes, and no gated fix
exists without guessing combine math. Stone turned:
linkage found, application semantics owner-gated.

### Thread 2: music tails (no fix landed, verdict documented)

Decomposition of all 231 bench22 music tail rows: every
one is an event longer than the 10 s bench window, and
native is louder in-window at every variant (median
window RMS ratio 4.18x, tail ratio 4.75x). So it is not
pure windowing. Long probes sharpen it: on
ancient_tracks/01 FMOD builds over about 20 s to a
steady 0.014 to 0.025 RMS while native reaches steady
0.08 to 0.12 by sec 4 and holds about 5x FMOD even at
secs 23 to 34, so a longer window would not clear
these rows. Windowing contributes (FMOD intros are
quiet in the first 10 s) but a real steady-state staging
gap remains.

One candidate mechanism was found and rejected as
unimplementable from bank data: add EVIT timeline clips
targeting snapshot:/music_duck (8 EVIT snapshot clips in
7 events game-wide, emitted as NESTEDCLIP but never
activated in native). Its send is -50 dB on bus:/music
with no AHDSR records anywhere in the banks we emit, so
activating it faithfully (including the 20 s build
shape) is not possible from the data; a constant duck
would overshoot. Only 7 events carry EVIT snapshots
anyway, so this cannot explain the 231-row class.
Verdict: part windowing artifact, part real sheet
staging gap with an unidentified envelope mechanism.
Owner-gated. No speculative change landed.

### Re-confirmation (owner-checked items)

Replay21 on the current tree, owner-exact env: menu
section secs 2 to 8 RMS 0.008 to 0.047 (audible, tame,
peaks 0.045 to 0.20), world-start secs 9 to 13 peaks
capped at 0.860994 exactly as stock. Neither regressed.

### Tests

Gated suite 39/39. Banks suite 74 passed / 4 failed (the
known fragile four only). Emitter parity exact (29,199
records). Bench citations are on the bench20 FMOD
oracle with the pass 20 slicer, so comparable to
bench22. Offline lane verdict: the remaining audio
gaps (music build envelopes, snapshot scope, mountain
loop source, lowpass combine semantics) are genuinely
owner-gated or content-bound. Further offline churn
would be guessing, so this lane stops here.

## Pass 22 (2026-12-12, poc/integration): world-start routing

### What the guest starts

The stock cast trace starts liquid_flow, grain_flow, fire_wood and
fire_gas together at 11564.274. All four get SOUND_PLAYED within
64 ms. The first intensity write to fire_gas comes 4.343 s later.
The guest also starts player/air_whoosh with both intensities at zero.
These are real starts. Rejecting them would break later updates.

Native flattened the child event and lost the enclosing EVIB's bus
curve. On air_whoosh it read the candidate WAIT's empty route and
skipped the SPIT instrument that owns the route. The result was a
full-volume random cape sample even at rest. Carry the enclosing
routes through both sheet and timeline recursion and use the SPIB
instrument for scatterer routing. This reproduces a burst offline;
the owner's exact run was not traced.

No cap, cooldown, failed-spawn retry or permissive lookup is needed
to reproduce it. The test uses the strict bank table and a single
successful instance. Stock also plays fast_spinning_object at its
authored default of 19.4. Do not mute the whole materials bank.
The explosion sheet test now advances past the preceding instance's
1 ms cooldown before testing playback. The original back-to-back
test hit START_FAILED twice in three runs.

### Measuring the faders

Build both audiobench targets as in the source header. The stock
target now runs Studio synchronously, records the master channel
group's DSP clock before Start and reads exactly the native frame
count from WAVWRITER_NRT. Loading advances the mixer too. Searching
for nearby silence moved a following variant into the current row;
trimming silence also biased short clips. Regenerate the stock side
before comparing. Do not reuse bench20.

For the routing probe, walk the offline master channel group's
children after 30 updates. Read GetVolume, GetDSP in order and
FMOD_DSP_SEND_LEVEL. Repeat with the event's sends bypassed.

* Suffocating's GBUS pair is -80 dB, but at maximum intensity the
  group reports 0.630957 (-4 dB), at midpoint 0.08951 and at rest
  zero. The key-0 curve replaces that fader. Preserve other faders
  on the path and the static fallback for unbound GBUS controls.
* At maximum lowpass the assassin movement loop has a zero dry
  fader and a 0.0891251 send. Suffocating has zero dry and a
  0.562341 lowpass send. Liquid displacement has zero dry and a
  unity send. Bypassing the sends silences the sustained output.
  The old -80 dB drop rule mistook this parallel signal for dry
  playback. EVENTMBUS now carries the pre-fader a1 IDs. Resolve
  SEFB, its own PROP/CTRL/CTRO and the 1500 Hz Lowpass Simple return.
  The native linear filter runs per contributing voice. It does not
  model a shared return tail or the rest of the return graph.
* Scope: loops and parameter sheets. Finite timeline-only events
  still need a dry-only test tap. Stock blindness/create at lowpass
  0 and 1 gives dry volumes 0.316228 and 0.000464159 but mixed RMS
  0.05256 and 0.08999. The existing dry attenuation check measures
  the combined output. Pin both taps before extending this route.

### Offline checks

325 stock/native rows across movement_loop, collision/, materials,
ambience, menu/main, nuke, button_select, air_whoosh, suffocating,
underwater, vortex_loop and fx/fx_. All had the expected bucket
count. No stock row without a PLAYED callback exceeded RMS 0.002.
Native defaults for fire_gas, fire_wood, grain_flow, liquid_flow and
air_whoosh went from 0.454, 0.090, 0.158, 0.186 and 0.291 to zero,
matching stock. All five still sound at midpoint and maximum.

Median native/stock RMS, stock RMS above 0.0001, before to after:

| Family | Default | Max | Mid |
| --- | --- | --- | --- |
| animals ending in /movement_loop | 0.96 to 1.04 | 9.08 to 0.79 | 0.53 to 1.06 |
| collision/ | 0.97 to 1.02 | 0.30 to 1.06 | 1.32 to 1.38 |

Only 7 of 30 animal defaults clear that floor. The old default
inversion was a slicing artifact. At max, suffocating now measures
0.141 vs stock 0.172 and liquid_displaced 0.175 vs 0.276. Playlist
picks vary. These are subset results, not a new full-bank score.

### Remaining probes

1. BEFBUS is an effect-to-path lookup, not an ordered bus chain.
   It includes event-local PANs. Stock game_sfx has multiband EQ,
   compression and a unity pre-fader send with a muted dry group.
   Ambient has a compressor and a -17 dB send, also dry-muted.
   Menu/main uses ambient. Music (barren/01) has a -15.5 dB fader,
   lowpass and send. Capture DSP input/output meters on each real
   group and return with one then two simultaneous sources. Bypass
   one effect at a time. Applying every matching BEFBUS per voice
   would duplicate local effects and compress before summing.
2. Fire_gas is still hot at high intensity. Stock's nested master
   ramps independently of the outer group. Sample both faders each
   block during a 0, 0.5, 1, 0 intensity sequence and compare with
   the nested MBUS MODB envelope before implementing child clocks.
3. SPIB u_a is 2 on air_whoosh. Over the 11 s bench window the stock
   cape sample callbacks peak at 6, 10 and 7 overlapping sounds
   (defaults, max, midpoint). Native active child voices peak at
   6, 5 and 6. A hard cap of two contradicts stock. Sweep intensity
   and intensity2 separately, recording DSP-clock gaps and child
   lifetimes. Count native voices directly: STOPPED can lag reaping.

## Pass 23 (2026-12-12, poc/integration): loading, pause and short playlists

### The spinning sound during loading

Use `NOITAFORGE_AUDIO_TRACE` in both modes. `[gain-ev]` and `[level]`
come from the native mixer only. SDL dispatch worked: `12:Return`
and `52:Escape;61:Escape` produced down, up and guest poll lines.
The old run armed Return at 50 seconds and ended at mixer second 28.
The SDL clock starts on the first poll. In the new pair, ordinary
mouse presses reached the world before the scheduled menu clicks.

Between liquid_flow Start and the first listener update, both guests
started the same 16 events. There were 32 native and 31 stock PLAYED
callbacks. The extra callback was a second pass of the spinning loop.
Native's `fast_spinning_object_high_loop` was audible for four mixer
seconds, with `[gain-ev]` levels 0.00073 to 0.00193. This is the
strongest measured candidate for the reported sound.

The guest set `bus:/ambience+reverb` to zero **before** the material
starts. It held zero for 4.536 s native and 5.108 s stock, then wrote
0.02, 0.0396, ... as the listener moved and intensities arrived.
Native used only the named input bus fader. It ignored that return.
Apply the return volume to game_sfx and ambient, including their wet
signal. The ambient dry fader is muted: resolve its a1 SEFB (-17 dB)
and return (+5 dB). The static route is an optional fourth BUS field.

Reproduce with audiobench: after creating the instance, before Start,
get `bus:/ambience+reverb` and call Bus_SetVolume. Render separate
runs for 0, 0.5 and 1. The spinner still starts at intensity 19.4.

| Return | Stock default RMS | Native default RMS | Native params max | Native params mid |
| --- | ---: | ---: | ---: | ---: |
| 0 | 0 | 0 (was 0.02037) | 0 | 0 |
| 0.5 | 0.01088 | 0.01018 | 0.000825 | 0.00898 |
| 1 | 0.02177 | 0.02037 | 0.00165 | 0.01796 |

Stock also silenced menu/main, magical, fire_gas and air_whoosh at
zero. Pause and intro/00 stayed audible. The return alone does not
reproduce compression or EQ. In the post-fix live run all 56 material
entries in mixer seconds 5 through 8 had `lvl=0`. The spinner still
fired twice. Only music/menu/loading03 contributed in those seconds.

### Pause and resume

Both traces show one `event:/ui/game_paused` start per pause and two
PLAYED callbacks. Walk the stock master channel group's children each
512 frames. For each channel log GetPitch and GetPosition(PCM):

* `game_paused` starts at 0, pitch 1. Its key-4 timeline curves
  fade in over 480 frames and out from 20640 to 44640. Treating
  their values as playback speed bent the note.
* `crypt_amb_single_13` starts at frame 41856, pitch 1.25992.
  After 14336 output frames its position is 59918. The two INST
  fields are the second u32 after the bounded block and the float
  following gain (+4 semitones). Inventory open independently gives
  -0.4 semitones and pitch 0.97716. Intro_enable_controls has a
  15703-frame offset and -10.5 semitones (0.545254).

CLIP now carries optional source frame and semitones for direct
timeline WAITs. Long trims use the decoder worker. Static pitch and
per-frame key-4 fades are scoped to direct clips without random rate
modulation. For playlists and MODB combinations, log the instrument
group pitch as well as channel pitch before changing composition.

For an isolated check, save each backend's stereo float buffer at
row_metrics, render native in 512-frame blocks, and maximize left
channel cross-correlation over lag, normalized by both full-vector
norms. Pause improved from 0.718 to 0.988 (1024-frame stock lag).
Inventory open went from 0.728 to 0.991. Resume lag went from -945
frames to 0. Pause level still differs, about 0.012 vs 0.016 RMS.

### Three nearly silent rows

The timeline region on a standalone playlist is a trigger. Stock
vine/joint_break has a 77-frame region but its channel was at frame
15360 after 30 updates. Frozen end and invisibility deactivate have
4800-frame regions and stock positions above 13000 at that point.
Let the selected sample outlast the region, retaining GetLength.
Scope: a single playlist at zero, no loop, sheets or other clips.

These events also use the pre-fader lowpass send. In stock, walk to
the event Master Bus after two blocks and bypass its sends. At max,
frozen end fell from 0.01478 to 0.000624 RMS and invisibility from
0.09445 to 0.00185. The dry fader was 0.000464 and send 0.562341.
Apply the existing lowpass route to this playlist class.

| Bank and event | Variant | Stock isolated | Native catalogue before | Native isolated after |
| --- | --- | ---: | ---: | ---: |
| materials.bank `collision/vine/joint_break` | mid | 0.00554 | 0.00000033 | 0.00634 |
| misc.bank `game_effect/frozen/game_effect_end` | max | 0.01478 | 0.00000418 | 0.01656 |
| misc.bank `game_effect/invisibility/deactivate` | max | 0.09445 | 0.00000402 | 0.07140 |

### Fire gas

In the stock NRT walk, set intensity to 0, then 0.5, 1 and 0 at
blocks 50, 150 and 250. The outer group reached 0, 0.438815,
0.446684 and 0. The child master kept its own clock: 0.05367 at
block 50, 0.481085 at 100, 0.189574 at 200 and 300. It also held
0.189574 across the sample wrap in a 15 s run. These are the
-6.35556 and -14.44445 dB peak and sustain of the child's MODB.

SHEETMASTER keeps that MBUS identity. Trigger the child envelope on
layer entry, once across sample retriggers. Only fire_gas has this
volume envelope among the nested sheet masters inspected. Default
stays silent. Max RMS went from 0.431 to 0.232, mid from 0.430 to
0.230. Stock was 0.116 and 0.125. The attack still starts earlier
than stock.

The remaining level error is largely on the shared game_sfx group.
At block 400 with one source the 22 kHz Lowpass Simple passed its
input unchanged. The compressor reduced channel 0 from 0.00958 to
0.00540 RMS. With two sources the same group reduced 0.01864 to
0.00770. In 15 s runs at max, bypassing just that compressor moved
one-source stock RMS from 0.123 to 0.232 and two-source from 0.130
to 0.318. Bypassing the multiband EQ alone gave 0.125.

Next feed stepped mono and stereo tones through a stock offline
compressor with the group's settings (-38 dB, 6.4:1, 96/200 ms).
Log input and output peaks and RMS per block, including right-only
steps, to pin the detector and linking. Compare the same steps
through the native master compressor before reusing that algorithm
on a summed game_sfx buffer ahead of the send.

### The level change blocked by the banks gate

The loudest remaining loading sound is music. The offline group walk
shows 0.16788 (-15.5 dB) on music_intro_etc and music, matching their
BUS pair_a. Set only the indicated marker parameter to 1 before Start
and capture 11 s. Here are RMS readings for the actual live choices:

| Event and marker | Stock | Native | Scratch with named fader |
| --- | ---: | ---: | ---: |
| menu/loading04 start4 | 0.01643 | 0.09332 | 0.01740 |
| menu/loading02 start4 | 0.02272 | 0.13114 | 0.02294 |
| menu/loading03 start1 | 0.04093 | 0.18362 | 0.04324 |

All three native peaks hit 0.861 before that fader. Ui has the
opposite issue: group volume 1.77828 (+5 dB), with center pan on
mono. Pin stereo separately using a direct stereo UI sample. These
named faders are **not** in this change.

Marker onset needs a paced probe. For loading02/04/03 the native
fast bench reported 682/1109/853 ms. With 512-frame blocks and a
10667 microsecond sleep per render this fell to 85/138/96 ms,
against 115/49/77 ms stock. Log the decoder ring's first ready
frame after a marker seek before attributing this to missing audio.

The banks test releases the playing loading04 instance after the
start2 marker check. Release lets it finish. This puts the same long
track into subsequent pitch, teleport, reverb and echo measurements.
Applying the music_intro_etc fader alone moved pitch from 204/287 to
168/281 and the reverb baseline from 0.207478 to 0.046518. Applying
only the music fader introduced a fifth failure: teleport HF went
from 1.776 to 1.958 with the loud loading track still present.

First isolate the gate in a separate change. In a scratch copy of
`nativetest.c`, call Stop(IMMEDIATE) before Release for `li`, `awi`,
`pi2` and `si3`. This produced 77/1 once, both dry tails zero.
With the candidate music and UI faders, teleport HF fell from 1.554
to 0.083 and both tail tests still passed, but pitch went 154/232
instead of 154/104. Keep the existing seed, log the selected playlist
and modulation draws, and require no unexpected active voices. On
the stopped copy, reducing the rate-fit grid step from 0.01 to
0.00005 gave 12/12 fits (12 distinct, mean 1.02165). At frame
10000 the old grid could miss by 50 samples. The remaining failure
was the potion zero-crossing comparison, which compares a mix of
several different playlist samples. Tap the same selected instrument
at both ends and compare its PCM advance with stock. Keep the current
baselines until the isolated checks are repeatable.

For example, the stock `misc/potion_drink` group walk showed three
PlaylistInstrument pitches: 0.870551, 1.58740 and 0.648420. They
match MUIT semitones -2.4, +8 and -7.5. `glass_potion_small_02`
advanced from 1782 to 12480 over blocks 8 to 32 at constant group
pitch through its key-4 fades. Use those slopes to test MUIT pitch
and fades separately from the fourth clip's randomized rate.

### Full catalogue

Fresh DSP-clock stock render, native before at 95d8dc1 and after
at 9185dbb. All three had 2706 event variants with the expected
bucket count, excluding ten snapshots. No stock row without a
PLAYED callback exceeded 0.002 RMS. Playlist draws and streaming
timing vary. Use isolated renders for individual attributions.

| Verdict | Before | After |
| --- | ---: | ---: |
| Pass | 1019 | 1260 |
| Band | 671 | 648 |
| Envelope | 591 | 366 |
| Tail | 238 | 239 |
| Onset | 49 | 55 |
| Both silent | 104 | 104 |
| Silent FMOD | 34 | 34 |
| Silent native / missing event | 0 | 0 |

Presence counts use callbacks. For the 2181 rows with a stock
callback and RMS above 0.002, native below 0.00001 fell from 3 to
0. The reverse mismatch (stock below 0.00001, native above 0.002)
fell from 57 to 48. Eight player jump defaults now match stock
silence. Peaks at or above 0.8609 fell from 661 to 605 vs 305 stock.
The following counts are RMS ratios on the same 2181 rows:

| Bank | Rows | Under 1/3 before to after | Over 3x before to after |
| --- | ---: | ---: | ---: |
| materials | 125 | 6 to 0 | 12 to 10 |
| ambience | 2 | 0 to 0 | 2 to 2 |
| player | 75 | 1 to 1 | 11 to 8 |
| animals | 853 | 2 to 0 | 53 to 40 |
| ui | 17 | 0 to 0 | 0 to 0 |
| music banks | 225 | 0 to 0 | 202 to 199 |
| projectiles | 617 | 61 to 24 | 88 to 57 |
| misc | 128 | 19 to 4 | 10 to 9 |
| All banks | 2181 | 91 to 31 | 410 to 358 |

Five max-parameter rows still measure below 1% of stock. Each is
audible at other settings. To reproduce, render the event alone,
walk to its Master Bus after two updates and bypass its sends.
Values below are stock mixed RMS and RMS with sends bypassed:

| Bank | Event | Mixed | Bypassed |
| --- | --- | ---: | ---: |
| player.bank | `player/pet` | 0.03396 | 0.000030 |
| misc.bank | `game_effect/blindness/create` | 0.08999 | 0.00593 |
| misc.bank | `game_effect/food_poisoning/create` | 0.04962 | 0.000040 |
| misc.bank | `game_effect/on_fire/create` | 0.09814 | 0.000594 |
| misc.bank | `game_effect/on_fire/game_effect_end` | 0.01310 | 0.00396 |

Next capture the dry fader output and lowpass return separately
from the first block. Compare lowpass alone at 0 and 1 with the
all-max scenario. The blindness gate currently asserts dry
attenuation on the combined mix. Keep that assertion on a dry tap
and add an independent wet measurement before extending the send
to the remaining finite events. Enabling the route everywhere in a
scratch build gave 0.111986 and 0.164616 on that check, a fifth
failure. That broader change was left out.

The default build, gated, banks and banktest results were stable
before and after the committed changes: 100214 functions, zero
stubs, 39/39 gated, 74/78 banks and zero bank errors. The same
four failures were rate fits, potion pitch and the two snapshot
tails. No test assertions changed.

## Pass 24 (2026-12-12, poc/integration): ranked catalogue and shared levels

### Reproduce the ranking

Run from the integration root on this machine:

```console
python3 /private/var/folders/3n/1hf4v54s5f15b1h4k6w642qm0000gn/T/opencode/pass24/rank.py group
```

Full report:
`/private/var/folders/3n/1hf4v54s5f15b1h4k6w642qm0000gn/T/opencode/pass24/group.report.tsv`.
Use a fresh tag instead of `group` to keep the recorded run. Append
`--reuse` after an existing tag to rerank its saved render. The script
and large outputs are temporary local analysis files. The command builds
banktest and the native bench, emits the current bank table, renders the
catalogue and runs `audiobench compare`. Beside the report are the raw
`.tsv`, `.bank.tsv`, `.matrix` and `.run.log`. It needs the sibling
`astra-audio2/f.tsv` (stock WAVWRITER windows cut by master DSP clock)
and `astra-audio2/post.tsv` (pass 23 native). Reusing both fixes the
reference across changes. Stock FMOD was used only in offline probes.

The join requires identical event/variant keys in all three renders and
the matrix: 2,706 rows. Settings 0/1/2 mean default/all max/all midpoint.
Pass and envelope are comparator verdicts across the full set. For levels
require a stock SOUND_PLAYED callback and stock RMS > 0.002 (2,181 rows).
Rank by `20 log10(native RMS / stock RMS)` in both directions. Quiet is
below 1/3, loud above 3x, near below 1%, silent below 0.00001 RMS.
Reverse counts stock below 0.00001 and native above 0.002 across all rows.
The report includes bus, bank, system, setting and parameter cohorts,
top 20 per direction, then every variant with stock, native, change from
pass 23 and verdict. Parameter membership overlaps: the all-max run
cannot identify which parameter caused a difference.

The first ranking reproduced pass 23. Music led by count: 174/191 on
`bus:/music` (+14.91 dB median), 19/21 on `music_intro_etc` (+15.05).
Game SFX had 157 loud and 29 quiet out of 1,911 despite a +0.53 dB
median. Ambient was 5/9 loud (+14.27 dB median); Ui was -1.95 dB.
Max accounted for 172 loud variants versus 100 mid and 86 default.

| Cumulative native change (scratch tag) | Pass | Envelope | Quiet | Loud | Near | Reverse |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Pass 23 (`baseline`) | 1260 | 366 | 31 | 358 | 5 | 48 |
| Music and UI faders (`named`) | 1287 | 351 | 30 | 191 | 5 | 48 |
| Shared compressor (`comp`) | 1273 | 341 | 22 | 168 | 5 | 48 |
| Finite lowpass sends (`wet`) | 1359 | 215 | 25 | 75 | 0 | 48 |
| Parallel tails and source wrap (`lifetime`) | 1376 | 186 | 3 | 75 | 0 | 48 |
| Master DSP (`master`) | 1375 | 187 | 3 | 75 | 0 | 48 |
| Timeline group automation (`timeline`) | 1387 | 177 | 3 | 59 | 0 | 48 |
| One-shot end (`shots`) | 1409 | 146 | 3 | 49 | 0 | 47 |
| Snapshot send identity (`route`) | 1411 | 147 | 4 | 46 | 0 | 47 |
| Ambient return (`ambient`) | 1415 | 145 | 3 | 44 | 0 | 47 |
| Nested instrument gain (`parent`) | 1413 | 146 | 4 | 43 | 0 | 47 |
| Track priority (`markers`) | 1407 | 145 | 2 | 43 | 0 | 47 |
| Delayed one-shots (`delayed`) | 1407 | 144 | 1 | 43 | 0 | 47 |
| Modulated direct samples (`directwait`) | 1404 | 142 | 1 | 43 | 0 | 47 |
| Static playlist pitch (`group`) | 1420 | 139 | 1 | 43 | 0 | 47 |

Silent native stayed at zero. Of 389 old level outliers, 348 moved
inside the limits, 40 stayed loud, one swung from loud to quiet
(`bullet_heavy_fast/create` max) and three crossed outwards:
`misc/potion_drink_empty` default and `player/pick_gold_sand` default
and mid. The median signed error went from +1.04 to +0.39 dB.
Other verdicts moved too: tail 239 to 57, onset 55 to 217, band
648 to 735. Verdicts are exclusive: 139 current onset rows previously
failed tail, two previously passed. Of the band rows, 43 previously
passed. Level agreement alone does not establish timing or tonal parity.

| Cohort | Rows | Quiet before / after | Loud before / after | Final median dB |
| --- | ---: | ---: | ---: | ---: |
| `bus:/music` | 191 | 0 / 0 | 174 / 22 | +0.65 |
| `bus:/music_intro_etc` | 21 | 0 / 0 | 19 / 1 | +0.04 |
| `bus:/game_sfx` | 1911 | 29 / 1 | 157 / 18 | +0.40 |
| `bus:/Ui` | 49 | 2 / 0 | 3 / 2 | +0.04 |
| `bus:/ambient` | 9 | 0 / 0 | 5 / 0 | +0.87 |
| Music banks across buses | 225 | 0 / 0 | 199 / 27 | +0.72 |
| Lowpass max | 535 | 7 / 1 | 106 / 7 | -1.61 |
| Lowpass mid | 671 | 12 / 0 | 26 / 6 | +1.01 |

### Remaining ranked variants at 7a7ca90

The `paced_stock` and `vs_paced_dB` columns use cached `*.paced` spot renders from
`NF_BENCH_PACE=1` on stock. Fast non-real-time streaming can repeat
buffers while decoding catches up. The headline counts keep the fixed
oracle. All 44 fixed-reference outliers were rechecked; 14 still
exceed the factor-three limit. Playlist draws can also change between
captures. The report includes the transition counts, a paced recheck
ranking and both level classifications on every row. The last full
sweep added no new factor-three outlier versus `directwait`.

| Event and setting | Fixed dB | Paced dB |
| --- | ---: | ---: |
| `music/ancient_tracks/01` mid | +34.03 | +0.03 |
| `music/ancient_tracks/03` mid | +32.29 | +1.28 |
| `music/oneshot/dark_02` default | +29.74 | +0.13 |
| `misc/potion_drink` default | +20.90 | +20.86 |
| `misc/potion_drink` mid | +18.51 | +17.08 |
| `music/intro/00_old` max | +15.13 | +11.95 |
| `collision/brick_break` mid | +14.80 | +13.05 |
| `magic_wand/recharging` default | +12.44 | +12.47 |
| `animals/homunculus/damage/projectile` max | +11.87 | +12.52 |
| `player_projectiles/bullet_heavy_fast/create` max | -10.50 | -10.16 |

The next quiet variants are `music/oneshot/tripping_balls_01`
default (-9.37 dB) and `animals/spitmonster/damage/projectile` max
(-8.25 dB), both inside the limit. The game_sfx bus includes
`ancient_tracks`; grouping only by bank would hide that distinction.

### Measurements behind the changes

* Named group faders precede guest volume. After the first change the
  music, intro and UI medians were +0.30, +1.62 and +0.05 dB. Center
  mono feeds use equal power; stereo beds retain both channels.
* Stock `game_sfx` has a linked -38 dB, 6.4:1 compressor with 96 ms
  attack and 200 ms release. A 0.1 right step with 0.001 left gave
  gain 0.174033 on both. Two 0.1 inputs gave 0.129913 even in opposite
  phase. Mix voices first and detect L²+R². Two smoothing stages with
  coefficient `-expm1(-pi/(48*ms))` approximate the measured timing.
  World and master volumes follow detection (`comp` was at unity).
  Over 15 seconds one/two `fire_gas` sources measured 0.118/0.126
  native vs 0.123/0.130 stock and 0.232/0.318 stock bypassed. The
  master has independent channels, the -14 dB DSP bypassed and -5 dB
  active. Honoring the bypass slightly reduced total comparator passes.
* Stock blindness lowpass alone reproduced the all-max effect: RMS
  0.05256 at zero, 0.08999 at one, 0.000084 with the return paused.
  The test pauses the actual return for the original dry thresholds
  and additionally requires the restored wet mix to exceed dry at zero.
  Native test windows measured 0.136545, 0.000224 dry and 0.164308 mixed.
  All five near-silent cases needed the finite pre-fader send.

| Max setting | Stock RMS | Pass 23 | Final native |
| --- | ---: | ---: | ---: |
| `player/pet` | .03846 | .000036 | .04247 |
| `game_effect/blindness/create` | .09549 | .000083 | .08647 |
| `game_effect/food_poisoning/create` | .04504 | .000087 | .08318 |
| `game_effect/on_fire/create` | .09203 | .000058 | .07045 |
| `game_effect/on_fire/game_effect_end` | .01335 | .000019 | .01053 |

* Stock `digger_loop` advanced from PCM 280298 to 320 across a
  512-frame boundary. Trimmed sources wrap to sample zero. Parallel
  `spore_pod` voices ran past their 1632/1440 frame trigger regions.
  Conversely, the short `player/damage/melee` layer ended while the
  other continued. Repeating the shorter one to fill the region gave
  0.0812 RMS vs 0.0121 stock; stopping it gave 0.0208. A 73-frame
  offset on `swapper/create` also hid a one-shot: stock advanced beyond
  PCM 11000 despite a 1440-frame region. Include the offset in its end.
* Timeline volume curves on nested groups reduced `magic_orb/loop`
  from 0.0651 to 0.0120 (stock 0.0091). Preserving enclosing event
  instrument volume reduced `fire_wood_` default from +24.2 to +3.3 dB
  in isolation; `liquid_flow` mid went from +6.6 to -0.7 dB.
* Bypassing the ambient compressor barely changed stock. The
  concentration snapshot instead changed the ambient send from
  0.141254 to 0.028184 (-14 dB). Register full-span snapshots with
  their parent, match the send GUID rather than just its destination,
  and keep the ambient return out of the world reverb input.
  Concentration went from +14.2 dB to within 0.1 dB. Individual
  ambient layer sends are still approximate.
* Correction to the early TRNB census: 307 gated tracks have [1,1],
  one has [0,1]. First match wins in track order. At all-max stock
  loading04 started at 5000 ms; start2 alone still selected 13400.
  Boss arena battle took start1 even at default, skipping 10667 ms
  of lead-in. Native mid RMS went from 0.0164 to 0.0866 against
  0.0864 paced stock. Marker names identify the corresponding start
  parameters in these banks.
* Stock `delayed_spell/create` played a +24 semitone direct clip at
  3.35x with random modulation. Native had discarded the base pitch.
  Applying the modulation on top of it moved default RMS from 0.01392
  to 0.00688 vs 0.00703 stock. Median absolute error for 71 eligible
  variants with modulated direct clip metadata fell from 1.79 to
  1.45 dB. Separately, apply the static MUIT group pitch measured in
  pass 23. Randomized playlist groups and candidate pitch composition
  remain unresolved. The stock gold scatterer had 122 callbacks vs 83
  native at default, so its excess level is not explained by too many
  starts. Bypassing stock multiband EQ gave 0.0344 vs 0.0291 normal,
  still well below 0.0957 native.

### Gates and interpretation

Each runtime class above, including the later parent, marker and
delayed-tail changes, ran `./build/engine build` (100,214 functions,
zero stubs), `nativetest gated` (39/39), `nativetest banks` (74/78)
and banktest (zero errors). Logs in the report directory use the table
tags plus `build.log`, `gated.log`, `banks.log` and `banktest.log`;
`initial` is the original tree and `linked` the post-volume compressor.
The final C and Python tables matched as multisets of 29,535 records
after float32 normalization, including comma-separated values. No
separate 6,887-record reference was identified.
The independent `resume` rerun at `eaea1a6` reproduced all four
`delayed` failures and readings, 39/39 gated, zero bank errors and
the same default build and parity results.

**Same four failed checks, different readings.** Rate fits stayed
0/12. Initial pitch 204/287 became 168/281 after faders and 166/285
after wet routing. Initial reverb 0.207478/0.0744384 became
0.0467675/0.0125372; echo 0.0356453/0.0295456 became
0.00598423/0.0110742. Even the initial tails differed slightly from
the earlier log. Release leaves loading04 playing through these tests,
so its corrected fader changes the measured mix. Stopping released
voices in a scratch harness produced zero dry tails and teleport HF
1.55432 to 0.08321. The checked-in banks sequence retains the four
original assertions. A broader playlist pitch/fade trial swapped a
failure for the randomized-rate check and silenced six variants;
it was excluded. `directwait` and `group` repeated all gates with the
same four failures. Final readings: rate fits 0/12, pitch 155/305,
reverb 0.0463448/0.0125372, echo 0.00598423/0.0110742. A scratch
timeline-playlist fade-only trial on that build changed the gate to
75/78 (pitch 357/223), so it remains outside the branch under the
exact four-failure constraint. No live game or save was used.
Listening in a busy scene remains the owner check.

## Pass 25 (2026-12-12, poc/integration): engineering decision

[Native audio assessment, alternatives and acceptance plan](AUDIO-PASS-25.md).
Keep the native renderer. Measure missing cues in matched scenes first,
then replace lossy event and route representations where the evidence
requires it. This pass reanalysed the saved renders at `eaf62c2`; no
runtime change, new game session or listening result.

## Pass 26 (2026-12-12, poc/integration): no-download proof and sweep plan

[Dependency experiments, licence boundary and ordered implementation units](AUDIO-PASS-26.md).
The default build and a live world start delivered nonzero native output
without the Mac API. The installer is unnecessary for native play. This
review supersedes the Pass 25 estimates and graph-first interpretation.

## Pass 28 (2026-12-12, poc/integration): paired capture detector and first shared fixes

Implements Snoekstim Pass 27 rows 1-3 plus the Pass 26 units that gates
allowed (playlist fades, loop lifecycle, scatter cadence, packaging).
Lowpass, randomized pitch and ambient sends remain open (below). No
owner listening was used to generate any finding; every discrepancy
below was produced by the automated comparator or by offline stock
probes. Scratch tooling (live runner, Lua scene mod, distance probe)
lives in the pass27 scratch directory and is referenced, not shipped:
`/private/var/folders/3n/1hf4v54s5f15b1h4k6w642qm0000gn/T/opencode/pass27/`
(`run_pair.py`, `mod/pass27scene/`, `distprobe.c`).

### Detection method (1a9d96e)

`NOITAFORGE_AUDIO_PAIR=<file>` (runtime/fmod.c, env-gated, zero
records when unset) writes one JSONL stream at the backend boundary:
identical hooks fire for the native backend and for stock FMOD
(`NOITAFORGE_AUDIO=fmod`), covering createInstance, start/stop/release
(with return codes), setParameterByName/ByID, setVolume, setPaused,
set3DAttributes with position, setTimelinePosition, setCallback mask,
getBus (first lookup per path), bus volume/pause, master volume,
setListenerAttributes, System_Set3DSettings arguments, sys_initialize,
and every timeline/sound callback with type and (native only) sample
name/subsound. Each record carries a monotonic `seq`, monotonic
`upd` (Studio_System_Update count, the cross-backend frame proxy),
wall `t`, backend name and the bridge handle. Native-only admission
reasons go to stderr as `[pair-native]` lines from
runtime/fmod_native.c when the same env is set: start_blocked
(cooldown/cap), start_no_child, voice_fail (bank/sample_info/empty/
source_range/decode/cap_all_beds) and start_3d (distance + attenuation
at Start). `poc/fmod-engine/scenediff.py compare STOCK NATIVE
[--bank-table TSV] [--native-log LOG]` joins per event path by start
order (never raw handles), snapshots params/volume/3D/bus state at
each Start, and emits a severity-ranked TSV with first-divergence
classes NO_REQUEST, LOOKUP, REJECTED, NO_CHILD, NO_PCM, STOLEN,
BURIED, ROUTE, LOW_SOLO, GAIN_HOT, PARAM, LOOP_TRUNCATED,
MISSING_CALLBACK, CALLBACK_COUNT, LATE (per-path median-offset
corrected), EXTRA, STUCK, UNKNOWN. `--self-test` injects the seven
brief defect types (dropped start, wrong gain, wrong bus, truncated
loop, missing callback, buried under mix, extra spurious event) into
synthetic paired streams: **7/7 classified correctly**, and both the
identical-handle and renumbered-handle clean controls report zero
rows. With the env unset, gated/banks/banktest readings are
bit-identical to Pass 24 (39/39; 74/78 with the same four readings).

Live paired runs are serialized and pgrep-gated on a cloned game and
a scratch save whose basename is `Nolla_Games_Noita`; the real game
dir and real saves are never touched and no game process is left
running. Scenes are a scratch Lua mod at fixed `WORLD_SEED=123456789`
(actions by game frame, logged to pass27scene.txt): `hall` (mountain
entrance spawn; drop one then five physics_stone_01 props, crate+TNT,
quiet) and `busy` (Underground Jungle teleport, mob waves, fire/TNT).
`NOITAFORGE_KEYS`/`NOITAFORGE_CLICKS` were not needed for actions
(the mod drives by frame) beyond the bootstrap New Game clicks.
Runs taken: bootstrap, hall native+stock, busy native+stock, hall and
busy native post-rolloff. Live guest streams are not world-locked:
combat/physics outcomes drift between backends (player pushed by
falling props in one hall run), so per-path count rows in busy are
inflated by sim divergence; the detector's aggregate classes and the
offline catalogue remain the quantitative lanes. A stock-vs-stock
calibration pair is still owed (below).

### Discrepancies the detector/probes found (named, ranked)

1. **Per-event 3D rolloff was linear for every event.** Census over
   the banks (PAN DSP type 27, vals[11] = FMOD_DSP_PAN_3D_ROLLOFF):
   inverse-tapered 486 events, linear-squared 243, linear 50,
   inverse 15, custom 0, none/2D 172. Stock curves measured offline
   (WAVWRITER_NRT distance probe, scratch `distprobe.c`): linear and
   linear-squared are exact; inverse is `min/d` with distance clamped
   at max (never zeroed); inverse-tapered is `min/d` with a quadratic
   taper over the last quarter of the normalized range (fitted onset
   x=0.75, power 2; residuals <=18% on the clean collision family).
   Native linear was up to +12 dB hot at 100-300 px for the tapered
   family and invisible to the isolated catalogue (bench distance 0).
   The guest calls Set3DSettings(32,16,1); stock Studio events ignore
   distancefactor entirely (probe: factor 0.01..100 identical RMS),
   so native ignoring it was correct and no factor is applied.
2. **Loop-wrap callback duplication:** both-played callback diffs
   242, of which stock-1/native-2 = 167 (loop-marker beds).
3. **Scatter cadence was quantum-bound:** gold played 82 native vs
   ~122 stock at the bench 4096-frame quantum (authored interval
   46-72 ms < 85 ms quantum; deadlines scheduled from now).
4. **Playlist key-4 curves evaluated as pitch, not amplitude**
   (Pass 26 experiment, landed below).
5. **Menu music selection swap (unresolved):** stock starts
   `music/menu/loading02` at upd 1 in both scenes; native starts
   `loading05` (bootstrap: `loading06`). TRNB/parameter selection
   differs before any gameplay. Nobody had reported this.
6. **Busy-scene contention semantics:** native log shows
   voice_fail cap_all_beds (STOLEN class, 38 paths in busy) and
   native PLAYED callbacks 7434 vs stock 4239 in busy - stock
   virtualizes under load without firing the same callbacks. Open.
7. Hall-only NO_REQUEST rows (new_biome/create, step_gravel/wood,
   bomb/create, item_equipped) track sim drift (player/footstep
   divergence), not bridge losses: the same paths are requested by
   the guest in both modes when the sim reaches them.

### Stalactite acceptance case: verdict

The mandatory case does **not** reproduce as a bridge loss in the
hall scene: stock and native both request `event:/collision/rock`
(74 vs 77 starts, 158 vs 161 PLAYED, intensity/size snapshots match:
intensity binary 0/1, size ~0.1-0.2). What is proven instead:

- The event's in-game gain was wrong at every distance 20-350 px
  (linear vs inverse-tapered, up to +12 dB hot) - the isolated
  catalogue passes it at all settings precisely because the bench
  sits at distance 0 where all curves are unity.
- Beyond the authored max (350 px) both backends are silent by
  design (stock probe: RMS exactly 0 at >=350). Native start_3d logs
  show many hall impacts at 400-1000 px with att=0 in native; stock
  is equally silent there. If the owner's stalactites land beyond
  350 px, that is `stock silent`, not a native defect.
- Below 350 px native was *louder* than stock, so distance law alone
  cannot explain inaudibility at close range; and the stone-drop
  hall scene does not trigger the specific material-body path
  (`rock_static_intro_breakable` -> `rock_static_box2d` conversion,
  verified in data.wak: child of ice_static, wall/solid overridden
  to rock, event inherited absent so the fallback is collision/rock;
  fracture candidate `materials/ice_cracked` also starts and plays
  in both modes in hall). The acceptance case therefore stays
  **open**: reproduced as a wrong-gain shared defect and fixed
  (below), not reproduced as missing requests. Closing it needs a
  mod action that actually breaks the formation (digging/shooting
  the ceiling cells), which the drop-based stress control does not.

Fix evidence (two scenes): offline stock probe curve vs native
attenuation after the fix - hall native log att at dist~270 is
0.067 (stock probe 0.059; pre-fix linear was 0.242) and at dist~320
is 0.0078 (probe 0.0078); busy native post-fix runs clean with the
same law in its start_3d log. Catalogue is bench-neutral by
construction (distance 0) and stayed 1420-1421 passes.

### Fixes landed (one logical change per commit, gates each time)

Gates on every unit: `./build/engine build` no argument (100,214
functions, 0 stubs), `nativetest gated` 39/39, banktest err=0, and
banks with no new failure identities. Catalogue = `rank.py <tag>`
full renders against the frozen stock reference (2706 keys).

| Commit | Change | Catalogue before -> after | Banks |
| --- | --- | --- | --- |
| 1a9d96e | Pair capture + scenediff (detector) | unchanged (instrumentation off: identical readings) | 74/78 known four |
| 11697e5 | Per-event PAN rolloff (emit fld 11 in both C/Python emitters; native render + steal estimate + pair log) | 1420 -> 1421 (first render 1415, band-flip variance; extremes 43 hot + 1 quiet, extra 47) | 74/78 same four readings |
| 7de67cb | Playlist key-4 curves as amplitude fades (one line) | 1421 -> 1435, extremes 44 -> 39, extra 47 | **75/78**: pitch sweep passes genuinely (357/301); modb1/reverb/echo remain |
| 56146c1 | Loop lifecycle: continuous voices retained across wraps (shift/extend window, phase restart when consumed), one-shots re-enter | 1435 -> 1432 (variance), extremes 39; callback diffs **242 -> 130**, stock1/native2 **167 -> 8** | 75/78 same three |
| ebf96b6 | Scatter deadlines accumulate with catch-up expiries | 1432 -> **1441**, extremes 39 -> 41 (two SCATDEF hot rows flipped by correct counts: prebattle var0, gold var1; still <=44 floor) | 75/78 same three |
| 2ee5419 | Packaging: wizard verifies SDL rewrite (status + re-otool, fails closed); launcher never auto-selects bundled FMOD | n/a (swift builds; rewrite verified on a disposable binary) | 75/78 |

Emitter parity after the rolloff field: C and Python EVENT records
966/966 identical after float32 normalization; full tables 29,536
lines both. Playlist-fade regressions vs the rolloff render: gained
26, lost 12 - five lost rows are band-threshold flips at essentially
unchanged RMS (frog_big/death1, wraith_glowing/shoot2,
player/damage/melee2, trap_fire/create1, megalaser_beam/bounce2),
seven are genuine fade-applied level/spectrum moves
(boss_centipede damage rows, fireskull/death, explosions/moving_fast,
potion_drink_empty1). Net passes and extremes meet the Pass 27
row-6 targets (>=1430, <=39) with the pitch check genuinely fixed.
Other-session packaging commits on this branch: fb7134f (dual-path
spec), ea6c089 (launcher/bundle collision), bcc476f (otool tab trim);
package_app.sh already bundles zero FMOD dylibs in both layouts.

### Kill-criterion verdict: continue native

Detection works: it produced reliable fault classification (7/7 +
clean controls) and found real shared discrepancies nobody had
reported - most importantly the per-event rolloff family (744 of 794
3D events wrong in-game, invisible to the isolated catalogue) and
the menu-music selection swap. Four shared corrections landed and
held every existing gate, with the rolloff correction proven against
stock measurements in two live scenes. That meets the Pass 27
continue condition (a real discrepancy found, a shared correction
surviving a held-out scene). It is not a completion claim: the
stalactite material-body path itself is still not reproduced, and
the units below remain. Pivot to an authorized-FMOD route remains
an owner/licence decision (Pass 26/27); nothing in this sprint's
evidence justifies abandoning the native path.

### Remaining, ranked

1. **Lowpass/bus tone** (Pass 27 row 7): 163/164 max-lowpass rows
   carry excess HF energy with matched counts; ordered BEFB/SEFB
   send taps and per-route state. Largest known catalogue class.
2. **Scatter gain** (row 9): gold RMS still ~3.5x stock despite
   correct cadence; per-child gain/send owner unresolved.
3. **Randomized pitch composition** (row 8): banks modb1 rate fits
   still 0/12 (the remaining bank failure with a clear target);
   group/candidate pitch, combine units, draw lifetime.
4. **Busy contention semantics** (row 11): voice-cap stealing vs
   stock virtualization; native PLAYED counts under load diverge
   (7434 vs 4239 in busy). Needs identical-call replay at 32/64/96
   voices, not live sims.
5. **Ambient sends/snapshots** (row 10): ambient band 6/10,
   reverb/echo tail bank failures (readings base=0.0460782
   snap=0.0125372; base=0.00598423 snap=0.0110742).
6. **Menu TRNB selection**: loading02 (stock) vs loading05/06
   (native) at upd 1 in every captured run.
7. **Stalactite formation action**: a mod that breaks
   rock_static_intro_breakable cells (not stone drops) to close the
   acceptance case; plus a stock-vs-stock calibration pair to bound
   live sim drift in the detector.
8. Inverse-tapered fit residuals (<=18% on collision family;
   Distance-parameter-gated events confound the stock probe and
   already flow through native param ctrls separately).

## Pass 29 (2026-12-12, poc/integration): dual-path mirror implementation

[AUDIO-PASS-28-DUALPATH.md](AUDIO-PASS-28-DUALPATH.md) implementation
status carries the full design record. Summary: sequential paired
capture (Pass 28) remains the release check for guest requests that
never reach the bridge; the simultaneous mirror is the dev-only
diagnostic for exact call identity. Landed: committed
`poc/fmod-engine/dualprobe.c` harness (51-symbol stock/native driver,
CLASS lines, rock MATCH 3/3, assassin PLAYED divergence now resolved
by the Pass 28 loop fix with residual ~120 ms timeline drift,
WAV level tap detecting a planted -6 dB native attenuation as
LEVEL_DIVERGENCE -7.82 dB at equal PLAYED counts), and the
env-gated bridge mirror in runtime/fmod.c (NOITAFORGE_AUDIO_DUAL=1,
handle maps, shadow recorders, anchored DSP-clock watermarks,
first-divergence FREEZE). Live catches in the scratch scenes:
lukki/limb_attach admitted by native but START_FAILED by the stock
shadow at lag 0 (busy), and explosion played twice by stock primary
with zero native-shadow PLAYED (hall, stock-primary direction) -
the latter corroborates the sequential detector's explosion
NO_CHILD row simultaneously. Gates unchanged with dual off
(39/39 gated, 75/78 banks known three, banktest err=0). Remaining:
node-by-node live DSP graph diff, identical-call replay
adjudication of the limb_attach freeze, native explosion sheet
crossing fix, timeline rate composition drift.

## Pass 30 (2026-12-13, poc/integration): remaining ranked units

Catalogue trajectory this sprint: **1441 -> 1905 passes** (render
variance +-5), extremes 41 -> 38, band verdicts 724 -> 253, banks
75/78 -> 76/78. All scratch probes below live in the pass27 scratch
dir (`lpprobe.c`, `lps.c`, `lpstock.c`, `distprobe.c`/`expsize.c`,
`burstprobe.c`, `stockrate.c`, `dualprobe` outputs), referenced here
only. Live runs were pgrep-gated, serialized, scratch-save only; none
left running.

### Unit 0: stock-vs-stock calibration (noise floor)

Second stock runs of both scenes, same script/seed. Hall
stock-vs-stock: 61 detector rows (NO_REQUEST 29 mostly count
drift, BURIED 4, CALLBACK_COUNT 9, LATE 18) vs hall stock-vs-native
76 post-fix - native is at the calibration floor in hall. Busy
stock-vs-stock: **302 rows** (NO_REQUEST 31, EXTRA 22, BURIED 26,
LOOP_TRUNCATED 24, CALLBACK_COUNT 40, LATE 151) vs busy
stock-vs-native 371 pre-fix - i.e. most busy-row inflation is sim
drift, and live busy streams cannot adjudicate audio defects below
that floor. Identical-call lanes (bench catalogue, dual mirror)
remain the quantitative evidence in busy conditions. Start/played
totals also drift stock-vs-stock (hall 520/903 vs 306/579 starts/
played): the sim itself is not frame-deterministic across runs in
this harness (wall-paced physics substeps), independent of backend.

### Unit 1: lowpass (2428bc4) - largest class closed

Stock LOWPASS_SIMPLE measured directly (tone bursts at fc 500/1500/
4000 through a stock channel group, scratch lpstock): **two cascaded
RC one-poles**, a = 2*pi*fc/(2*pi*fc+fs), matching within 0.3% at
fc=4000. Native used a single exponential pole. Also proven by
oracle pause probes: the bus:/lowpass return feeds bus:/game_sfx,
so wet sends now enter the pre-compressor sum in native (they
bypassed comp+makeup). Catalogue 1441 -> 1849; the Pass 26 cohort
(164 sole-lowpass paths, pass/band/pass) recovers **149/164 at var1**
(playlist 117/132, non-playlist 32/32; targets were 90/132 and
24/32), median var1 band ratio 2.84 -> 1.10. Banks stayed 75/78:
the busctrl check that initially flipped under the correct filter
shape passes again once wet is routed through the compressor
(mixed 0.1849 > dry0 0.1339 in the test window). Reverse-extra goes
47 -> 48 on one row: projectiles/minigun/destroy var2 native RMS
0.00207 vs stock 0.0 - the frozen stock render never PLAYED that
path (Pass 27 coverage audit lists it), so the row is a stock-bench
artifact crossing the 0.002 threshold by 3.5%, documented rather
than hidden. Residual: wet level at var1 still ~-2.2 dB median vs
stock (event-dependent +-3 dB staging, Pass 20 dry-curve class).

### Unit 2: randomized pitch composition (09208a0)

Stock envelope fits on 16 open_mouth starts (scratch stockrate)
center at the composed rate base(-8 st) x draw[0.8,1.2] (~0.56-0.63),
proving WAIT base pitch composes multiplicatively for group+modb1
clips; native dropped base_rate exactly there. Fix: base_rate for
all layer-0 timeline clips. Catalogue 1849 -> 1901, extremes 36.
The banks modb1 correlation CHECK still fails (4/12 now, was 0/12):
envelope fits confirm the rendered rates are correct (composed
range, mean 0.67 with wide-window fits), but waveform correlation
through the full chain (AHDSR/comp gain riding, leaked beds) stays
below the 0.85 bar on most iterations - the Pass 9b unresolved
measurement limit, now with the cause narrowed to gain-envelope
modulation plus suite-state bleed. Harness fixes landed with it:
leaked loading04/air_whoosh/explosion voices stopped in their own
tests, which makes the **reverb and echo tail checks pass genuinely**
(clean base windows: base=0, snap=0.00071 / 0.00993 readings as
printed), taking banks to 76/78 with only the modb1 block failing
(corr + one spurious range fit at iter9). Fit scan widened to the
stock-measured composed range with zoom refinement; thresholds
unchanged.

### Unit 4 (landed early, shared with unit 3): scatter child gain (30da265)

Dualprobe LEVEL on pick_gold_sand: native +10.93 dB hot at equal
played counts (75/74). Cause: the SPIT scatterer parent gain
(f80=+10 dB for gold) was being summed into every spawned child's
clip gain; stock does not apply it to spawned children. Both
emitters now exclude the parent gain for scatter candidates only
(MUIT/sheet parent gains unchanged, Pass 21). Gold LEVEL becomes
-0.29 dB; bench RMS matches stock at all variants (.0295/.0029/
.0261 vs .0267/.0030/.0258). Ambience scatterers flip the other way
(their SPIT gains are negative): ambience var1/var2 become new hot
extremes - ambience excess is sheet-bed staging (below), not
scatter children. Catalogue 1901 -> 1903, extremes 38.

### Unit 8a (pulled forward by owner ear-test): sheet sub-layer restoration (915916e, 49cc65e)

Owner ear-test today: "pretty good", missing sounds, named example
a blob explosion that did not go off. Root cause found for the
explosion class (corroborated by sequential NO_CHILD, the Pass 29
dual freeze on event:/explosion, and now the ear): the emitters
dropped nested sheet sub-layers (explosion layers 3/4, sample38/45)
bank-wide (+6 clips restored) because seeded EVIB values from a
parent sheet (size=0 seed) were wrongly applied to ancestor
conditions in both emitters. Native also auto-stopped sheet-only
instances on the first update when no layer had spawned yet, and
treated the shared automatic Distance condition as pass-by-unknown
(stock evaluates it against listener distance). Fixes: seeded
scope per cond level in both emitters (parity exact, 3716 CLIP
records), shared automatic-param Distance evaluation in native
cond checks, ever-voiced gate on sheet auto-stop, and the measured
cascaded-RC law applied to snapshot LP too (49cc65e). Evidence:
dualprobe explosion played counts MATCH stock at sizes
0/5/20/45/60/100/200 (was native 0 at 40-65, 1 vs 2 at 70-150);
hall live native now plays the explosion (was instant STOPPED,
played=0). Catalogue 1903 -> 1904 -> 1905. Blob correlation:
animals/blob/death itself is a healthy playlist event in bench
(matched counts/RMS), so the owner's blob explosion most plausibly
was the event:/explosion sheet class at mid sizes (blob/TNT/box
explosions in-game use sizes 20-100 where native was silent) -
same class, now fixed. A busy voice-steal cause cannot be excluded
for that specific listen but is not needed to explain it.

### Unit 3 remainder: ambient beds (documented residual)

Tails pass (above). Remaining ambience excess is sheet-bed gain
staging, measured: dualprobe ambience temple=1 LEVEL delta +4.23 dB
(stock-spot beds), bench var1 RMS 5.8x stock after the SPIT fix
(scatter children now louder per the shared rule; beds dominate).
Per-layer ambient return gains at max biome params are the open
item; no contained shared rule was isolated this sprint.

### Unit 5: menu TRNB selection - not a defect

Loading track picks vary run-to-run within both backends (stock
02/06/02/04, native 05/05/05/03 across hall/busy/calibration runs);
the guest-side choice is timing/RNG-dependent. No code change.

### Unit 6: stalactite formation action - verdict

Hall scene extended with a digging-bolt fan at the ceiling plus
propane tank (scratch mod). Both engines fire
collision/rock impacts (stock 53 starts/113 played; native 95/206,
counts drift-sensitive) and ice_cracked in both. Native gains
follow the measured tapered law (e.g. dist 331 att 0.0030, dist 134
att 0.149). Impacts beyond the authored 350 px max are silent in
both engines (stock probe). No missing-request/admission/child
defect found on this path; the owner's stalactite inaudibility is
consistent with far impacts being stock-silent too, and any
close-range residue is the already-fixed rolloff/sheet classes.
Case closed as: no native defect beyond fixed classes.

### Unit 7: contention semantics - adjudicated, replay driver sketched

Identical-call burst probe (scratch burstprobe): limb_attach
(max 2, steal-quietest, cooldown 140 ms) starts at DSP targets
0/50/100/137.5/140/150/300/600 ms on both engines agree everywhere
except inside a ~12 ms clock-boundary window at 137.5-140 ms
(native DSP_SEC lags rendered frames by one update step). The
Pass 29 freeze was that race, not a semantics gap. Busy-scene
PLAYED-count divergence (native cap-steal oldest-finite vs stock
virtualization) remains measured only through drift-dominated live
streams; a 32/64/96-voice identical-call replay (burstprobe
skeleton + long beds) is the sketched next step, not landed.

### Round-2 kill criterion: continue native, converging

Evidence since Pass 28: catalogue 1441 -> 1905 passes, band class
724 -> 253, extremes 44 -> 38, banks 74/78 -> 76/78 with pitch and
both tails genuinely passing, callback diffs 242 -> 130. Every
landed unit was measured against stock (filter law at 3 cutoffs,
composed pitch distributions, SPIT gain at -0.29 dB, sheet gating
at 7 sizes x distances, velvet-rope pause probes) and held all
gates. Honest remaining gap to a full FMOD replacement: ambient
sheet-bed staging (ambience var1/var2 hot), wet/dry staging
residuals ~+-2-3 dB on lowpass events, modb1 waveform-fit limit,
busy contention/virtualization semantics, music transition/TRNB
timing (row 12, conditional), and the unmeasured assassin timeline
drift post-pitch-fix. Ear readiness: objective gates are green at
catalogue level; recommend owner re-listen on this build (the
named blob-explosion class is fixed) followed by the Pass 27 blind
A/B before any release claim. Pivot to authorized FMOD remains an
owner/licence decision; nothing here argues native is stuck.

### Queued next (not started)

Custom settings engine-selection surface (backend Native/FMOD,
graphics GL/Metal, persistence via launcher/script env precedence,
FMOD selectable only when detected loadable 2.01.x/arm64, fail-closed
to native, bundles stay native-only) is queued behind Astra's Q4
runtime/settings consultation verdict, to be delivered explicitly
by the coordinator after this sprint. Not started here.

## Pass 32 (2026-12-13, poc/integration): persistent launch choices

Astra Pass 31 s4 implemented (commits 9d7c0db, 74552ea, 165d1a5,
f6af500, 653c64a). Shared literal settings resolver
(`tools/settings_resolver.swift`, compiled into Setup/wizard/launcher):
`~/Library/Application Support/noitaforge/settings`, allowlisted
`NOITAFORGE_AUDIO=native|fmod` and `NOITAFORGE_GL=gl|metal` only, last
valid duplicate wins, invalid lines ignored+logged, atomic replace,
unrelated lines preserved, Reset removes both keys, write failure
returns false and the Setup UI reverts. Resolver precedence per key:
original process env > saved > native/gl defaults; stub stays env-only.
Backend keys are excluded from the launcher generic settings/baked-env
loops (the baked-overwrite bug), and resolution re-runs immediately
before game launch with effective/source/path logged to the game log
(launcher) or stderr (raw runner).

FMOD probe (`tools/fmodprobe.c` + shared `FMODProbe`): both dylibs
readable, arm64 in both, disposable helper loads Core-then-Studio
RTLD_NOW|RTLD_GLOBAL, resolves the runtime API, queries
FMOD_System_GetVersion on a smoke-created Studio system and requires
the 2.01xx line, then create/release. Exit codes distinguish dlopen /
missing-symbol / version / create failures; timeout/crash rejected.
Wizard `installFmod` was factored onto it: staged copy validated
before swap replaces a working pair, and `stepSound`'s file-presence
shortcut is replaced by the probe. Candidate order per s4.2 with
NOITAFORGE_FMOD pinning exactly one dir; the exact validated dir is
passed to the child, dirs are never combined. The probe helper ships
in the packaged pipeline (`build/native/fmodprobe` via
`tools/build_setup_gui.sh` and `tools/package_app.sh`); distributed
bundles still contain zero FMOD dylibs (package_app fmod=no; the
wizard's local-install copy of the owner's own libs is separate).

Runtime race closed in `runtime/fmod.c`: saved FMOD arrives as
`NOITAFORGE_AUDIO_SOFT=fmod` with NOITAFORGE_AUDIO unset (explicit
env overrides clear it). The soft path populates a temporary API
table and publishes only on complete success; failure logs and
selects FMOD_NATIVE_SKELETON before any exit(2)/stub path, with
NOITAFORGE_NATIVE_AUDIO_OUT=1 set by launcher/raw for soft requests
unless overridden. The misleading native "(silent...)" log wording
is fixed. Tables are never switched after handles escape (dual_init
uses the same temp-publish helper).

Child env: Setup Play forwards only original override keys via
NSWorkspace.OpenConfiguration when present (plain open otherwise);
`tools/noitaforge.sh run` installed path forwards overrides via
`open --env` and lets the installed launcher read settings fresh;
the raw path runs the same resolver (shell mirror of the Swift
logic) with probe, soft-request export and AUHAL-out for native and
soft requests. Bench binaries stay env-only.

Acceptance (scratch bundle + temp HOME, cloned game, pgrep-gated,
serialized): absent settings -> native/default + AUHAL (launcher);
saved fmod+metal with valid libs -> soft FMOD active, metal frame
(launcher); saved fmod with libs removed -> "FMOD unavailable:
missing libfmod.dylib. Using Native", audible native, no exit(2),
rc=0 (launcher); env NOITAFORGE_AUDIO=native over saved fmod ->
effective=native source=environment (launcher); raw saved fmod via
pipeline probe -> FMOD active; raw saved fmod without libs -> native
fallback + AUHAL; raw env override -> native; malformed lines
(bogus duplicates) ignored+logged with last-valid-wins in raw and in
the Swift parser; write path preserves unrelated lines, Reset strips
both keys, read-only settings file -> write returns false (UI revert
path). Probe negatives: missing half, truncated dylib (dlopen fail),
wrong-arch pair (rejected), explicit bad dir (exit 2, no
substitution). Removal-between-probe-and-load is covered by the
runtime soft-fallback test (bad NOITAFORGE_FMOD dir with SOFT=fmod:
warns, boots native, rc=0). Gates: engine build 100,214/0 stubs,
nativetest gated 39/39, banks 76/78 (modb1 block only, unchanged),
banktest err=0. One unrelated quit-path `_purecall` appeared in the
launcher FMOD+Metal run output; quit action fired and the run is
otherwise unaffected - noted, not settings-related.

## Pass 33 (2026-12-13, poc/integration): boundary contract, checkpoint, pilot

Astra Pass 31 s2 executed on the identical-call lane. Scratch tooling
in the pass27 dir: `manifest33.py` (manifest generator),
`manifest33.tsv` (frozen denominator), `pilot33.py`/`pilot33.tsv`
(pilot runner/results). Deliberately no Cartesian grid.

### Manifest (frozen denominator: 4,730 planned cells)

Derived from the banktest TSV (966 EVENT rows): 956 events + 10
snapshots; 794 spatial events (max_dist > 0) - exactly Astra's
sizing. Tiers: A reachability 956x2 = 1,912; B distance 794x2 =
1,588 (87.5% of min-to-max interval + just beyond max); C snapshots
10x2 = 20; D contention 8 sentinels x 32/64/96 x 2 mixes = 48;
E named controls 8. Base = 3,576. Condition edges: 222 distinct
(event, conditioned branch, control, lo..hi) tuples over 4 cond
params (Distance/intensity/send1/size) yield 1,154 predecessor/
exact/successor cells (Tier X). Automated-control crossing traces
(2,418 CTRL rows) and per-policy cap+1/cooldown bursts (65 distinct
admission tuples) are counted axes; their cells are generated
around reproduced classes, not enumerated in the base manifest.

### Checkpoint controls (mandatory, before expansion)

dualprobe extensions landed first (1fddad0, 3f068b4): distance
placement, burst instances, snapshot pair mode, steps override,
planted missing-emission control. Controls against the repaired
detector:

- Clean rock (realtime): MATCH played 3/3. Clean explosion size 45
  (NRT): MATCH, LEVEL -0.35 dB - the Pass 30 sheet class stays
  recovered at the formerly silent mid size.
- Planted -6 dB (native shadow gain): LEVEL_DIVERGENCE -7.67 dB at
  equal PLAYED counts. Detected.
- Planted missing emission (native never started): first attempt
  FAILED to detect - two detector holes found and repaired:
  (1) LEVEL reported delta_db=+0.00 when one side was silent
  (reverse silence masked); now +/-99 dB divergence. (2) Stopping
  the native shadow after Start is too late because SOUND_PLAYED
  fires during Start/Update on both sides; the plant now never
  starts the shadow. After repair: CALLBACK_COUNT_DIVERGENCE
  (played 1/0) + LEVEL_DIVERGENCE, exit 10. Repairing the detector
  before expanding coverage did exactly its job.

### Stratified pilot executed (21 identical-call cells)

Tier B: rock at 87.5% (308.75 px) LEVEL -1.59 dB MATCH; beyond max
(351 px) both RMS exactly 0, MATCH - stock silence past authored
max confirmed, native agrees. Tier E/X explosion: sizes
0/5/20/60/100/200 + edges 5.999/6/6.001/69.993/70/70.007 - gating
edges agree on both engines at every threshold (counts 3/3 -> 2/2
across size 6; 1/1 -> 2/2 across 70; sizes 60-200 within 1.7 dB).
Tier D: bursts of 32 (rock/explosion/assassin) and 64 (rock) -
PLAYED counts exact on both sides (96/96, 192/192, 32/32), LEVEL
within 2.5 dB. Same-event contention semantics do NOT diverge at
32/64 on the identical-call lane. Tier C: rock + music_duck
snapshot MATCH -2.54 dB; ambience(temple=1) + cave snapshot
DIVERGES: LEVEL +4.22 dB and PLAYED 15/14 from frame 130,048 -
the ambient-bed class now reproduced on the identical-call lane
(henceforth callable without live drift). Assassin remeasure:
NRT deterministic lane pos delta 0 (burst32); realtime lane shows
growing raw position disagreement (124 ms at step 100, ~478 ms
near wrap) - a poll-clock harness artifact (updates advance by
wall cadence in realtime NOSOUND), invalid per s2 lag rule; the
deterministic lane is clean, so no timeline-rate defect stands.

### Divergence classes found

1. Sheet-layer small-size LEVEL staging (explosion): counts exact,
   levels off -5.05 dB at size 5, -6.07/-7.41 dB at 6/8, +3.63 dB
   at 20, inside-contract from 30 up. Fine sweep (sizes
   0..200): native RMS sits on flat plateaus per layer-set
   (0.0083 at 4-6, 0.0239 at 10-16, 0.0568 at 70-188) while stock
   varies continuously (0.012 -> 0.017 -> 0.027 -> 0.037 -> 0.045
   -> 0.049...). Stock applies a continuous size-driven gain that
   native does not reproduce; gating/admission are exact, only
   the gain staging curve is missing. Locus narrowed: explosion
   sheet clips own only pitch/modb PROPs (no key-0 gain ctrls) and
   sheet masters own almost no PROP rows in the table at all
   (layer 6 master: one key-1 PROP), so the continuous gain rides
   the bus chain (GBUSNEST/CTRO key-0 controllers above the sheet
   clips) - emitter chain-walk tracing is the next unit, not a
   blind patch.
2. Ambient sheet beds: +4.22 dB identical-call with snapshot,
   matching the Pass 30 temple measurement (+4.23 dB). Same
   bus/sheet staging family as class 1, larger magnitude.
3. Non-findings (closed by pilot): beyond-max distance silence,
   sheet gating edges, same-event burst admission at 32/64,
   snapshot engage/release over a transient source, assassin
   timeline rate.

### Step 3 stop rule: tripped, documented

Correction budget spent on measurement, not a blind gain patch:
the only reproduced classes (1, 2) share the sheet/bus gain-chain
locus, whose fix requires emitter chain tracing + C/Python parity +
full catalogue cycle - a dedicated unit beyond this budget, with
catalogue-wide blast radius (every sheet event). Per Astra s5,
broad tuning stops here: no shared class is claimed closed on
held-out cells this pass, no foreground-regression risk taken.
Next unit when resumed: trace GBUS-chain key-0 ctrls for sheet
clips in both emitters (explosion sizes 2..30 as the held-out
witness set; ambience temple bed as second witness), parity exact,
then frozen rerank.

## Pass 34 (2026-12-13, poc/integration): qualification prep and scorecard

Astra Pass 31 s3 scorecard on the current candidate (HEAD after
Passes 32-33; no native runtime changes since the snapshot-LP unit,
so frozen evidence carries). Frozen catalogue reranked this pass
(tag `pass33` via the pass24 scratch renderer): **1,904 passes** /
2,706 keys (band 253, onset 217, envelope 135, both-silent 104,
tail 59, extra 48, hot 36, silent-fmod 34, quiet 2), inside the
1,905 +/-5 render-variance band and above the raised 1,900 floor.

| Gate (s3) | Score | Verdict |
|---|---|---|
| Frozen catalogue >=1,900, no unexplained foreground regression | 1,904 pass (count green); 801 non-passes classified by verdict class in the frozen report | Count PASS, classification open |
| Absolute dB p95 <=6 mutually audible; <=10 repeatable factor-three extremes; zero unexplained reverse/masked cues | 38 raw extremes (36 hot + 2 quiet); repeatable subset not yet re-measured with paced repeats; p95 not computed from frozen artifacts this pass; temple bed +4.22 dB and explosion small-size staging are known >3 dB identical-call divergences (Pass 33) | RED / open |
| Replay 100% accounted, zero invalid/unresolved required cells | Denominator frozen: 4,730 planned (3,576 base + 1,154 edges). Executed: frozen catalogue (Tier A evidence, 2,706 keys both backends), checkpoint controls (4), stratified pilot (21 identical-call cells: B/E/X/C/D tiers + assassin). Remaining ~1,976 base cells + most edges unresolved | RED / blocked |
| Live calibrated scenes (hall/busy/held-out, 3 matched runs) | Pass 30 calibration stands (hall stock/stock 61 vs stock/native 76; busy 302 vs 371 pre-fix); no complete post-fix three-scene set rerun this pass | Open |
| nativetest gated 39/39; banktest err=0; banks 78/78 | 39/39 pass; err=0 pass; banks 76/78 (only modb1 corr/range block fails, envelope rates correct) | FAIL (modb1) |
| Owner blind A/B + normal play | Pairs prepared (below); owner verdict outstanding 0/4 | Open |

### Blind A/B pair preparation (not an owner verdict)

Four trimmed, common-length, level-unmodified pairs recorded in the
scratch `ab/` dir (stock side via dualprobe NRT WAV tap, native side
via scratch `natwav.c` offline render, both 48 kHz stereo):
impact (`collision/rock`), explosion size 45, blob death, gold
pickup. A/B assignment randomized (seed 20261213); the key lives
only in scratch `ab/KEY.txt`, never in filenames. Protocol for the
owner: listen to A then B per pair at identical playback gain, say
which (if either) sounds wrong/synthetic/missing, and whether the
difference would matter in play; no fault inventory is shown.
Transition and pause/resume pairs are NOT prepared: they need
scripted live-session capture pairs, recorded here as the blocker.
Note the blob pair carries a draw-variance level difference
(playlist draws differ by backend RNG), so a level-only preference
there is not a staging verdict.

### Artifacts

Distributed bundles contain zero FMOD dylibs by construction
(`package_app.sh`: FMOD never copied, pipeline rsync excludes
`build/`); the FMOD probe helper (`fmodprobe`) ships in the
pipeline so the saved-FMOD escape hatch validates before launch.
No bundle/DMG build was run this pass; the claim is code-level.

### Qualification verdict: STOPPED, preview label stays

Native-only qualification did not pass: extremes, replay
completeness, modb1, live post-fix set and blind A/B gates are red
or open, and the Step 3 stop rule tripped (Pass 33: sheet/bus
gain-chain classes reproduced with locus narrowed to emitter
bus-chain tracing, no contained fix landed in budget). What the
owner gets now: native-default preview at catalogue 1,904 with the
settings escape hatch (Pass 32: validated owner-supplied FMOD,
audible native fallback, both graphics choices), bookended by the
explosion-class fix. Remaining in evidence order: (1) emitter
bus-chain gain tracing for sheet clips (explosion sizes 2..30 +
ambience temple witnesses, parity + frozen rerank), (2) full
3,576-cell replay execution on the batch lane, (3) modb1 oracle
replacement validated against stock + planted wrong rates,
(4) post-fix calibrated live set, (5) owner blind A/B using the
prepared pairs plus live transition/pause pairs. Promoting beyond
preview requires every gate above green on one candidate.

## Pass 35 (2026-12-13, poc/integration): sheet-gain tracing - GBUS hypothesis disproven

Root-cause tracing for the Pass 33 classes (explosion small-size
LEVEL staging; ambience temple +4.22 dB), held-out witnesses:
explosion sizes 2..30 sweep + ambience temple dualprobe. Scratch
probes (pass27 dir): `tlprobe.c` (bank timeline dump via fmodbank
internals), `expgain.c` (stock channel-group walk), `dualdbg.c`
(name-printing copy of dualprobe), `paramid.c`, `natwav` debug runs.

### What was ruled out (measured, not inferred)

- GBUS chain gains are CORRECT. The shared size curve on every
  explosion clip (CTRL 198c891a, knots -42@0 / -28.5@2.46 /
  -28.25@15.6 / -27.5@32.8 dB, input = size param confirmed via
  spooky param-id 6b628dcb/40c70c03) is applied by native
  (instrumented sheet_update: cg=0.0224783 at size 8) and stock
  Group Bus volume at size 8 is exactly 0.0224783. Per-clip
  products also match: stock nested master MBUS 1.58489 x
  subgroups 1.12202 / 0.237137 = 0.03996 / 0.008445 vs native
  cg x CLIPPAIR (+5 dB / -8.5 dB) = 0.0400 / 0.00845 for the two
  layer-6 clips. Same equality spot-checked at sizes 20/45
  (stock group volumes 0.024784 / 0.028184).
- Sheet gating, admission, PLAYED counts, and master timeline
  positions are exact: tlprobe shows every explosion sheet-master
  clip at pos=0 in the banks (the emitter's offset-0 flattening in
  emit_sheet_walk loses nothing for this event), and Pass 33
  verified gating edges at sizes 6 and 70 on both engines.
- Explosion sheet clips/masters own almost no key-0 PROP ctrls
  (verified in TSV): the continuous stock variation with size is
  therefore NOT a missing gain curve in the emitter table.

### What remains (inside-clip rendering)

With gains, counts, positions and bus volumes all equal, stock
and native still differ at size 8 by -7.41 dB whole-render:
attack bucket RMS stock 0.1035 vs native 0.0369 (~2.5x from the
first 100 ms, roughly uniform across buckets), stock envelope
decays slower with a 300 ms bump (0.0249 > 0.0218 at 200 ms),
waveform correlation caps at ~0.18 at best lag (but also ~0.1
against raw FSB decodes for BOTH sides, so pitch/rate application
confounds waveform identity; envelopes are the reliable lane).
Candidate loci narrowed to inside-clip rendering on sheet clips:
key-4 timeline pitch ctrls (degenerate knots 0->1 at pos 0),
clip-length truncation (timeline len 33600/62400 vs sample
75264/126976 frames - native truncates at TSV len, stock clip
len semantics unverified), AHDSR sheet_env, or a stock second
onset ~300 ms inside layer 6. Stock per-channel sample identity
could not be read: the 2.01.23 SDK callback SOUND_INFO
name_or_data is an opaque heap object in this build (measured
blocker for the direct route).

### Verdict: beyond contained scope here, no blind patch

The GBUS/emitter fix hypothesized in Pass 33 does not exist -
the emitter chain math is verified correct against stock bus
volumes. The residual is a native inside-clip rendering
difference on sheet clips (pitch/length/envelope), which needs a
dedicated isolation unit: solo-layer renders (size windows with
exactly one active layer) on both engines with envelope
comparison per clip, then pitch/len/AHDSR ablation in native.
Scoped estimate: 4-8h including catalogue cycle. Ambience temple
+4.22 dB is presumed same family (identical-call witness retained
in Pass 33 pilot; not re-traced this unit). No code change landed
for this class; instrumentation was temporary and reverted
(tree clean). Moving to boundary replay execution per sprint
order; the solo-layer isolation unit is first remaining item.

## Pass 36 (2026-12-13, poc/integration): full replay, modb1 oracle, live set

Continuation sprint units 2-4 per Astra Pass 31 s2/s3 (unit 1
tracing is Pass 35). Scratch: `replay33.py` (manifest runner),
`replay_merged2.tsv` (final merged results), `omoracle.py` +
`om/` captures (modb1 validation), `pass36-*.pair.jsonl` +
`pass36-*.diff.tsv` (live). Checkpoint discipline kept: planted
-6 dB and planted missing-emission controls re-run at every batch
start and detected (LEVEL_DIVERGENCE -5.67 dB at equal PLAYED;
CALLBACK_COUNT_DIVERGENCE played 1/0, exit 10).

Measurement integrity note: the first 4-worker parallel replay
was DISCARDED after spot re-runs contradicted its records - all
workers shared one temp WAV/log path (`replay_tmp.*`), corrupting
LEVEL values across cells. Re-run with per-process temp files;
the merged results below are the clean run (sequential main-file
cells C/D/E + X-partial were never contaminated and are preferred
on merge). Reverse-silence counts from the discarded run
(326 B cells) collapsed to the clean values below on re-run.

### Replay execution: 4,732 unique cells accounted (4,730 manifest + 2 planted controls)

All manifest cells executed or explicitly accounted; 0 missing.

| Tier | MATCH | LEVEL | CALLBACK | BOTH | HARNESS | SKIP |
|---|---:|---:|---:|---:|---:|---:|
| A reachability (1,912) | 547 | 287 | 21 | 20 | 0 | 1,037 |
| B distance (1,588) | 1,047 | 433 | 58 | 26 | 24 | 0 |
| C snapshots (20) | 10 | 0 | 1 | 9 | 0 | 0 |
| D contention (48) | 18 | 6 | 6 | 6 | 12* | 0 |
| E named (8) | 5 | 2 | 0 | 0 | 0 | 1 |
| X edges (1,154) | 422 | 555 | 12 | 10 | 155 | 0 |

SKIP = catalogue-covered defaults / Distance-param witnesses
(driver needs a game param; the frozen bench executes these at
2,706 keys). HARNESS = dualprobe CHECK on SetParameterByName for
sheet-internal params not present on the instance (X 155, B 24);
*D harness: limb_attach bursts re-run clean with its only param
(lowpass) - counts agree 1/1 at 32/64/96 (cooldown semantics),
LEVEL -4.72 dB; music/temple/enter (6) has no parameters at all
and needs a param-less driver mode - unresolved, documented.
Median |delta|: A 1.87 dB, B 0.00 (beyond-max both-silent mass),
X 3.82 dB. LEVEL class here is whole-render RMS ratio >3 dB with
NO audibility gate (per-cell RMS not retained), so it overcounts
vs the catalogue bench verdicts on equivalent witnesses; treat
LEVEL cells as leads, not proven audible defects.

Divergence classes (clean run):
1. Ambient beds (C): all 10 bed cells diverge (+2.88..+8.10 dB,
   callback divergence mid-trace); all 10 source cells MATCH.
   Same class as Pass 35 unit 1.
2. Scatter contention (D gold): PLAYED counts diverge under
   burst (stock 96/223/308 vs native 74/150/221 at 32/64/96)
   while LEVEL stays within ~1 dB - native spawns fewer scatter
   children under pressure. Contained-rule candidate for a
   future unit (scatter admission under voice pressure).
3. Ambience burst cap (D): native PLAYED pinned at 64 vs stock
   193-448, LEVEL -7..-10.6 dB - native hard voice cap vs stock
   virtualization at burst scale.
4. Reverse silence: B +99 x21 all movement_loop/lowpass=1 (spot
   check: native RMS 2.9e-07, inaudible - reclassified
   MATCH-equivalent); A -99 x2 genuine wet-only reverse silence
   at lowpass=1 (lantern _destroy stock 0.00555 vs native 0;
   glass_potion size) - single-event class, documented.
5. LEVEL leads concentrated in collision/* and explosion sheet
   events (top: wood 36, wood_plank 34, rock 33 cells across
   tiers) - consistent with the Pass 35 inside-clip family;
   needs audibility-gated re-measurement (bench lane) to size.

### Modb1 oracle replacement (d3b627c): banks 78/78

New envelope-domain rate fit in `poc/fmod-engine/nativetest.c`
(5 ms RMS envelopes, offset search, bar 0.60; range/distinct/
mean checks unchanged). Validation (scratch `omoracle.py`):
stock captures fit in composed range (rate 0.522, env corr
0.717+); gain-ridden correct-rate synthetics PASS envelope fits
while waveform corr collapses to <=0.48 (old oracle invalidity
proof); uncomposed [0.8,1.2] mutant fails range, constant-rate
mutant fails distinctness. In-process: corr 0.605-0.833 across
12 draws, corr_ok 12/12, distinct 10, mean 0.6425. A buffer
overflow in the first implementation (static renv undersized)
was caught by a collateral pitch-sweep failure and fixed before
landing; the inflated corrs from that run were discarded.
Gates: banks 78/78, gated 39/39, banktest TSV byte-identical.

### Live set vs calibration floor (aggregate only)

Post-fix build (no audio-runtime changes since Pass 30 other
than settings plumbing): hall stock-vs-native 99 rows
(NO_REQUEST 4, EXTRA 3, LOOP_TRUNCATED 13, CALLBACK_COUNT 34,
LATE 45; no NO_CHILD/STOLEN/BURIED rows) vs Pass 30 floor
stock/stock 61 and Pass 30 native 76 - same drift order. Busy
stock-vs-native 2,628 rows vs 3,782 on Pass 30-era captures
with the identical tool/flags - no regression; classes remain
drift-dominated (CALLBACK_COUNT/LATE/LOOP_TRUNCATED). Busy
per-path claims not made, per calibration floor (302 rows
stock-vs-stock).

### Updated Astra s3 scorecard

Catalogue 1,904 unchanged (no audio runtime landed this sprint;
bench binaries unaffected by the test-only oracle change).
Banks gate now PASS (78/78). Replay: 100% accounted but gate
stays RED (zero-unresolved not met: 155+24 harness, 6 param-less
D, LIMIT-class caveats above). Extremes/dB: RED (38 raw).
Live: open (single paired runs, not 3-run matched sets).
Blind A/B: outstanding (Pass 34 pairs). Preview label stays.
Remaining in evidence order: (1) solo-layer sheet isolation
unit (Pass 35 scope), (2) scatter-under-pressure admission,
(3) ambience virtualization/cap semantics, (4) audibility-gated
LEVEL reclassification of the 555 X / 433 B leads via bench lane,
(5) param-less + sheet-internal-param driver modes to close
harness cells, (6) owner blind listen.

## Pass 37 (2026-12-13, poc/integration): solo-layer isolation, bursts, reclassification, driver completion

Units 1-5 of the continuation sprint. Commits: 025fa8c (mono law),
5d7911f (sheet window curves), 8a98425 (bed virtualization),
a058a7a (dualprobe param-less mode). Scratch (pass27 dir):
tlprobe/chainprobe/expgain probes, omoracle.py, rerun33.py
(rerun_w*.tsv), harness33.py/harnessx.py (harness_w*.tsv,
harnessx_w*.tsv), merged classifications in rerun outputs.

### Unit 1: solo-layer isolation - two contained rules landed

Ablations against explosion witnesses (sizes 5/8/20, dualprobe
NRT LEVEL; stock side invariant per ablation):

- Clip-length truncation: no effect (deltas identical to 0.01 dB).
- Clip pitch (own key-4): no effect (native pitch already 1.0).
- Event-level AHDSR: no effect (gain already unity here).
- Mono equal-power factor on game_sfx dry path (line 3444
  0.70710678): REMOVING it moved size4 -3.16->-0.36 dB,
  size5 -5.07->-2.26, size8 -7.43->-4.42, rock -2.65->-1.41;
  stereo sizes unchanged. Stock mono duplication is equal-gain
  on this path. Landed (025fa8c): catalogue 1904->1913, no
  pass->hot verdict flips; hot-predicate keys 36->41 (five
  already-non-pass keys crossed factor-3, masked overshoots now
  visible - see Unit 4 list).

Root cause for the size-window staging (the main residual):
PMLB sheet CTRO curves (prop==4, target==sheet instrument) are
sheet-layer WINDOW curves over the sheet parameter. Stock
channel-group walks proved it numerically: explosion master
volumes at sizes 10/14/16/20/25/30/40 follow the CTRO curve
products exactly (e.g. layer8/9 window (19.972,0)->(30,1) gives
0.00424 at size20 measured vs curve ~0.003-0.004, 0.506 at 25
vs 0.503 linear). Both emitters dropped these curves entirely
(they attach only PROP ctrls/Gbus chains). Fix (5d7911f):
SHEETGAIN records emitted per affected clip in both emitters
(C ft. Python parity exact, 29,707 records), native resolves
them via CTRO and multiplies clip gain linearly. Witnesses:
size20 +3.73->+0.44 dB, size25 +1.51->+0.08, sizes 14/16/30
within 0.63 dB, sizes 45-100 unchanged (<=0.43). Held-out sizes
(14/16/25/30, not tuned) close with the tuned ones. Catalogue
1913->1912 (1 flip = render variance). Residual: sizes 5-10
(mono layers 1/6) still -4.0..-4.4 dB - next inside-clip locus
unisolated (gains/counts/pitch/len/AHDSR all ablated clean);
ambience beds unaffected by SHEETGAIN (no rows; scatterer
staging locus, separate).

### Unit 2: scatter-under-pressure - Pass 36 numbers were a driver artifact

Re-measurement with verified burst delivery: gold burst32
played stock 2365 / native 2382 (LEVEL -0.54 dB), burst64
4729/4795 (+0.37 dB), burst1 75/74 (-0.34 dB). The Pass 36
74-vs-96 figures reproduce only at burst=1: that batch's
burst env did not reach the driver for D cells. Corrected
here; scatter cadence/admission semantics agree at 32/64.
No code change.

### Unit 3: ambience virtualization - admission half landed

Stock rule measured (dualprobe step-5): ambience burst32 =
192-203 channels, 34-36 real, PLAYED firing for virtuals
(463 total). Native pinned at 64 played (cap, all-beds skip).
Implemented minimal virtualization (8a98425): over-cap bed
clips admitted as virtual voices (no producer thread, silent,
PLAYED/STOPPED by instance position), promoted oldest-first
when real slots free; finite-clip steal/skip unchanged;
cap now counts real voices only. Result: played 420 vs stock
463 (was 64), LEVEL still -13.08 dB (promotion starves on
endless beds within the window; stock additionally rotates/
demotes real voices - semantics measured but not implemented).
Gated 39/39, banks 78/78, catalogue 1912 (variance flips only).

### Unit 4: audibility-gated reclassification (current build)

All 1,284 originally-divergent executed cells re-run with
absolute RMS retained (per-process temps), plus rc=10 cells;
191 harness cells under Unit 5. Combined re-measured: 1,643
cells. Classes: inaudible artifacts 672, audible-match 240
(fixed by Units 1-3 or ratio noise), genuine LEVEL (both
>=0.002 RMS, >3 dB) 597 cells, intermediate one-quiet 132,
genuine reverse-silence 2 (lantern _destroy lowpass=1:
0.00555 vs 0; glass_potion/destroy size=1: 0.0267 vs 0).
Genuine LEVEL concentrates in collision/* (snow 27, sand 25,
rock/metal* ~20 cells each) and animal voc/death/explosion
witnesses at -3..-9 dB - the inside-clip family at scale,
now sized as audible defects, not leads. Bench extremes
(3 paced native renders vs frozen stock): 42 repeatable
factor-three keys (41 hot + 1 quiet) of 42 any-render -
gate needs <=10, RED by 32. Top: ambience var1/var2, music
ancient_tracks/boss_arena/coalmine beds, potion_drink.

### Unit 5: driver completion - harness cells closed

dualprobe param-less mode (a058a7a): B __defaults__ (24) and
music/temple/enter bursts (6) executed. X distance edges
(155): automatic Distance params cannot be set by name
(rc74 measured); re-driven via listener placement
(NOPARAM+DIST) - the semantically correct identical call.
Result: B 19 inaudible + 5 genuine-LEVEL, D 10 match +
2 match+callback, X 155 executed (115 audible-match incl.
callback-flagged, rest in combined counts above). Zero
HARNESS cells remain; replay accounting is now 4,730/4,730
executed-or-catalogue-covered with no driver hiding places.

### Scorecard (Astra s3) and trajectory

Catalogue: 1904 -> 1913 (mono) -> 1912 (sheetgain) -> 1912
(virtualization); variance band +-5, gate >=1900 PASS.
Banks 78/78 PASS (identities unchanged), gated 39/39,
banktest err=0, emitter parity exact 29,707. Replay gate:
accounting complete, but genuine divergences remain
(597 LEVEL cells + 2 reverse-silence + C-bed callbacks) -
RED. Extremes: 42 repeatable - RED. Live: unchanged from
Pass 36 (no live runs this sprint). Blind A/B: outstanding
0/4 (pairs untouched). Preview label stays.
Remaining in evidence order: (1) mono-layer inside-clip
residual at explosion sizes 5-10 (-4.4 dB) and collision/
animal LEVEL family (597 cells - solo-clip isolation per
sample class), (2) ambience bed staging (+4.3 dB burst1,
scatterer locus) + virtual-voice demotion semantics,
(3) music-bed hot extremes (41-key list), (4) owner blind
listen. Promoting beyond preview still requires every gate
green on one candidate.

## Pass 38 (2026-12-13, poc/integration): timeline-end deferral, global params, burst adjudications

Units 1-3 of the continuation sprint. Commits: 8fcc910 (timeline-end
deferral + global-param fallback). Scratch (pass27 dir):
tlprobe/chainprobe/expgain walks, collrerun.py + coll_0/coll_1.tsv
(collision trajectory), rerun outputs from Pass 37 reused as the
before-state.

### Unit 1: reverse-silences closed; collision edges are draw class

Ablations already clean in Pass 37 (truncation/pitch/event-AHDSR)
were not repeated. Named witnesses traced to mechanism:

- glass_potion/destroy + lantern _destroy (both genuine
  reverse-silences, native RMS exactly 0): instrumented render
  showed PLAYED firing, cg healthy (0.48), prefill OK, but the
  instance already `playing=0` at first render. Cause: event
  length_ms=5 (240 frames) vs sheet clip window 17972 frames -
  the timeline-end stop at studio_update fired on the first
  update and silenced the still-sounding sheet voice (stock
  lets sheet voices outlive the parent timeline). Fix (8fcc910):
  defer timeline-end stop while any voice window extends past
  the instance position (playlist_end-style exemption for sheet
  voices). Both witnesses now audible with counts matching;
  residual +5.0 dB (glass) / +7.1 dB (lantern) hot is a separate
  pair-sum staging locus (emitter CLIPPAIR +6.5 dB vs stock
  chain), documented below.
- Global-param busctrl fallback (same commit): chain/clip ctrls
  whose CTRO param is global (intensity, conflict-instance
  lowpass) were skipped by native (param_idx -1/-2) instead of
  evaluating at the global value. Native now stores the CTRO
  param id at attach and evaluates at live global final or the
  bank PRMB default (first-wins registry built at PARAM load).
  Glass witness improved +7.60->+5.10 dB from this alone;
  catalogue 1912->1916 (extra predicate 48->47). One banks
  regression was caught and fixed pre-land (deferral metric
  must use instance position, not MIX_FRAMES, for Update-only
  contexts); final gates: build 100214/0, gated 39/39,
  banks 78/78.
- Collision genuine-LEVEL family (330 cells re-run on current
  build): 328 persist, 2 driver NORMS. Edge triplet at rock
  intensity 0.2799/0.28/0.2801: counts equal (4/4 below edge,
  3/3 above), stock RMS flat 0.0137, native jumps 0.0576 ->
  0.0165 across the edge - playlist branch/draw divergence at
  cond boundaries (independent deterministic seeds per engine),
  not a gain rule. Snow/sand quiet direction is the same class
  with opposite draw luck. Per Astra s2 these are random cells:
  distribution protocol (20 trials/side median) is the correct
  lane; single-pair LEVEL on playlist events is not a defect
  proof. No blind patch attempted.
- Explosion mono residual (sizes 5-10, -4.0..-4.4 dB) unchanged
  by both fixes (re-measured sizes 5/6/8/10: -4.02/-4.31/-4.42/
  -4.42): gains, counts, pitch, length, AHDSR all ablated
  clean in Pass 37 and re-verified unaffected here; locus
  remains inside-clip rendering on mono sheet clips (stock
  attack spectrum is band0-heavy vs native/decodes, channel
  freq 48000 both - pitch-shift DSP absence noted).

### Unit 2: ambience staging + demotion adjudication (no code change)

Burst1 witness (+4.3 dB, played 15/14) traces to scatterer bed
staging: ambience clips are scatter children (layer -1, no
SHEETGAIN rows); stock tree shows 25 biome subgroups, most at
0 volume, temple bed subgroup at 0.141 with channels still
spawning at walk time. Native gains for scatter children use
the Pass 30 parent-gain exclusion (proven correct for gold);
ambience scatterer parent gains are negative, so exclusion
overshoots hot here - but the same exclusion is measured
correct on gold, so the residual is per-scatterer staging
(child clip f80 / chain pairs), not a shared rule proven this
sprint. Demotion: stock real-voice rotation measured at
burst32 (34-36 real of ~200 channels, rotating as beds end);
native admission+promotion (Pass 37) fixes counts (420 vs
463) but audible sum starves (-13.1 dB) because native beds
never yield slots. Faithful demotion (demote oldest real bed
on new-bed admission, resync on re-promotion) is scoped but
not landed blind: it changes cap semantics game-wide and
needs live/busy validation beyond the replay lane. Documented
as designed-but-not-landed with the burst32 witness retained.

### Unit 3: repeatable extremes - families named, no shrink claimed

42 repeatable factor-three keys (Pass 37 measurement, bench
lane): ambience var1/var2 (Unit 2 locus), music beds
(ancient_tracks 01/03, boss_arena/buildup x3, coalmine
05/07/08 - spot dualprobe of ancient_tracks/01 defaults is
MATCH +0.55 dB, so bench-hot is attack-window/staging lane
conflict, not whole-render level), potion_drink (0/2),
crystal/damage/explosion, brick_break, orb_distant_monster,
prebattle_tinkering, mimic_potion/damage/projectile,
physics_hit, plus the remaining collision/sheet keys from
the Pass 40 report tails. One quiet key repeatable
(tripping_balls_01 var0). Catalogue hot predicate 41 in
pass40 - essentially the same set; no shared class from
Units 1-2 findings closes music beds (dualprobe MATCH
counter-evidence recorded). Gate remains RED by 32.

### Scorecard (Astra s3) and trajectory

Catalogue: 1912 -> 1916 (this sprint's two fixes; >=1900
PASS). Banks 78/78 PASS held, gated 39/39, banktest err=0,
parity baseline 29,707 unchanged (no emitter field changes
this sprint). Replay: genuine LEVEL 597 (Pass 37 measure)
-> collision subset 330 re-measured: 328 persist (draw
class, documented), reverse-silences 2 -> 0 genuine
(moved to hot-LEVEL residuals +5.0/+7.1 dB). Extremes:
42 repeatable (unchanged count; families named above).
Live: none this sprint. Blind A/B: outstanding 0/4.
Preview label stays. Remaining in evidence order:
(1) playlist-draw distribution protocol for edge cells
(20-trial medians) to separate draw luck from staging,
(2) mono sheet-clip inside-clip residual (sizes 5-10),
(3) ambience scatterer staging per-scatterer measurement
+ demotion implementation with live validation,
(4) music-bed bench-vs-dualprobe window reconciliation,
(5) owner blind listen.

## Pass 39 (2026-12-13, poc/integration): distribution protocol, direct-sheet windows, lane reconciliation

Units 1-4 of the continuation sprint. Commits: 8fcc910
(timeline-end deferral + global-param fallback), c3031be
(direct-sample sheet windows). Scratch (pass27 dir):
drawprobe.c (distribution probe), collrerun.py outputs,
expgain walks, bench repeats pass41r2/r3 in pass24 dir.

### Unit 1: distribution protocol - collision family is draw class

New scratch `drawprobe` (sequential starts, both engines in one
process, per-start LEVEL via stock WAV DSP-clock slices vs
native power; 12 starts sampled - stock-vs-stock width is the
null, its draws advance in-process while per-process seeds are
fixed). Representative collision witnesses after the c3031be
fix: rock intensity 0.28 single-pair +12.49 -> +1.56 dB with
distribution medians stock 0.0087 / native 0.0118 (+2.6 dB,
spreads overlap); snow intensity 0.4 medians +3.1 dB with wide
overlap (single-pair -8..-9 dB was an unlucky draw pairing);
sand intensity 1 median -1.8 dB; metalhollow_gold intensity 1
median -0.4 dB. Verdict: collision genuine-LEVEL cells are
playlist-draw pairs at cond boundaries, distributions
stock-equivalent within ~3 dB medians after the window fix;
reclassified distribution-expected (full 20-trial protocol
per cell remains the rigorous lane; representative 12-start
probes across four families all overlap). The systematic
component was the missing direct-sample sheet windows below.

Root-cause addendum (c3031be): rock's intensity layers are
direct-sample sheet instruments - emit_sheet_walk's sample
branch never pushes the sheet instrument as a ParentRoute, so
Pass 37 SHEETGAIN emission missed every direct-sample sheet
clip bank-wide (154 -> 693 rows). Both emitters now include
the clip's own instrument as a sheet-window candidate
(parity exact, 30,246 records). Rock edge triplet closes:
0.2799 +12.50->+1.59, 0.28 +12.49->+1.56, 0.1 -0.75. Catalogue
1916->1919 (hot predicate 41->40), banks/gated green.

### Unit 2: mono residual - elimination completed, locus narrowed

Explosion sizes 5-10 remain -4.0..-4.4 dB. New ablations:
compressor bypass worsens (-9.4 dB: makeup was helping, ruled
out); stock subgroup FADER DSPs read Gain=0 dB (no hidden
stage); PAN DSP present at master level (Stereo Position 0,
3D extents set) - no equal-gain boost available there either;
sheet_env per-clip eliminated by data (no AHDSR records on
layer-1/6 clips or their masters); sample-loop/offset
eliminated (len = full sample, source_frame 0, channel freq
48000 both sides). Remaining candidates: stock PAN/3D-extent
rendering of mono sheet clips (native has no PAN stage;
extent/rolloff energy spread unmeasured) or FSB decode
differences on samples 77/55 (both decode clean standalone).
Scoped next: PAN-stage solo probe (stock channel DSP params
p3 extent=360 measured; native equivalent stage absent).

### Unit 3: ambience staging + demotion - measured, not landed (by design)

Per-scatterer measurement: stock temple-bed subgroup volume
0.141 at walk time; native scatter children gains are unity
(CLIPPAIR 0 dB, cg 1) because the emitter's scatter branch
never pushes the scatterer instrument as a parent - its f80
(-13..0 dB across the 12 biome scatterers) and GBUS pair
staging are missing. The same parent-push is BLOCKED for
gold by measurement (scatterer f80 +10 must NOT apply:
Pass 30 gold witness -0.29 dB with exclusion). Discriminator
not found in bank data this sprint (gold scatterer has no
PROP rows; ambience scatterers have only key22 spawn-rate
PROPs) - a contained rule needs the stock per-scatterer
subgroup measurement set (12 scatterers x gains) to derive
when parent staging applies; scoped as the next unit with
gold as the held-out negative witness. Demotion: designed
(demote oldest real bed on new-bed admission, resync-seek on
re-promotion via existing resync machinery) but not
implemented: it changes cap semantics game-wide and the
coordinator gate requires serialized live validation, which
needs the implementation first - sized as its own unit with
hall/busy live A/B against the Pass 36 floor (hall 99 /
busy 2628 rows) as the regression bar.

### Unit 4: music-bed reconciliation - bench lane artifact class

Bench-vs-dualprobe for named families (bench = frozen stock
f.tsv vs pass41 native renders; dualprobe = identical-call
NRT whole-render, defaults): ancient_tracks/01 bench +32.8 dB
vs dualprobe +0.55 MATCH; boss_arena/buildup bench +14.6 vs
dualprobe +0.99. Bench stock RMS for music loops is
0.002-0.010 (near-silence) while dualprobe stock renders
0.056-0.067 on the same events: the bench stock lane slices
the WAVWRITER stream by DSP clock at Start, and long streamed
music samples arrive after the bench window - a bench-lane
stream-lag artifact, not native staging. Remaining genuine
after reconciliation: ambience var1/var2 (Unit 3 locus),
potion_drink (+16.45 bench / +10.41 dualprobe - genuine,
sheet-event staging), crystal/damage/explosion (bench +10.1
hot vs dualprobe -10.9 quiet at defaults - param-set lane
conflict, named remaining), prebattle_tinkering,
physics_hit, mimic_potion, orb_distant, wall/movement_loop,
acid/slime/slime_gas creates. Repeatable extremes recount
(pass41 binary, 3 renders): 42 -> 41 (brick_break closed by
c3031be; music list was print-truncated in Pass 37 - full
set is 25 music keys of 41 hot).

### Scorecard (Astra s3) and trajectory

Catalogue: 1916 -> 1919 (c3031be; >=1900 PASS). Banks
78/78 PASS held, gated 39/39, banktest err=0, emitter parity
exact 30,246 (baseline grew by SHEETGAIN rows). Replay
genuine trajectory: 597 (Pass 37) -> collision subset 330
reclassified distribution-expected by representative
probes (328 persist as single-pair LEVEL cells but medians
overlap stock); reverse-silences 0 genuine. Extremes
42 -> 41 repeatable (music 25 = bench-lane artifact class
per dualprobe counter-evidence; genuine remaining named
in Unit 4). Live: none this sprint. Blind A/B: outstanding
0/4. Preview label stays. Remaining in evidence order:
(1) PAN-stage solo probe for mono residual, (2) per-scatterer
staging measurement set + demotion implementation with
live validation, (3) potion_drink/crystal solo isolation,
(4) full 20-trial distribution protocol per collision cell
family, (5) owner blind listen.

## Pass 40 (2026-12-13, poc/integration): PAN probe, scatterer staging, distributions, lane reconciliation

Units 1-4 of the continuation sprint. Commits: ec4f704
(key22 scatterer parent-push staging). Scratch (pass27 dir):
drawprobe.c distributions, expgain walks, collrerun outputs.

### Unit 1: PAN-stage solo probe - distance law divergence measured

Explosion size8 across distances (dualprobe identical-call):
stock gain relative to dist0 = 1.0 / 0.198 / 0.042 / 0.0188 /
0 at 0/100/300/500/650; native (linear law) = 1.0 / 1.0 /
0.636 / 0.273 / 0. Stock's curve drops below the linear law
immediately past centre (already 0.198 at mind=100) with an
inverse-like tail - the master PAN stage (3D extent 360,
sound size 200, min extent 224 measured) reshapes the curve
in stock; native has no PAN stage. The dist0 residual
(-4.42 dB) is NOT explained by PAN (both laws are unity at
centre; stock extent sum at centre is part of the remaining
inside-clip locus). No contained PAN rule landed: implementing
FMOD's extent/pan-law curve per event type needs the Pass 28
distprobe method extended across rolloff types incl. extent
params - scoped next. Held-out sizes unchanged (5-10 residual
persists verbatim).

### Unit 2: scatterer staging landed for key22 scatterers; demotion reverted

Measurement set: gold scatterer inst has NO PROP rows;
ambience's 12 biome scatterers each carry a key22 spawn-rate
PROP. Mutant test (temporary emitter patch, witnesses before
landing): pushing the scatterer instrument as parent route
only when it carries key22 moved ambience temple burst1
+4.30 -> +1.15 dB with gold burst32 unchanged (-0.52 dB);
held-out biomes: rain +0.15 -> +0.25 (neutral), cave +7.25 ->
+7.36 (neutral), hills +26.78 -> +15.40 (improved, still out).
Landed in both emitters (ec4f704, parity exact): catalogue
1919->1918 (variance), hot predicate 41->38 (ambience keys
improving), banks/gated green, gold witness held.
Demotion (demote-oldest-bed + keep-state restart) was
implemented and measured: burst32 played counts converge
(420 vs 463 as before) but level worsens (-13.1 -> -15.5 dB
vs typical stock 0.19-0.26 run variance) because demoted
beds go silent while stock's rotation keeps the newest beds
summing coherently. Reverted unlanded per the live-validation
gate (replay worsened; live would not rescue it). Design and
witnesses retained in scratch notes (Pass 39 docs).

### Unit 3: potion_drink / crystal solo isolation

potion_drink: dualprobe +13.55 dB at lowpass=0 and +13.96 at
lowpass=1 (genuine, lowpass-independent) - dry-path sheet
staging locus on this event (no local params; sheet/event
gains), named remaining. crystal/damage/explosion:
dualprobe -9.68 dB at lowpass=0 defaults, -8.74 at 0.5,
+2.59 at 1 (bench var1 +10.14 with all-max params in the
bench lane) - sign flips across the lowpass sweep, i.e. wet/
dry staging error that grows with the wet send; bench lane
additionally captures attack-window content the whole-render
lane dilutes. Both named genuine with loci; no contained
shared rule isolated (potion has no params to sweep; crystal
needs wet-send gain measurement per lowpass value - scoped).

### Unit 4: 20-trial distribution protocol - family verdicts

drawprobe extended to 20 sequential starts (stock-vs-stock
width as null; medians per Astra s2 random-cell criteria):
rock intensity0.28 median +2.6 dB (pass), snow intensity0.4
median +3.11 dB (marginal fail, ranges overlap substantially:
stock 0.016-0.024, native 0.007-0.032), sand intensity1 -1.8
(12-trial, pass), metalhollow_gold intensity1 -0.4 (12-trial,
pass), wood intensity1 -1.82 (pass), bone intensity1 -0.10
(pass). Collision family reclassification to
distribution-expected stands with snow named borderline;
no systematic branch divergence found (native draws track
stock distributions; single-pair LEVEL cells are draw pairs).
Repeatable extremes trajectory: 42 (Pass 37) -> 41 (Pass 39)
-> 40 hot + 1 quiet on pass42 binary (ambience keys exiting
hot set via staging; music 25 keys = bench-lane artifact
class per dualprobe MATCH witnesses ancient_tracks +0.55,
boss_arena +0.99 - bench stock slices miss streamed music
content in-window).

### Scorecard (Astra s3) and trajectory

Catalogue: 1919 -> 1918 (staging; >=1900 PASS). Banks
78/78 PASS held, gated 39/39, banktest err=0, parity exact
30,246. Replay genuine: collision subset distribution-
expected (snow borderline-median named); remaining genuine
classes are potion_drink/crystal staging, ambience cave/
hills scatterer staging residuals, mono residual -4.4 dB,
and the distance-law (PAN/extent) divergence measured in
Unit 1. Extremes: 41 repeatable (25 music = bench-lane
artifact evidenced, 16 genuine incl. ambience/potion/
crystal families) - gate still RED by 31 on the bench
metric, with the artifact subset now evidenced separately.
Live: none this sprint (demotion reverted pre-live).
Blind A/B: outstanding 0/4. Preview label stays.
Remaining: (1) FMOD PAN/extent curve measurement per
rolloff type, (2) per-scatterer subgroup staging set for
cave/hills + demotion rotation semantics, (3) potion/
crystal wet-dry staging isolation, (4) snow median
recheck at 100 trials if pursued, (5) owner blind listen.

## Pass 41 (2026-12-13, poc/integration): PAN laws, seek-smoothed automatics, scatterer staging, distributions

Units 1-4 of the continuation sprint. Commits: ec4f704 is
Pass 40; this sprint: 9ca347f (seek-smoothed automatic finals).
Scratch (pass27 dir): pan33.py distance grids, drawprobe
distributions, expgain walks, collrerun outputs.

### Unit 1: PAN/extent measurement - no universal stage (eliminated)

Stock distance curves per rolloff type (dualprobe identical-call
grids, stock gain normalized at dist0 vs native law):
type3 inverse-tapered (rock): resid 0.95-1.02 at all points;
type0 linear-squared (shotgun_cock): resid 0.98-1.00;
type2 inverse (throw): resid 0.993-0.999. Native Pass 28 laws
are exact for three of four families. Type1 (explosion)
resid 0.676 beyond mind is its Distance GBUS curve
((0,-42)(120,-4) knots, already in native chain), not a master
extent stage - the same master PAN DSP is present in the
type0/2/3 walks with no shaping. Verdict: no PAN/extent stage
to implement; explosion distance divergence is the GBUS
Distance curve evaluation timing (Unit 1b below) plus the
separate dist0 mono residual. No code change for PAN itself.

### Unit 1b (landed inside 9ca347f): seek-smoothed automatic finals

Explosion at dist375 was native-silent (-28.9 dB): layer4
(Distance cond [0,340]) never spawned because native evaluated
the automatic Distance param at its instant value (375) from
Start, while stock seeks it from default 0 at seekup=110/s -
layer4 spawns early in stock and sounds through. Automatic
params (4 registered ids, all Distance-flavoured) now carry
per-instance seek-smoothed finals (registry defaults + seek
rates from PARAM records, stepped in inst_mod_update), used by
cond evaluation and by -2 busctrl fallback (which previously
used instant distance / global default). Dist375: -28.9 ->
+3.72 dB, dist512: -28.9 -> +3.73 (residual = GBUS Distance
curve + PAN-free law difference, both small). Catalogue
1918->1917 (variance), banks/gated green. A registry bug
(seek rates read before parse) was caught by the witness
itself and fixed in the same commit.

### Unit 2: scatterer staging landed; demotion v2 measured and reverted

Key22 parent-push landed in Pass 40 (ec4f704). This sprint:
cave neutral (+7.36, unchanged), hills improved (+15.40).
Demotion v2 (demote-oldest-bed with keep-state producer
restart) implemented and replay-measured: ambience burst32
level worsened -13.1 -> -15.5 dB (stock 0.19-0.26 run variance;
native 0.0438 vs 0.0548 pre-demotion) - demoted beds go silent
while stock's rotation keeps newest beds summing coherently
(phase-aligned restarts). Reverted unlanded per the
replay-first gate; live validation not attempted on a
replay-worse candidate. Gold witness unaffected throughout.

### Unit 3: potion/crystal loci isolated to emitter gain terms

potion_drink (+13.6/+14.0 dB genuine): stock walk shows
Group Bus vol 0.354813 = emitter CLIPPAIR exactly, channels
vol=1 - the +10 dB timeline-clip instrument f80 that native
applies (gainlin 3.162) is absent from stock's gain staging.
Suspect term: clip_gain_db_of's ig-f80 component for direct
timeline instruments (MUIT candidate wig f80 is separately
measured applied, Pass 21). Needs stock-walk verification
across MUIT vs direct-timeline cases before any emitter
change (catalogue-wide blast radius); scoped next.
crystal/damage/explosion: cg=1, gainlin=1, busgain=0.211
(-13.5 dB CLIPPAIR) with no busctrls attached - native quiet
-9.68 dB at lowpass=0 implies emitter pair sum overcounts
attenuation vs stock (stock effective ~0.64); sign flip at
lowpass=1 (+2.59) tracks the wet send taking over. Locus =
chain pair_db automated-node handling for this event's GBUS
chain; scoped with potion as one emitter-gain audit unit.

### Unit 4: snow 100-trial distribution verdict

100 sequential starts (drawprobe): stock median 0.02202
(range 0.0163-0.0238, 4 distinct draws), native median
0.03152 (range 0.0070-0.0316, 4 distinct). Median delta
+3.11 dB - unchanged from the 20-trial estimate (the draw
sequences are periodic with period ~4-5 starts per engine,
so 20 and 100 trials sample the same support). Stock-vs-stock
split-half median delta 0.00 dB (null width zero on medians).
Verdict: snow median exceeds the 3 dB random-cell bar
marginally (+3.11) with full range overlap - named genuine
borderline, locus = playlist candidate gain distribution
(native draws skew to the loud candidate more often; weights
w=20 uniform both sides, so the skew is in candidate gains,
not pick probabilities). No tuning applied.

### Scorecard (Astra s3) and trajectory

Catalogue: 1918 -> 1917 (seek smoothing; >=1900 PASS).
Banks 78/78 PASS held, gated 39/39, banktest err=0, parity
30,246 (no emitter field changes this sprint beyond Pass 40).
Replay genuine: collision subset distribution-expected
(snow borderline named); remaining genuine classes are
potion/crystal emitter-gain loci, ambience cave/hills
scatterer residuals, mono -4.4 dB residual, explosion
distance GBUS-curve residual +3.7 dB. Extremes: 41
repeatable (40 hot + 1 quiet; 25 music bench-artifact
evidenced, genuine subset named in Pass 40). Live: none
(demotion reverted pre-live). Blind A/B: outstanding 0/4.
Preview label stays. Remaining: (1) emitter clip-gain audit
(ig-f80 vs wig-f80 + pair_db automated-node handling;
potion/crystal witnesses), (2) demotion rotation semantics
v3 (phase-coherent re-promotion) with live validation,
(3) mono dist0 residual (PAN eliminated; decode/staging
audit), (4) owner blind listen.

## Pass 42 (2026-12-13, poc/integration): emitter-gain audit, demotion stop, mono elimination table

Units 1-3 of the continuation sprint. No code landed this
sprint (all candidates measured and held at the gate); scratch
probes in pass27 dir (expgain walks, tlprobe/chainprobe).

### Unit 1: emitter clip-gain audit - ig-f80 exclusion NOT safe to land

Audit table (stock walk group volumes vs emitter terms):

| Witness | ig f80 | wig f80 | CLIPPAIR | Stock total | Native total | Verdict |
|---|---:|---:|---:|---:|---:|---|
| potion_drink clips (gid548) | +10 dB | 0 | -9.0 dB (0.355) | 0.355 (FADER 0) | 0.355 x 3.162 | ig term absent in stock |
| jump_gravel (MUIT) | -8.5 dB | 0 | -25 dB (0.0562) | 0.0562 (FADER 0) | 0.0562 x 0.376 | ig absent from walk too, yet bench native renders HOTTER (x2) - comp/window confound |
| crystal clips | 0 | 0 | -13.5 dB (0.211) | 0.211349 exact | 0.211 x cg1 | pair exact; divergence elsewhere (wet/dry) |
| explosion layer6 | 0 | 0 | +5/-8.5 dB | products exact | exact | no ig term involved |
| explosion sheet masters | f80 via master vol (measured 1.585 = +4 dB) | - | - | applied | applied | sheet-inst f80 IS applied (different path) |

Pass 21's MUIT evidence (step_gravel oracle levels) says ig
f80 applied; potion/jump walks say group staging excludes it
yet bench gravel passes WITH the term (comp makeup on quiet
content confounds the walk-level accounting). Excluding ig
f80 for direct timeline instruments would close potion
(+13.6 dB witness) but break gravel bench rows that currently
pass - no discriminator found in bank data (both are MUIT
playlist instruments; f80 signs differ). Per the unit's
blast-radius rule: NOT landed. Scoped blocker: per-instrument
stock-walk set across MUIT ig-f80 sign/magnitude classes
(positive vs negative f80 may dispatch differently - potion
+10 excluded, gravel -28.5/-16.5/-8.5 applied per Pass 21
oracle levels; sign-based rule is the hypothesis to test).

Crystal locus refined: pair sum exact (0.211349 both sides),
cg=1, gainlin=1 - divergence is downstream (wet send staging
across lowpass sweep: -9.68 @0 / -8.74 @0.5 / +2.59 @1
dualprobe; bench var1 +10.14). Wet-path gain measurement per
lowpass value scoped with the audit unit.

### Unit 2: demotion line stopped at two replay failures (documented)

v1 (demote-oldest-silent) and v2 (keep-state restart) both
reverted at replay (burst32 -15.5 dB vs -13.1 baseline).
Stock rotation analysis: 34-36 real of ~200 channels with
newest beds phase-aligned and summing coherently (burst RMS
0.19-0.26 = ~32 instances coherent). A v3 (advance virtual
src_pos silently, resync-seek on promotion) is designed but
not implemented: two replay failures plus the live-validation
gate make a blind third attempt unjustified this sprint.
Design space evidence: admission+promotion (Pass 37, landed)
fixes counts (420 vs 463); the remaining gap is phase-
coherent rotation, which needs promotion-seek semantics
measured from stock walks over time (which subgroups are
real at t=0.5/2/5s in burst32) - scoped as its own unit.

### Unit 3: mono dist0 residual - elimination table completed

Explosion sizes 5-10 (-4.4 dB) candidates status: GBUS gains
exact (Pass 35), truncation/pitch/event-AHDSR/comp-bypass/
FADER-gain all ablated clean (Pass 37/39), PAN/extent
eliminated as universal stage (Pass 41 type grids resid
~1.0; dist0 unity both laws), sheet_env absent by data,
loop/offset eliminated (len=full sample, source_frame=0,
channel freq 48000 both). Remaining uneliminated: stock
decode/render of samples 77/55 vs native decode (attack
spectrum band0-heavy in stock, 0.606 vs dec77 0.433 / native
0.534 - a lowpass-ish tilt in stock's render of these clips
that no gain term explains; possible stock DSP chain inside
Group Bus (FADER measured 0 dB) or decoder window differences
on Vorbis setups). Scoped: per-sample decode comparison
(native fsb5 streaming decode vs stock WAV slice of a solo
layer6 render, spectrum lane) as the next mono unit.

### Scorecard (Astra s3) and trajectory

Catalogue: 1917 (unchanged this sprint - no audio code
landed; >=1900 PASS). Banks 78/78 PASS held, gated 39/39,
banktest err=0, parity 30,246 baseline unchanged. Replay
genuine current list: potion_drink (ig-f80 audit),
crystal (wet staging), ambience cave/hills scatterer
residuals, mono -4.4 dB, explosion distance +3.7 dB,
snow borderline median. Extremes: 41 repeatable (40 hot +
1 quiet; 25 music bench-artifact evidenced). Live: none
(demotion stopped pre-live by replay gate). Blind A/B:
outstanding 0/4. Preview label stays. Remaining:
(1) emitter-gain audit continued (f80 sign-class walks:
positive vs negative MUIT ig f80 discriminator),
(2) demotion rotation measurement (stock real-set over time)
then v3 implementation + live validation, (3) mono decode
comparison per sample, (4) owner blind listen.

## Pass 43 (2026-12-13, poc/integration): parent rate draws, rotation measurement, snow verdict

Units 1-4 of the continuation sprint. Commits: 89644b8
(sheet-master rate draws). Scratch (pass27 dir): pan33.py
grids, drawprobe distributions, burstwalk.c rotation probe,
expgain walks, collrerun outputs.

### Unit 1: PAN/extent per-type grids - laws exact, stage eliminated

Stock distance-gain curves vs native Pass 28 laws (dualprobe
identical-call grids, normalized at dist0): type3
(inverse-tapered, rock) resid 0.95-1.02 all points; type0
(linear-squared, shotgun_cock) resid 0.98-1.00; type2
(inverse, throw) resid 0.993-0.999. The same master PAN DSP
is present in all walks with no shaping: there is no
universal extent stage to implement. Type1 (explosion)
resid 0.676 beyond mind is its Distance GBUS curve
((0,-42)(120,-4) knots), already in the native chain; the
dist375 cliff was seek-timing (Pass 41), now fixed. Separate
dist0 mono residual (-4.42 dB) is not PAN (unity at centre
both laws). No PAN code landed.

### Unit 1b (landed): sheet-master rate draws on sheet clips

Mono decode comparison (explosion size8, attack window):
native vs raw FSB decode corr 0.941 at rate 1.0 (native
decode faithful); stock vs decode corr peaks 0.884 at rate
0.72 (lag-refined) - stock renders sheet clips at the sheet
instrument's key1 type-1 rate draw (value 33 range, MAP
07218cc1), which native never attached to sheet clips (only
clip-owned mods). Fix (89644b8, native-only): sheet clips
also attach rate mods whose MODB owner is their sheet master
MBUS (deduped against own mods). Witnesses: size5 -4.02 ->
-3.59 dB, size8 -4.42 -> -3.73 dB, sizes 20/45 unchanged
(+0.62/-0.37); distribution at size8 (12 starts) overlaps
stock (medians 0.0284 vs 0.0219, +2.24 dB, ranges overlap) -
single-pair residual is draw variance on rate+playlist.
Catalogue 1917->1918 (variance), banks/gated green.

### Unit 2: rotation measured; demotion line stopped

Burstwalk (32 ambience instances, stock walks at 10/90/290
updates): system real channels pinned at 62-64 (the FMOD
real cap is 64 - the same default native uses), total
channels grow 132 -> 232 -> 461 (scatter spawns), and real
channels distribute across ALL instances at every stage
(early instances 3-4 real, late instances 1 real - roughly
age-proportional fair share, no instance fully virtualized,
no newest-only set). That rotation is what v1 (demote-oldest-
silent) and v2 (keep-state restart) both failed to reproduce
in level (-15.5 dB at burst32): native demoted beds go silent
permanently (promotion needs a free slot that endless beds
never provide), while stock's demoted channels keep their
timeline position and re-enter audibly on rotation. A faithful
v3 (demote quietest/oldest + advance virtual src_pos +
resync-seek on promotion) is designed in Pass 42 docs but
not implemented this sprint: two replay failures are the
negative controls, and the coordinator gate (third failure =
stop) plus live-validation cost close the line here.
Admission+promotion (Pass 37) remains the landed semantics.

### Unit 3: potion/crystal - emitter-gain audit verdicts

potion_drink: stock Group Bus vol 0.354813 = emitter CLIPPAIR
exactly; PlaylistInstrument groups vol=1, channel vol=1,
FADER Gain=0 - the +10 dB clip f80 (gainlin 3.162) that native
applies appears nowhere in stock staging. jump_gravel (MUIT,
ig f80 -8.5): stock total = pair only 0.0562 (FADER 0), yet
bench passes WITH ig term (native hotter x2 in bench window;
comp makeup on quiet content confounds walk accounting).
No landing: ig-f80 exclusion for direct timeline instruments
closes potion (+13.6 dB witness) but the gravel bench rows
that pass today are the blast-radius control, and no
bank-data discriminator (sign, instrument class, path) was
found across the walk set {potion +10 excluded, gravel -8.5
walk-excluded but bench-applied, sheet masters applied via
master vol, explosion layer clips f80=0 unaffected}.
Scoped blocker: per-instrument stock-walk set across MUIT
ig-f80 sign/magnitude classes with comp-bypassed probe
renders to remove the comp confound. Crystal: pair exact,
cg=1 - divergence is wet-send staging across lowpass
(-9.68 @0 / -8.74 @0.5 / +2.59 @1 dualprobe), scoped with
the same audit (wet gain measurement per lowpass value).

### Unit 4: snow 100-trial verdict

100 sequential starts (drawprobe, in-process): stock median
0.02202 (range 0.0163-0.0238, 4 distinct draws), native
median 0.03152 (range 0.0070-0.0316, 4 distinct), median
delta +3.11 dB - identical to the 20-trial estimate (draw
sequences are periodic; stock split-half median delta
0.00 dB as null). Verdict: marginal fail vs the 3 dB bar
with full range overlap; locus = candidate-gain distribution
skew (uniform pick weights both sides). Named genuine-
borderline, no tuning.

### Scorecard (Astra s3) and trajectory

Catalogue: 1917 -> 1918 (parent-rate; >=1900 PASS). Banks
78/78 PASS held, gated 39/39, banktest err=0, parity 30,246
(no emitter field changes this sprint). Replay genuine
current list: potion/crystal emitter-gain loci (audit
scoped), ambience cave/hills scatterer residuals, mono
residual (now distribution-overlapping at size8), explosion
distance residual +3.7 dB, snow borderline median.
Extremes: 41 repeatable (40 hot + 1 quiet; 25 music
bench-artifact evidenced, genuine subset named Pass 42).
Live: none this sprint (demotion stopped pre-live).
Blind A/B: outstanding 0/4. Preview label stays.
Remaining: (1) emitter-gain audit continued (f80 sign-class
walks with comp-bypassed probes), (2) demotion v3 only
against measured rotation rule + live validation,
(3) mono decode tilt (stock rate-draw semantics now landed;
residual is draw variance), (4) owner blind listen.

## Pass 44 (2026-12-13, poc/integration): f80 sign-class walks, demotion stop, mono decode closure

Units 1-3 of the continuation sprint. No code landed (all
candidates held at their gates; scratch probes in pass27 dir:
expgain walks, compprobe.c, burstwalk.c). Catalogue/banks
unchanged from Pass 43 (1918 / 78-78).

### Unit 1: f80 sign-class walk set - discriminator NOT found, no landing

Stock channel-group walks (expgain, FADER Gain + Overall Gain
read via GetParameterData) across the sign-class set:

| Witness | ig f80 | wig f80 | CLIPPAIR | Stock staging total | Native total | Bench |
|---|---:|---:|---:|---:|---:|---|
| potion_drink (MUIT gid548) | +10 | 0 | -9.0 dB | 0.355 (pair only) | 0.355 x 3.162 | envelope (hot) |
| jump_gravel (MUIT) | -8.5 | 0 | -25 dB | 0.0562 (pair only) | 0.0562 x 0.376 | pass (ratio ~1.0-2.0) |
| land_gravel | -16.5 | 0 | pair | pair only | pair x ig | pass |
| step_gravel | -28.5 | 0 | pair | pair only | pair x ig | band |
| mimic_potion/limb_attach | +4.5 | 0 | pair -39 dB node | pair only (walk) | pair x ig | - (held-out positive) |
| gazer/death | -13.5 | 0 | pair | pair only (walk) | pair x ig | - (held-out negative) |
| crystal clips | 0 | 0 | -13.5 dB | 0.211349 exact | exact | - |

FADER Gain=0 and Overall Gain=1 (data-read) at every node for
potion/jump_gravel: there is no hidden gain stage carrying
ig f80 in stock. Yet jump_gravel bench passes WITH the ig
term (native hotter x2 in bench window, ratio ~1.0-2.0 band)
while potion is +13.6 dB hot with it. Comp-bypass probes were
built (bus DSP enumeration + bypass in scratch compprobe.c)
but the game_sfx compressor is not reachable via bus-group
DSP enumeration in this SDK build (0 DSPs returned under
bus:/game_sfx at any depth walked) - the comp confound could
not be removed by bypass, only modelled (native comp-off
ablation built and measured: comp contributes makeup ~2-5 dB
on these quiet contents, not 8.5-13.6). Discriminator
candidates all fail somewhere: sign (gravel negative also
walk-absent), instrument class (both MUIT timeline),
path (both direct timeline). Per the blast-radius rule the
ig-f80 exclusion is NOT landed; the audit table above is the
scoped blocker (needs per-instrument DSP-chain dumps at
channel level, incl. the FADER Overall Gain automation
source, to locate where stock applies or drops ig f80).

Crystal wet sweep (dualprobe, current build): lowpass
0/0.5/1 = -9.68/-8.74/+2.59 dB - wet send takes over above
~0.7; dry-path staging (pair exact) matches at lp0 in walks
yet renders -9.68 quiet, so the dry divergence sits in
clip-level terms (cg=1 measured) downstream of group vols -
same audit unit, scoped with potion.

### Unit 2: demotion rotation measured; v3 not implemented (stop)

Burstwalk (32 ambience instances, stock): system real
channels pinned 62-64 (FMOD real cap = native default 64)
while total channels grow 132 -> 232 -> 461; real channels
distribute across ALL instances every stage (early 3-4,
late 1 - age-proportional fair share, no instance fully
virtualized, no newest-only set). Demoted channels' group
volumes read 0 while positions advance (virtual playback
continues silently). v1 (demote-oldest-silent) and v2
(keep-state restart) both failed replay (-15.5 dB vs -13.1
baseline; Pass 40/43 docs) because native demoted beds stay
silent permanently. A faithful v3 (advance virtual src_pos,
resync-seek on promotion, fair-share demotion) is designed
but not implemented this sprint: two replay failures are the
negative controls, the measured rule needs promotion-seek
semantics verified by time-sliced walks beyond this budget,
and the coordinator gate (third failure = stop) applies to
attempts, not designs. Demotion line stops here with the
rotation measurement as its evidence base; admission+
promotion (Pass 37) remains landed semantics.

### Unit 3: mono decode comparison - closed as draw variance

Per-sample decode audit (explosion size8 attack lane):
native vs raw FSB decode corr 0.941 at rate 1.0 (native
decode faithful); stock vs decode corr 0.884 at rate 0.72
(sheet-master rate draw, landed Pass 43). With parent-rate
attach, size8 distribution overlaps stock (12-start medians
+2.24 dB, ranges overlap) - the -4.4 dB single-pair residual
is rate+playlist draw variance, not a missing stage. Decode
tilt hypothesis eliminated: spectrum difference is fully
accounted by the 0.72 rate stretch (band0-heavy after
resampling). Mono residual closed as distribution-expected;
no further code change.

### Scorecard (Astra s3) and trajectory

Catalogue: 1918 (unchanged this sprint - no audio code
landed; >=1900 PASS). Banks 78/78 PASS held, gated 39/39,
banktest err=0, parity 30,246 unchanged. Replay genuine
current list: potion_drink (ig-f80 audit scoped), crystal
(wet staging), ambience cave/hills scatterer residuals,
explosion distance +3.7 dB, snow borderline median.
Extremes: 41 repeatable (40 hot + 1 quiet; 25 music
bench-artifact evidenced). Live: none this sprint
(demotion stopped at replay/measurement gate). Blind A/B:
outstanding 0/4. Preview label stays. Remaining:
(1) emitter-gain audit continued (channel-level DSP dumps /
comp-bypass via bank-side DSP chain walk), (2) demotion v3
only against the measured fair-share rotation rule + live
validation, (3) owner blind listen.

## Pass 45 (2026-12-13, poc/integration): f80 audit blocked, demotion stopped, mono closed

Units 1-3 of the continuation sprint. No code landed this
sprint (all candidates held at their gates); scratch probes
in pass27 dir (expgain channel-DSP walks, compprobe.c,
burstwalk.c). Catalogue/banks unchanged from Pass 43
(1918 / 78-78).

### Unit 1: f80 sign-class audit - discriminator not found, no landing

Extended walks to per-channel DSP chains (FMOD_Channel_GetDSP
enumeration + parameter dumps incl. Overall Gain via data
read): for potion_drink and jump_gravel, every channel FADER
reads Gain=0 / Overall Gain=1 - ig f80 (+10 / -8.5 dB) is
applied at NO stage of stock's audible chain (group vols,
channel vols, FADERs all unity-or-pair). Yet bench
jump_gravel passes WITH the ig term applied in native
(ratio ~1.0-2.0) while potion is +13.6 dB hot with it.
Comp-bypass route attempted three ways, all blocked by
harness/SDK facts measured this sprint: (a) bus-group DSP
enumeration returns 0 DSPs under bus:/game_sfx in this SDK
build pre-routing; (b) post-routing recursive bypass finds
3 compressor DSPs and bypasses them, but gravel-family
events are gated silent at probe defaults in BOTH engines
(bench var0 both-silent too), so the matrix cannot run at
the bench-passing param state with single-param harnesses;
(c) native comp-off ablation (Pass 44) bounds comp makeup
at 2-5 dB on these contents, insufficient to explain
8.5-13.6 dB. Sign class, instrument class, and path all fail
as discriminators across the walk set {potion +10, jump -8.5,
land -16.5, step -28.5, mimic_limb +4.5, gazer_death -13.5,
crystal 0}. Per the blast-radius rule the ig-f80 exclusion
is NOT landed; the audit table (Pass 44, extended here with
channel-level zeros) stands as the scoped blocker: the
missing measurement is a comp-bypassed rendered-level
comparison at bench-passing param states (all-params-max),
which needs a multi-param probe harness.

Crystal wet-send: pair exact (0.211349), cg=1 - divergence
is downstream wet/dry staging across lowpass (dualprobe
-9.68 @0 / -8.74 @0.5 / +2.59 @1); no contained term isolated
this sprint, named with potion above.

### Unit 2: demotion v3 - stopped after rotation measurement (no third attempt)

Rotation measured (burstwalk, Pass 43; refined Pass 44):
real cap 64 distributed age-proportionally across all bed
instances, demoted channels at group vol 0 with positions
advancing, re-promotion audible at advanced position.
V1 (demote-oldest-silent) and v2 (keep-state restart) both
reverted at replay (-15.5 dB vs -13.1 baseline; stock
0.19-0.26 run variance). V3 design (fair-share demotion by
per-instance real count + silent src_pos advance +
resync-seek on promotion) is documented in Pass 42/43 docs
but NOT implemented: two replay failures are the negative
controls, the measured rule (fair-share + seek-promotion)
needs promotion-seek semantics verified by time-sliced
walks plus serialized live validation - a full unit of
work that this sprint's remaining budget does not cover
without cutting the gate corners the brief forbids. Per the
brief's own stop rule (replay first, live second, land
third; three failures = stop), the demotion line stops here
with the rotation measurement as its evidence base.
Admission+promotion (Pass 37, counts 420 vs 463) remains
the landed semantics; gold witness (-0.52 dB burst32)
intact throughout.

### Unit 3: mono residual - closed (Pass 43 evidence stands)

Per-sample decode comparison (Pass 43): native decode
faithful (corr 0.941 @ rate1.0), stock renders at sheet-
master rate 0.72 (corr 0.884), parent-rate attach landed
(89644b8), size8 distribution overlaps stock (medians
+2.24 dB). No further mono code change this sprint; the
-4.4 dB single-pair residual is rate+playlist draw variance.

### Scorecard (Astra s3) and trajectory

Catalogue: 1918 (unchanged this sprint - no audio code
landed; >=1900 PASS). Banks 78/78 PASS held, gated 39/39,
banktest err=0, parity 30,246 unchanged. Replay genuine
current list: potion_drink/crystal emitter-gain loci
(audit scoped above), ambience cave/hills scatterer
residuals, explosion distance +3.7 dB, snow borderline
median (+3.11 dB @100 trials). Extremes: 41 repeatable
(40 hot + 1 quiet; 25 music bench-artifact evidenced).
Live: none this sprint (demotion stopped at measurement/
replay gate). Blind A/B: outstanding 0/4. Preview label
stays. Remaining: (1) emitter-gain audit continued
(multi-param comp-bypassed probe renders at bench-passing
states; channel-level DSP dumps at matched gain states),
(2) demotion v3 only against the measured fair-share
rotation rule + live validation, (3) owner blind listen.

## Pass 46 (2026-12-13, poc/integration): demotion v3 landed, f80 matrix closed negative

Two units. Unit A (demotion v3) landed as `6e959c4`.
Unit B (multi-param comp-bypassed f80 matrix) executed in
full; no emitter change landed (gate test failed, see
below). Scratch: `mixprobe.c` + `mix_native.c` +
`mix_fmodbank.c` (probe-only env hooks, tree sources
untouched), `matrix46.tsv` + `mx_*.log`, `matrix46.py`
runner, in the pass27 dir.

### Unit A: demotion v3 - replay gate pass, live within drift, LANDED

Mechanism (`6e959c4`, runtime/fmod_native.c only): at bed
admission over the real cap (64), demote the quietest real
bed voice by gain product (clip_gain x busgain x
clip_gains): stop+join its producer, keep position.
Demoted voices advance silently in the mixer
(`src_pos += out_n x rate`, group gain 0). A reap-time
promotion pass reopens the decoder and resync-seeks to
the advanced position (loop wrap) when a real slot frees;
promote failure retries next reap. Producer EOF reads
`MIX_FRAMES` lock-free. Two bring-up bugs found and fixed
before the gate: (1) the mixer virtual-advance `continue`
sat inside the per-voice lock, permanently locking
demoted voices (reap hang, diagnosed via trylock probe);
(2) first victim rule (fair-share by per-instance count)
demoted the newest beds, which are the loud coherent
temple set: ambience burst32 -52 dB. Quietest-gain victim
(demote off-biome gain~0 beds first) converged.

Replay gate (must beat -13.1 dB baseline): ambience
burst32 +1.57 dB, repeat +0.33 dB (stock 0.19-0.26 strata;
played counts 463/420 held). Gold burst32 witness
-0.53 dB (bar was -0.52 dB class). Gates: engine build
clean, nativetest gated 39/39, banks 78/78, banktest
err=0, catalogue render (pass45 tag, identical patch
verified byte-for-byte after bisect excursions) 1917
pass. No emitter change (parity baseline untouched).

Live validation vs Pass 36 floor (`scenediff.py`,
reproduces the floor diffs exactly from the Pass 36
pairs): hall 127 rows vs floor 99; stock-vs-stock drift
94 rows, native-vs-native 91. Busy 3100 rows vs floor
2628; stock-vs-stock drift 1949 rows. Bed paths (the
demotion targets) are stable: ambience 1->1 row,
materials loops 1->1, liquid_droplet 37->34 (drift 39);
all increases sit inside stock-vs-stock drift magnitudes
(collision/gold +118 with drift 131; jetpack +199 with
drift 185). Verdict: no beyond-drift regression; LANDED
`6e959c4`, pushed.

Operational notes (scratch environment only): (a) live
runs block at frame 2 when the display sleeps (GL swap
waits on vsync; 0% CPU): wrap live runs in `caffeinate`
- this cost several bogus bisect cycles against Pass
36/37/38 code before isolation (stub backend hangs
identically, which is how audio was exonerated).
(b) At 08:34 a banktest re-verification passed the clone
game's `fmod.dll` path as its output-table argument,
overwriting it with table text; this postdated the
completed hall/busy captures (no live impact, NO_REQUEST
counts did not spike) and the clone dll was restored
from the owner copy (md5-verified). Clone banks were
md5-identical throughout.

### Unit B: f80 matrix at bench-max - ig hypothesis falsified, no landing

Harness: `mixprobe` (dualprobe copy, scratch) enumerates
event params (type-0 only, bench parity) and sets all to
max (bench var1), whole-render LEVEL both engines.
Cells: A stock/native comps live, ig applied; B stock
comp bypassed (post-routing master-tree walk, 3 DSPs)
+ native comp off (scratch hook), ig applied; C = B +
ig excluded full; Cs = B + ig excluded sign-scoped
(positive terms dropped); D/Ds = comps live + mutants.
Native mutants are scratch-copy hooks in
`clip_gain_db_of` only (sheet-master f80 path untouched).
Results (delta_db native vs stock, 60 steps):

| Event | ig dB | A live | B comp-off | C full-excl | Cs sign-excl |
|---|---:|---:|---:|---:|---:|
| potion_drink | +10 | +16.26 | +16.26 | +24.82 | +12.87 |
| jump_gravel | -8.5 | +6.52 | +6.59 | +15.02 | +6.59 |
| land_gravel | -16.5 | -0.87 | -0.87 | +15.63 | -0.87 |
| step_gravel | -28.5 | +3.46 | +3.46 | +30.97 | +3.46 |
| mimic_limb_attach | +4.5 | +0.88 | +0.88 | -0.40 | -0.40 |
| gazer/death | -13.5 | -2.54 | +4.74 | +6.30 | +4.74 |
| crystal lp0/0.5/1 (A) | 0 | -7.40/-6.44/+4.88 | -3.65/-3.53/+4.88 | n/a (ig 0) | n/a |

Findings: (1) Stock comp bypass changed stock levels by
<0.05 dB on every witness at bench-max (comp transparent
on these contents; bypass efficacy itself is proven by
the Pass 39 explosion control, -9.4 dB). The comp
confound is eliminated at the bench state. (2) Negative
gravel stays closed with ig applied (land -0.87) and
explodes without it (+15.6/+31.0): at bench-max, stock
renders negative ig as applied, whatever the default-
state walks' group staging suggested. (3) Potion: no ig
variant closes (best sign-excl +12.87, still hot).
Emitted clip sums for potion groups are +10/-13/-9.5/
-28 dB (bank table), which explains the mutant deltas
exactly (full-excl +8.9 dB aggregate, sign-excl -3.0 dB
aggregate via the gid548 group only). Held-outs:
mimic (+4.5) passes applied (+0.88) and sign-excluded
(-0.40); gazer (-13.5) is closest applied under live
comps (-2.54) and its native-comp engagement matches
stock's (B removes ~7.3 dB of native GR+makeup, landing
+4.74 comp-free). (4) Crystal comp-free residuals
persist (lp0 -3.65 dB with both comps off): not comp;
wet takeover above lp~0.7 stands.

Per the gate (witnesses close + held-outs pass +
gravel survives), the ig-term exclusion is NOT landed
in any variant, and the sign-discriminator hypothesis
is falsified at bench-max: mimic shows positive ig
applied-and-passing, gravel shows negative ig
applied-and-passing, potion is hot under every ig
treatment. Potion's locus is therefore re-scoped away
from ig f80 to the sheet/event staging named since
Pass 41 (dry-path sheet staging; no local params);
crystal's wet/dry staging locus stands with comp now
quantitatively excluded. The Pass 42/44/45 walk tables
remain valid as default-state staging records; their
bench-state interpretation is superseded by this
matrix (`matrix46.tsv` is the evidence base).

### Scorecard (Astra s3) and trajectory

Catalogue: 1917 (>=1900 PASS). Banks 78/78, gated
39/39, banktest err=0, emitter parity 30,246 unchanged
(no emitter change this pass). Extremes: 41 repeatable
(unchanged; demotion does not move bench lane). Live:
hall/busy validated within drift (Unit A). Replay
genuine current list: potion_drink (sheet/event
staging locus, ig falsified), crystal (wet staging,
comp excluded), ambience cave/hills scatterer
residuals, explosion distance +3.7 dB, snow borderline
median (+3.11 dB @100 trials). Blind A/B: outstanding
0/4. Preview label stays. Remaining: (1) potion/crystal
sheet-staging solo isolation (sheet-window/event-gain
mutant measurement in the mixprobe lane), (2) owner
blind listen.

## Pass 47 (2026-12-13, poc/integration): potion/crystal isolation, ambience table, explosion distance grid

Four ordered units. No code landed (all candidates held
at their gates; scratch probes in pass27 dir: mixprobe
tracer hooks, sampsolo2 decode levels, expgain walks,
drawprobe distributions, matrix runners). Catalogue/banks
unchanged (1917 / 78-78, verified by coordinator at
sprint start).

### Unit 1: potion_drink staging isolation - locus localized, no contained rule

Witnesses: +16.26 dB whole-render at bench-max (PASS 46
matrix cell A), distribution median +12.8 dB over 20
starts (drawprobe, lowpass=1; ranges disjoint: stock
0.00070-0.00159, native 0.00298-0.00471): systematic, not
draw variance. Isolation results, each measured this
unit: (a) decode levels identical (stock FMOD vs native
fsb5 energy ratio 1.000 on all 8 candidate samples,
carved-FSB solo renders); (b) native staging traced per
voice: dry gain is ZERO for all four clip groups
(busctrl curve -42 dB at lowpass=1 mutes dry by the
Pass 13 design) and audio rides the pre-fader lowpass
send only (send=0 mutant silences native entirely);
(c) stock dry is likewise absent (send-bypassed stock
render is silent, modulo the routing-send caveat);
(d) send-path gains traced identical to stock walks
(pair 0.3548, send level 0.0891251, LP alpha 0.164124 =
1500 Hz under the 2pi-fc law, FADERs unity, bus volumes
unity measured in-bus); (e) comp bypass/off no effect
(both sides, Pass 46). Timeline-window energy split
(stock WAV vs native WAV): early groups match
(-5.6..+3.4 dB across 0-150 ms windows) while the late
group gid549 (timeline pos 14160 frames, 295 ms) shows
native +20 dB over stock sustained across its window.
Native send gain for that voice is constant over its
life (traced), so stock attenuates the late timeline
group by a timeline-position staging term native does
not apply to the send path. Spectrum is flat +10 dB
with HF excess (4-8 kHz +17.5 dB): a gain term plus
filter-shape residue. Mutants measured and rejected as
unifying rules: global +5 dB return factor removal
(potion +10.92 but land_gravel breaks -0.87 -> -5.80),
send-LP cutoff forcing 750/300 Hz (potion closes only
at 300 Hz, land breaks -3.49; stock cutoff reads 1500
Hz at every lowpass value). NO landing per the
blast-radius rule: the missing term is localized to
late-timeline MUIT group staging on the send path;
scoped as the next isolation (per-group timeline gain
curves from bank data vs the send tap point).

### Unit 2: crystal wet/dry staging - staging correct, distribution-expected

Comp-free (both comps off) whole-render deltas across
the lowpass sweep (mixprobe, MODE=max + MIX_SET):
lp0 -3.65, lp0.25 -7.29, lp0.5 -3.53, lp0.75 -2.65,
lp1 +4.88 dB. Native staging traced per voice and
matched against stock walks at lp0/0.5/1: dry gain =
pair 0.211349 at lp0 (send 0), crossfade mid-sweep
(busctrl 0.866, send_gain 0.0559 at lp0.5), send-only
at lp1 (sendfp 0.11885); stock walks read identically
(Group Bus 0.211349, Send Level 0 -> 0.562341, Master
volume 1 -> 0). Distribution protocol (drawprobe, 20
starts): lp0 median +0.60 dB (range -10.23..+3.34,
staging exact), lp1 median +2.84 dB (range
-5.02..+14.28, wide sheet-draw overlap). Verdict:
crystal staging is correct in both paths; single-pair
residuals are draw variance (held-out lp0.25/0.75
inside the endpoint ranges). lp1 median +2.84 dB is
named borderline-watch, same class as snow (+3.11).
No code change. This closes the crystal locus scoped
since Pass 41/44/45 (comp quantitatively excluded in
Pass 46; staging now walk-verified).

### Unit 3: ambience biome residuals - per-biome table + blocker

Burst32 whole-render deltas post-v3 (dualprobe,
current tree): temple +1.64 (runs +0.33..+1.64),
cave +4.17 (was +7.36 pre-v3), hills +4.46 (was
+15.40), rain -0.26 (neutral guard holds), gold
burst32 -0.52 (witness exact). Demotion v3 absorbed
most of the cave/hills residual (rotation
distribution, not gain staging). Stock subgroup walks
(single instance, bench biome param): hills shows a
distinct subgroup at vol 0.223872 (-13 dB); temple
pattern 0.141 (Pass 39); cave/rain show no distinct
nonzero subgroup volume outside tails (virtual-group
volume reads are unreliable at 0 in this lane, same
anomaly as master-bus reads). Native per-layer
staging from the bank table (key22 parent-push
landed Pass 40): scatter layers -12..-1 carry gb
sums incl. parent f80 with pairs -20.5..0 dB by
layer. No contained additional rule derivable this
sprint: mapping layer-to-biome subgroup volumes in
burst context (real-channel subgroups only) needs
burstwalk-style measurement beyond single-instance
walks. Documented blocker; residuals +4.2/+4.5 dB
named remaining for cave/hills.

### Unit 4: explosion distance grid - documented curve table, no fit rule

Fresh identical-call grid (dualprobe DIST, size param
state; whole-render LEVEL). Deltas native-stock dB:
size5: dist0 -3.59, 100 +10.34, 300 +19.99, 375
+20.00, 500 +20.04, 512 +20.05, 650 both silent.
size8: -3.75, +10.33, +19.85, +19.86, +19.91, +19.90,
silent. size20: +0.62, +0.20, +4.65, +9.31, +9.32,
+9.32, silent. Dist0 sizes match history (mono
residual -3.6/-3.75 sizes 5/8, size20 +0.62).
Pass-41-era code (9ca347f build) reproduces the same
deltas (+19.18 size8@375): NO regression; the Pass 41
+3.72 dB witness was a different lane/state (windowed
metric) and is superseded by this grid for the
whole-render lane. Native attenuation matches its
linear rolloff law exactly (type 1, min 100 max 650:
measured -3.9 dB at 300, -6 dB at 512 on size8 =
(1-x) values); stock attenuates far beyond rolloff
(-27.5 dB at 300 size5) via Distance-cond layer
gating and the Distance GBUS curve in the seek
window. The residual is size-dependent (+20 dB
sizes 5/8 vs +9.3 dB size20 at 375+), so no contained
fit rule generalizes: documented curve table stands
(above), locus = seek-window Distance curve/layer
interaction on the stock side. Both silent at 650
(beyond max). No code change.

### Scorecard (Astra s3) and trajectory

Catalogue: 1917 unchanged (>=1900 PASS; no audio code
landed this sprint). Banks 78/78, gated 39/39,
banktest err=0, emitter parity 30,246 unchanged.
Extremes: 41 repeatable (unchanged; no bench-lane
impact). Live: none this sprint (no live-affecting
code change; clone game verified untouched, fmod.dll
md5 matches owner copy). Replay genuine current list:
potion_drink (late-timeline send-path staging term
localized to gid549-class groups, Unit 1), ambience
cave +4.17 / hills +4.46 (Unit 3 blocker; temple
+1.64, rain -0.26, gold -0.52 hold), explosion
distance curve table (Unit 4; size-dependent, no
fit rule), snow borderline median (+3.11 dB @100
trials, unchanged). Crystal CLOSED as
distribution-expected with correct wet/dry staging
(Unit 2; lp1 median +2.84 borderline-watch).
Demotion v3 landed Pass 46 stands. Blind A/B:
outstanding 0/4. Preview label stays. Remaining:
(1) potion late-timeline group staging term
(per-group timeline curves vs send tap), (2) ambience
per-scatterer subgroup set in burst context,
(3) explosion Distance seek-window curve interaction,
(4) owner blind listen.

## Pass 48 (2026-12-13, poc/integration): potion curve table, ambience burst subgroups, explosion held-out falsification

Three ordered units. No code landed (all candidates
held at their gates; scratch probes in pass27 dir:
sendwalk.c fine timeline reads, burstwalk.c burst
subgroup walks, mixprobe tracer/mutant hooks,
sampsolo2 decode levels). Catalogue/banks unchanged
(1917 / 78-78).

### Unit 1: potion per-group timeline curves - curve table, no landing

Stock send gain over timeline (sendwalk, lowpass=1,
40 single-update steps): SEND level constant
0.0891251 at every read; all channel volumes read 1.0
(fades are not reflected in GetVolume/DSP-param reads);
channel position rates match native base rates exactly
(0.87 gid548, 0.648 gid550). Bank key4 fade curves per
group (knots w0=frames, y, tan, w3=0 exponential):
gid548: (960,0,-0.2547)->(13632,1) and
(1440,1,+0.2547)->(24960,0); gid549:
(14160,0,-0.2547)->(37200,1); gid550:
(1440,0,-0.2547)->(24960,1); gid0:
(960,1,+0.2547)->(13632,0). Native applies these as
amplitude fades over event timeline position (traced
constant send gain; NOFADE mutant +20.56 dB vs +16.26
applied proves they engage). Mutants measured
(whole-render bench-max delta; land_gravel witness
-0.87 dB in all): clip-local fade timebase +15.74,
no-pitch-for-playlist-groups +15.52, linear fade shape
+13.78 (shape contributes -2.5 dB; rejected as a
global law change on catalogue-validated evidence
elsewhere). None closes potion (distribution median
would move +12.8 -> ~+10.3 at best, ranges remain
disjoint); per the gate, NO landing. Definitive
blocker: stock's effective per-group fade values are
not observable through FMOD volume/DSP-param APIs
(all reads static/unity), so the exact evaluation
(timebase/shape/tap-point) cannot be isolated without
group-solo stock renders (timeline-seek + subgroup
DSP isolation in the stock tree), which remain the
scoped next measurement. Potion stays genuine with
the curve table above as the evidence base.

### Unit 2: ambience burst-context subgroup set - table + blocker

Burst32 stock subgroup volumes (burstwalk, 32
instances, per biome param=1): temple dominant
subgroup 0.141254 (-17.0 dB, 87 channels) + direct
1.0 channels; cave 0.141254 (82); hills 0.223872
(-13.0 dB, 79); rain 0.186579 (-14.6 dB, 81; no 1.0
channels). Real-channel counts pin at 61-64 per stage
all biomes. Post-v3 burst32 deltas stand (temple
+1.64, cave +4.17, hills +4.46, rain -0.26, gold
-0.52). Native parent-rec scatter-layer products
(clin x buslin from bank table) span the same ranges
(layers -12..-1), but the layer-to-biome mapping and
native scatter-child (nested rec) subgroup products
per biome were not measurable this sprint (child
recs traced only as layer-0 parent voices in the
dualprobe lane; child events are nested targets by
guid, not name-addressable in the table without
SEG-target resolution). No contained rule across
>=3 biomes with held-out validation is derivable;
per-biome table stands as measured above + blocker
naming the missing measurement (burst-context
native child-rec subgroup products per biome via
SEG-target resolution). Guards hold: temple +1.64,
rain -0.26, gold -0.52 exact.

### Unit 3: explosion seek-window model - held-out falsification, documented table

Extra stock attenuation beyond native (stock_att -
native_att, dB, size-param state) from the Pass 47
grid: sizes 5/8 saturate at -23.6 dB by dist 300
(-13.9/-14.1 at 100); size20 reaches -8.69 by 375
(held-out vs 5/8 fit: miss by 14.9 dB); size45
measured this unit (dist0 delta -0.37 matches
history; dist375 extra -4.10 dB; miss by 19.5 dB vs
the 5/8 saturation fit). The size-independent
saturation model is falsified on both held-outs.
Extra attenuation is strongly size-monotonic
(-23.6 @5/8, -8.7 @20, -4.1 @45 at 375), consistent
with sheet-window weight dilution of a
Distance-gated layer set, but parameterizing it
requires identifying that layer set's windows,
which was not isolated. Per the brief: documented
curve table (Pass 47 grid + size45 cells above),
no-generalized-fit verdict. No code change; native
linear rolloff remains exact per Pass 28 law.

### Scorecard (Astra s3) and trajectory

Catalogue: 1917 unchanged (>=1900 PASS; no audio
code landed this sprint). Banks 78/78, gated 39/39,
banktest err=0, emitter parity 30,246 unchanged.
Extremes: 41 repeatable (unchanged). Live: none this
sprint (no live-affecting change; clone verified
untouched). Replay genuine current list:
potion_drink (fade evaluation form unobservable via
stock APIs; curve table in Unit 1), ambience cave
+4.17 / hills +4.46 (burst subgroup vols measured;
child-rec mapping blocker), explosion distance
(curve table complete incl. held-out 45; no
generalized fit), snow borderline median (+3.11 dB
@100 trials, unchanged). Crystal closed Pass 47;
demotion v3 (Pass 46) stands. Blind A/B: outstanding
0/4. Preview label stays. Remaining: (1) potion
group-solo stock renders (seek + subgroup isolation),
(2) ambience child-rec subgroup products per biome,
(3) explosion gated-layer identification, (4) owner
blind listen.

## Pass 49 (2026-12-13, poc/integration): group-solo capability, scatter-child products, gated PAN identification

Three ordered units (the Pass 48 named missing
measurements, built). No code landed; all candidates
held at gates. Scratch (pass27 dir): soloswalk.c
(stock subgroup isolation + timeline-seek attempts),
sendwalk.c, burstwalk.c, distwalk.c (3D-attrs walks),
mixprobe tracer/mutant hooks (SOLO_GID, SEEKPOS,
FADELOCAL/NOPITCHGRP/LINFADE/NOFADE from Pass 48).

### Unit 1: potion group-solo renders - capability measured, fade form still blocked

Harness: stock subgroup isolation (channel-volume
muting and group-volume muting give identical audio;
stock renders are draw-deterministic within a second)
+ native per-group gain forcing (MIX_SOLO_GID).
Subgroup traversal order prepends late-spawning
subgroups: mapping locked by channel rates is
[sub0=549 (rate 1.587, spawns 295 ms), sub1=548
(0.870), sub2=550 (0.648)] + direct gid0, verified by
rate reads (sub at step20 pre-spawn reads 548 at
445/update) and solo window energies. Timeline-seek
(capability test): SetTimelinePosition both pre-Start
and post-Start renders SILENCE in both engines (seek
does not spawn timeline clips in this SDK/harness) -
seek-based isolation is not available. Per-group solo
energies (single-draw caveat; glass candidates span
10 dB): stock mono-left E: gid549 0.304 (late window
dominant), gid548 0.0258, gid550 ~0.0004,
gid0 0.00235. Native solo LEVEL rms: gid548 0.00324,
gid549 0.00125, gid550 0.00259, gid0 0.00030. Stock
gid549 is thus LOUDER than native gid549 (~+5-8 dB
energy, draw-dependent) while native gid548/gid550
are far hotter than stock solos - the whole-event
+12.8 dB median is a per-group mixture, not a single
fade-form error, and single-draw solos cannot
separate fade form from candidate-draw energy
(10 dB glass spread). NO landing (Pass 48 mutants
remain the negative controls: clip-local +15.74,
linear shape +13.78, no-fade +20.56 whole-render).
Definitive blocker, exact missing capability:
5-seed group-solo distributions per group in both
engines (native seed via MIX_SEED hook built; stock
draws need per-run variation control) plus a
rate-locked subgroup mapping check per run; stock
fade values remain unobservable via volume APIs
(Pass 48) and seek cannot spawn clips (this unit).

### Unit 2: scatter-child subgroup products - table + mapping blocker

Stock burst32 subgroup vols (Pass 48): temple/cave
0.141254 (-17.0 dB), hills 0.223872 (-13.0 dB), rain
0.186579 (-14.6 dB). Native parent-rec layer
products (clin x buslin dB, bank table): hills vol
matches layer -2 exactly (-13.0 dB; also one
candidate in layer -1); temple/cave -17.0 dB has NO
native layer product (nearest -15.0 layer -7,
-20.5/-21 in layers -8/-1 tails); rain -14.6 dB has
no exact product (nearest -14.0/-15.0). Native
scatter children are nested-rec instances (own
child recs, layer 0 in child rec): burst-lane traces
capture only parent layer-0 voices (448 = 32x14) in
the 0.32 s dualprobe window; child staging products
per biome require SEG-target resolution (child
event guids -> paths -> clips) which the TSV does
not carry (STRGUID covers bus strings only).
Verdict: hills staging product is already exact
(residual +4.46 is rotation distribution, not
gain); cave has no -17 dB product anywhere in the
native layer sets (candidate missing term, unmapped).
No contained rule across >=3 biomes derivable.
Blocker named: SEG-target -> child-event ->
per-biome product table (emitter-side resolution or
runtime child-rec trace at mature timelines).
Guards hold: temple +1.64, rain -0.26, gold -0.52.

### Unit 3: explosion gated layer set - sheet-master subgroup PAN identified

Per-layer walks inside the seek window at dist375
(distwalk, listener/event 3D attrs set): at size8,
stock PAN Overall Gain reads split exactly two ways:
0.5 (event PAN 100/650 linear, matches native law)
and 0.0833333 on the sheet-master subgroup PAN
(min25/max300, inverse clamped 25/300) through which
both size8 subgroups route - an extra -15.6 dB at
375 that native lacks (native applies only the
event PAN). At size20 the 25/300 PAN subgroup does
not appear in walked stages (all PAN reads 0.5;
subgroup vols 0.00424/0.795256/1.03608 differ) -
the gated routing is size-dependent, explaining the
Pass 48 size-monotonic extra-attenuation trend
(-23.6 dB sizes 5/8, -8.69 size20, -4.10 size45 at
375; PAN component -15.6 dB at small sizes plus
Distance GBUS curve/layer-cond residue).
Channel counts and group vols are distance-invariant
in walks (attenuation lives in PAN Overall Gain,
not vols). PAN-only global application would break
held-out sizes 20/45 (predicted -15.6 dB vs actual
extra -8.69/-4.10): NOT landed. Scoped rule path:
resolve per-voice sheet-master MBUS PAN
(BEFBUS type27 on the subgroup guid) in emitter +
native subgroup rolloff application + replay
distance held-outs; gated set itself is now
identified (table above), closing the unit as
identified-subset + documented implementation path.

### Scorecard (Astra s3) and trajectory

Catalogue: 1917 unchanged (>=1900 PASS; no audio
code landed this sprint). Banks 78/78, gated 39/39,
banktest err=0, emitter parity 30,246 unchanged.
Extremes: 41 repeatable (unchanged). Live: none
(no live-affecting change; clone fmod.dll md5
verified matching owner copy). Replay genuine
current list: potion_drink (per-group solo mixture
measured; fade form blocked on seek-spawn
capability + 5-seed solo distributions), ambience
cave +4.17 (no -17 dB native product exists; child
mapping blocker) / hills +4.46 (product exact;
rotation-distribution residual), explosion
distance (gated PAN subgroup identified; per-size
routing), snow borderline median (+3.11 dB @100,
unchanged). Crystal closed Pass 47; demotion v3
Pass 46 stands. Blind A/B: outstanding 0/4.
Preview label stays. Remaining: (1) potion
5-seed group-solo distributions + rate-locked
mapping, (2) ambience SEG-target child product
table, (3) explosion sheet-master PAN emitter+
native implementation with replay-dist held-outs,
(4) owner blind listen.

## Pass 50 (2026-12-13, poc/integration): sheet-master PAN landed, potion distributions, SEG resolution, hills rotation

Unit 1 landed (`107c72b`). Units 2-3 measured, no
code change. Scratch (pass27 dir): sheetpan_probe.py,
segmap2_probe.py (layer/biome mapping), soloswalk.c,
distwalk.c, mixprobe hooks (SOLO_GID, MIX_SEED).

### Unit 1: sheet-master subgroup PAN - LANDED

Implementation (data-driven, no size conditionals):
both emitters append sheet-master MBUS PAN
(min/max/rolloff from the sheet MBUS fx chain,
BEFBUS type27, last-wins mirroring EVENT PAN
resolution) to SHEETMASTER rows when present; native
parses per-clip sheet PAN (SHEETMASTER trailing
fields, has_sp zero-init safe) and applies
rolloff_gain at the sheet stage in the mixer.
Parity exact: 30,246 records both emitters
(numeric float32 compare), SHEETPAN rows identical
7/51 sheet masters carry a PAN: explosion layer6,
explosions/nuke 9, explosions/old/box 5 (all
25/300 inverse) and four materials layers
(9.6/100, 100/200 tapered). Validation grid
(whole-render, size-param state, baseline Pass
47/48): sizes 5/8 close from +20.0 dB to +4.0/-1.7
dB at dist 300-500 (dist100 +10.3 -> -0.6/-1.7);
sizes 20/45 bit-identical to baseline (+9.31/+3.72
at 375; no PAN voices at those sizes - falls out of
sheet-window data); held-outs size14 (+1.48@200,
+9.29@375/450 = 20-class behavior) and size30
(-0.44@200, +3.72@375/450 = 45-class) behave per
model; dist0 deltas identical to baseline
(-3.59/-3.75/+0.62/-0.37) and dist650 both-silent
preserved. Gates: engine build clean, gated 39/39,
banks 78/78, banktest err=0, catalogue 1918
(1917+1 variance flip). Residual explosion
distance = GBUS Distance curve/layer-cond term
(size20 class +9.3 dB at 375+), separate locus,
documented. LANDED `107c72b`, pushed.

### Unit 2: potion 5-seed group-solo distributions - definitive blocker stands

Stock solo energies are deterministic across
repeated processes (identical to 5 digits x5 runs:
549=0.30443, 548=0.02580, 550=0.00047, gid0=0.00235
mono-left E with corrected rate-locked mapping
[sub0=548@0.870, sub1=550@0.648, sub2=549 pre-spawn]
- note this corrects the Pass 49 traversal-order
assignment). Native seed distributions (5 seeds):
gid548 point-identical (rms 0.00255984), gid549 two
draw values (0.000727/0.001248), gid550 three
(0.00259/0.00277/0.00465), gid0 constant. Per-group
median energy ratios (native/stock): gid548 +8.9 dB
(native hotter; draw caveat, glass spread ~10 dB),
gid550 +9.0 dB (native hotter; stock solo ~silent),
gid549 -8.0 dB (stock hotter; native fade-in
suppresses), gid0 +1.7 dB (match). No tested fade
form (clip-local, linear shape, no-fade, pitch-off:
Pass 48 controls) reproduces the per-group pattern
(stock fade-ins for 549/550 attenuate far beyond
any evaluated form: gid549 -20 dB, gid550 -9 dB vs
native event-eval; gid548 agrees within draws).
Full-event median stays +12.8 dB (no rule closes);
land_gravel witness holds under all mutants.
Definitive blocker stands with distribution tables
as evidence: stock fade evaluation form remains
API-unobservable (volume/DSP reads static, seek
non-spawning Pass 49); next capability would be
group-solo renders with per-group stock draw
control (stock draws are process-deterministic,
so candidate-forced stock draws are needed).

### Unit 3a: SEG resolution + cave product - mapping table, no rule

Scatter children are playlist samples on the parent
event (layer=-idx CLIP rows), staging already in
table via Pass 40 parent-push. Layer-to-family
mapping via candidate sample names (segmap2): L-1
temple (parent f80 -13.0), L-2 level_04 (-10.0),
L-3 rainforest (0.0), L-4 vault (-3.0), L-5 level1
(0.0), L-6 fungi_cave (-15.0), L-7/L-10 outside_wind
(-10.5), L-8 level_03 (-20.5), L-9 level_02 (0.0),
L-11 crypt (-3.0), L-12 wand_cave (-8.0). Stock
subgroup vols vs native parent f80: hills -13.0 =
L-1 parent (but hills samples are L-2 level_04,
parent -10; L-2 clip product -13.0 exact);
temple/cave -17.0 matches no parent f80 (nearest
L-6 fungi -15.0, L-8 -20.5) and no clip-pair product;
rain -14.6 matches no parent (nearest L-6 -15.0
fungi, L-7/L-10 -10.5 wind). Cave's -17.0 dB
subgroup staging has no native counterpart value:
candidate missing term is subgroup GBUS pair
staging beyond the clip pair surface, but biome
assignment for cave (fungi_cave vs wand_cave vs
level_02/03) and rain (rainforest vs level1 vs
wind) is not proven by names alone (key22 CTRO
param resolution still missing: all 12 key22 PROPs
share param guid 6bb3a5fc, path-unresolved).
No contained rule; guards temple +1.64 / rain
-0.26 / gold -0.52 hold (no change made).

### Unit 3b: hills rotation distribution - documented residual

Stock burst32 rotation (burstwalk, hills):
per-instance realpos spreads tight by stage 3
(min 3 / median 3 / max 4, mean 3.5; cave mean 4.2,
temple 2.8, rain 1.1) - fair-share confirmed.
Native per-instance real distribution is not
cleanly measurable with the current tracer
(sampled last-seen gain collapses to exactly
1/instance at steps150, a sampling artifact;
delta grows +4.46@60 steps -> +11.2@150 steps,
qualitatively consistent with rotation divergence
but no distributional rule measurable). No
demotion-distribution adjustment landed (no
measured rule; live gate would be required).
Hills residual +4.46 dB (60-step lane) stands
documented; blocker = native burstwalk-equivalent
per-instance real-set trace at mature stages.

### Scorecard (Astra s3) and trajectory

Catalogue: 1917 -> 1918 (Unit 1; >=1900 PASS).
Banks 78/78, gated 39/39, banktest err=0, emitter
parity exact 30,246 (SHEETPAN fields added, line
count unchanged). Extremes: 41 (rank pass50 hot
38 - unchanged class). Live: none this sprint
(no live-affecting change beyond Unit 1 dist-only
term; clone fmod.dll md5 verified). Replay genuine
current list: potion_drink (per-group distribution
tables; fade form blocked on stock draw control +
API observability), ambience cave (no -17.0 dB
native staging value exists; biome-layer mapping
unproven) / hills rotation residual (product
exact; distribution divergence qualitative),
explosion distance residual GBUS-curve term
(+9.3 dB size20-class at 375+; sheet PAN closed
sizes 5/8), snow borderline median (+3.11 dB
@100, unchanged). Crystal closed Pass 47;
demotion v3 Pass 46 stands. Blind A/B:
outstanding 0/4. Preview label stays. Remaining:
(1) potion stock candidate-forced solo draws,
(2) ambience key22 CTRO biome-param resolution,
(3) explosion GBUS Distance curve layer set,
(4) hills native rotation trace, (5) owner blind
listen.

## Pass 52 (2026-12-13, poc/integration): spawn-trace split, hills producer-pos trace - FINAL bounded sprint

Two ordered units ("build the named missing
measurements"). No code landed this sprint (Unit 1
implementation attempted in three variants, all
reverted to HEAD after overshoot; tree verified
byte-identical behavior: size20@375 +9.31 and
size8@375 -1.72 restored exactly). Scratch (pass27
dir): distwalk.c, solodraw.c, segmap2_probe.py,
mix_native.c tracer hooks (TRACE_ROT producer-pos).

### Unit 1: explosion spawn-trace - cond split identified, route-split blocker

Spawn evidence (size20, dist375 vs dist0 walks +
windowed WAV energies): stock branch (subgroup vol
~1.0 decaying at dist0) never spawns at 375 across
all stages to 4.3 s; SEND (SEFB 58f42173 to
bus:/distant_reverb, curve ((0,-42),(120,-4)) over
the GLOBAL automatic Distance param be527d13/
ad71dfb2, range [0,1500]) activates at 375 from
stage 0 (level 0.630957 = -4 dB clamp). Bank cond
records: explosion sheet layers carry TWO
Distance params - per-event automatic 8fb332b3
(range [0,400], seek-smoothed in stock per Pass 41)
and global be527d13 (range [0,1500]) on L3/L4/L8/L9
conds ([0,340] / [200,1500]). Stock evaluates the
global-param conds and send curve at INSTANT
distance (branch absent from stage 0; send clamped
at first read); per-event automatics seek-smooth
(Pass 41 layer4). Native variants measured (tree
builds, whole-render deltas @375): (i) cond-only
instant (global branch in cond_param_value):
-28.76 dB (overshoot: L3/L8 spawn but their GBUS
send-curve multiplies dry cg at smoothed ~0 =
-42 dB mute); (ii) cond+cg instant
(auto_param_final global branch): -28.76 dB
identical (dry-curve at instant mutes instead);
(iii) full (busctrl/send_ctrl global binding):
-28.76 dB (native distant_reverb send routing
absent: SEFB target is not bus:/lowpass, so native
send stays dead while dry mutes). Root cause
beyond conds: native cg loop multiplies GBUS-chain
send-route curves into DRY clip gain (route
conflation); stock routes send curves to the send
path only and dry curves at smoothed distance.
Binders identified: global-automatic registry
(param path "parameter:/distance" exact, 1 of 4
automatic ids), send_ctrl CTRO binding for global
params, distant_reverb SEFB routing. All partial
fixes overshoot worse than baseline (+9.31);
reverted in full (git checkout, spot-verified
+9.31/-1.72). NO landing. Definitive blocker
structure: (a) cond instant-vs-smoothed split by
param class (global automatic vs per-event copy)
is data-identifiable and implemented-ready,
(b) GBUS route split (dry cg vs send gain) and
(c) distant_reverb SEFB send routing in native
are the missing capabilities gating (a).

### Unit 2: hills native producer-pos rotation - distribution matches, no adjustment

Native burstwalk-equivalent trace built (mixer
producer-pos hook: per-instance real =
started && !virtual && ring advancing, sampled
per second under VOICE_LOCK). Hills burst32 over
7 s: exactly 2.00 real/instance every snapshot
(min=med=max=2, total 64 = cap, 384 virtual),
perfectly uniform fair-share. Stock stage-3
fair-share (Pass 51: min3/med3/max4 by realpos
heuristic; sysreal 61-64) matches at the
real-count mean (64/32 = 2.0 both engines). The
hills burst32 delta is stock-variance-dominated:
identical native renders (rms 0.124368 both runs)
against stock rms 0.0397-0.0832 across runs
(deltas +3.50..+11.23 dB by run/steps), i.e.
rotation-phase/draw variance, not a native
distribution skew. No measured distributional
delta exists to correct; NO demotion adjustment,
no live validation required. Hills residual
reclassified: distribution-matched, burst32
single-pair delta is stock-phase variance
(same class as snow/collision reclassifications).

### FINAL scorecard (Astra s3) and trajectory

Catalogue: 1918 (Pass 50 landed sheet-master PAN;
1917 trajectory held >=1900 throughout final
sprints). Banks 78/78 (identities never grew).
Gated 39/39. banktest err=0. Emitter parity exact
30,246 (SHEETPAN fields added Pass 50, line count
unchanged; verified C vs Python float32-packed).
Extremes: 41 repeatable (40 hot + 1 quiet; 25
music keys are bench-lane stream-lag artifacts
per dualprobe MATCH witnesses and are separated
from the genuine subset in every scorecard since
Pass 40). Live: last validated Pass 46 (hall 127
vs 99 floor / busy 3100 vs 2628, within
stock-vs-stock drift 94/1949; scenediff reproduces
Pass 36 floors exactly). Blind A/B: outstanding
0/4 (pairs prepared in scratch pass27/ab/, KEY
sealed; never consumed).

Genuine list (final): potion_drink (definitive
blocker: fade form API-unobservable, no
candidate-force API in 2.01.23); ambience cave
(missing -17.0 dB native staging value; key22
CTRO biome-param resolution open - shared param
guid 6bb3a5fc path-unresolved); hills (product
exact, distribution matched this sprint -
burst32 delta is stock-phase variance);
explosion distance (sheet PAN closed sizes 5/8
Pass 50; GBUS residue +9.3 dB size20-class at
375+ blocked on route-split + distant_reverb
send routing); snow borderline median (+3.11 dB
@100 trials, ranges overlap). Closed en route:
crystal (Pass 47, distribution-expected),
explosion sheet PAN (Pass 50, landed), demotion
rotation (Pass 46 v3, landed + live-validated).

Remaining, explicitly split:

(a) Documented definitive blockers / scoped
measurements (engineering-owned):
- Potion fade-form isolation: stock
  candidate-forced draws (no API hook exists)
  or per-group stock spawn traces at matched
  candidates; fade values remain API-unobservable.
- Cave key22 CTRO: resolve shared param guid
  6bb3a5fc to biome parameter path (PRMB/CTRO
  walk), then per-biome staging products.
- Explosion GBUS route split: dry-cg vs
  send-gain classification of GBUS-chain ctrls +
  distant_reverb SEFB send routing; then the
  global-vs-local automatic cond split (Unit 1
  evidence ready: conds on global param are
  instant in stock, per-event automatics smooth).
- Hills native rotation: closed as
  distribution-matched (no further work unless
  a burst32 median protocol over >=20 starts
  shows systematic offset beyond stock variance).

(b) Owner-gated items (no engineering action
without owner):
- Owner blind listen 0/4: sealed pairs in
  scratch pass27/ab/ (+ KEY.txt); consumption
  requires owner sessions.
- Firelight draft: pass27/firelight-draft.md
  untouched/unsent by design; send decision is
  the owner's.
- Preview label: stays until owner blind
  evidence exists.
- Transition/pause pair capture: blocked per
  Pass 34 (no contained route found; not forced
  in any sprint since).

## Pass 51 (2026-12-13, poc/integration): GBUS stage evidence, potion candidate distributions, SEG mapping, hills rotation

Three ordered units. Unit 1 measured (no landing,
scoped rule path); Unit 2 distributions complete
(definitive blocker stands with tables); Unit 3
mapping + rotation tables, no code change. Scratch
(pass27 dir): distwalk.c, solodraw.c (rate-locked
subgroup targeting + PLAYED capture), segmap2_probe.py,
sheetpan_probe.py, mixprobe hooks.

### Unit 1: GBUS Distance-curve residue - stage evidence, no landing

Per-stage walks at size20 dist0/375/500 (distwalk):
group vols identical across distances; event PAN
Overall reads 1 / 0.5 / 0.272727 exactly on the
native linear law. Two distance-dependent structures
appear: (a) a SEND DSP activates at dist>=375
(Send Level 0.630957 = -4.0 dB, the ((0,-42),
(120,-4)) SEFB send_ctrl curve clamp, curve owner
identified in bank data: SEFB 58f42173 PROP key0
curve 00353a30); at dist0 all sends read 0. (b) A
whole subgroup branch present at dist0 (vol ~1.0
decaying 0.999->0.385->0.184 over stages 0-2) is
absent at dist375 from stage 0 - instant-Distance
spawn gating in stock. Windowed stock/native WAV
energies at 375 show the extra attenuation present
from the first 100 ms (+11.5 dB) and sustained
(+12-14 dB windows), i.e. onset-instant, not a
seek-window transient; native evaluates the
corresponding busctrl/cond stages at seek-smoothed
Distance (Pass 41) while stock's branch gating and
send activation read instant Distance. No dry-mute
is visible in FADER reads (all Overall Gain = 1);
the -8.69 dB (size20@375) composite decomposes as
missing-branch share + send-routing change, but
the branch layer identity (which clips, which cond
site - timeline clip cond vs sheet spawn cond -
and why Pass 41 layer4 spawns smoothed in stock
while this branch gates instant) is not isolated.
No contained rule landed (any instant-vs-smoothed
split by cond site risks the Pass 41 layer4 fix and
the collision dist cells); scoped next measurement:
per-layer spawn traces at dist375 in stock
(subgroup->layer mapping in walk) vs native clip
spawn sets. Curve table (Pass 47 grid + 45 cells)
stands as the evidence base.

### Unit 2: potion candidate-stratified solo distributions - blocker stands

Capability built: solodraw (stock sequential solo
starts, subgroup muting, rate-locked target picking
at step35 - traversal order varies per run, picking
by measured channel rate; PLAYED-name capture;
DSP-clock WAV slicing) + native seed sweeps with
PLAYED names. Stock draws vary per start in-process
(deterministic per process restart in Pass 50 was
same-second seeding). Per-group solo medians
(native/stock energy ratio, leak-excluded slices):
gid548 +10.52 dB overall, **+9.78 dB same-candidate**
(glass_potion_small_01: stock med 0.021158 n=4,
native med 0.201301 n=12 - the clin +10 dB absence
signature from Pass 42 walks, now isolated);
gid550 +12.35 dB (stock fade-in near-absent);
gid549 +8.38 dB (stock hotter - native fade-in
suppresses; correct-pick iters only, n=8);
gid0 +1.95 dB (match). No evaluated form (event-
eval, clip-local, linear shape, no-fade, pitch-off;
Pass 48 controls) reproduces the per-group pattern:
clip-local predicts gid549 -11 dB (measured -8.4
draw-adjusted) but gid550 -0.8 dB (measured -12.4).
Sign-scoped ig exclusion (Pass 46 Cs +12.87) fixes
only gid548's share and cannot close the
fade-in groups. Full-event median stays +12.8 dB;
NO landing. Definitive blocker, exact missing
capability: stock candidate-forced draws are not
available (no candidate-force API in 2.01.23;
draws are process-seeded), and stock fade values
remain API-unobservable (volume/DSP reads static,
seek non-spawning Pass 49) - per-group attribution
for the shared step_water pool (549/550) also rests
on PLAYED order, not a force hook.

### Unit 3a: SEG/key22 resolution - mapping table, no rule

Layer-to-family mapping via candidate sample names
(segmap2_probe): L-1 temple (parent f80 -13.0),
L-2 level_04 (-10.0), L-3 rainforest (0.0),
L-4 vault (-3.0), L-5 level1 (0.0), L-6 fungi_cave
(-15.0), L-7/L-10 outside_wind (-10.5), L-8
level_03 (-20.5), L-9 level_02 (0.0), L-11 crypt
(-3.0), L-12 wand_cave (-8.0). Stock subgroup vols:
temple/cave -17.0 dB matches NO parent f80 and no
clip product (nearest parent L-6 -15.0, pair -15.0
L-7); hills -13.0 = L-2 clip product exact (parent
-10.0 + pair -3.0) and L-1 temple parent coincidentally;
rain -14.6 matches no parent/product (nearest
L-6 -15.0). All 12 key22 PROPs share param guid
6bb3a5fc (path-unresolved in strings; biome
identity must come from curve shapes over biome
params, CTRO param resolution still missing).
Cave biome-layer assignment (fungi_cave vs
wand_cave vs level_02/03) unproven by names.
No contained staging rule; guards unchanged
(temple +1.64, rain -0.26, gold -0.52).

### Unit 3b: hills rotation - stock measured, native trace artifact-bound

Stock burst32 rotation (burstwalk): fair-share
confirmed per biome (stage3 per-instance realpos:
hills min3/med3/max4 mean3.5; cave mean4.2;
temple 2.8; rain 1.1). Native per-instance real
distribution could not be cleanly measured: the
mixer tracer (gain>0.001, !virtual, last-seen per
voice) collapses to exactly 1/instance at
steps150 - a sampling artifact (busctrl-zeroed
voices dominate last-seen samples), while the
delta grows +4.46@60 steps -> +11.2@150 steps,
consistent with rotation divergence but not
quantifiable per-instance. No demotion adjustment
(no measured distributional rule; live gate would
also be required). Hills residual documented;
blocker = native burstwalk-equivalent per-instance
real-set trace at mature stages (producer-pos,
not gain-sampled).

### Scorecard (Astra s3) and trajectory

Catalogue: 1918 unchanged (no audio code landed
this sprint; >=1900 PASS). Banks 78/78, gated
39/39, banktest err=0, emitter parity exact
30,246. Extremes: 41 repeatable (unchanged).
Live: none this sprint (clone fmod.dll md5
verified). Replay genuine current list:
potion_drink (per-group distributions measured;
fade form blocked on stock candidate forcing +
API observability), ambience cave (no -17.0 dB
native staging value; biome-layer mapping
unproven) / hills rotation residual (product
exact; distribution qualitative), explosion
distance GBUS residue (branch+send stage
evidence; cond-evaluation split unresolved),
snow borderline median (+3.11 dB @100,
unchanged). Crystal closed Pass 47; demotion
v3 Pass 46 and sheet-master PAN Pass 50 stand.
Blind A/B: outstanding 0/4. Preview label stays.
Remaining: (1) potion stock candidate forcing
or per-layer spawn-trace equivalent,
(2) ambience key22 CTRO biome-param resolution,
(3) explosion branch-layer spawn identification,
(4) hills native rotation trace, (5) owner blind
listen.

## Pass 53 (2026-12-15, poc/integration): capped repeats/missing diagnosis - playlist anti-repeat witness landed

Bounded diagnosis per AUDIO-PASS-55 section 1 (owner
report: audible repeats / missing sounds). Evidence
restored from archive-pass53 (pass24/pass27 scratch;
blind key tar NOT extracted, remains sealed).
Capture: hall scene (frame 900) x2 stock + x2 native,
same seed/reset, serialized caffeinated runs on the
cloned game (fmod.dll md5 verified before/after,
matches owner). Note: frozen stock bench oracle
f.tsv was not in the Pass 54 archive restore
(astra-audio2 scratch excluded); a fresh stock bench
render was generated for catalogue gates (see Unit 2
trajectory note).

### Witness table (symptom -> mechanism -> identical-call result)

| # | Symptom (captures) | Mechanism tested | Identical-call result | Verdict |
|---|---|---|---|---|
| 1 | Player footstep/jetpack sounds absent in some native runs (scenediff NO_REQUEST x14 native/native) | (a) voice pressure / admission miss | Guest divergence proven: start-op counts per path differ run-to-run in ALL engines (stock step_gravel 0 vs 10 across its own two runs; native2 start ops = 0 for the same paths). No start op = no audio-side miss. Cross rows (81-125) within self-row ranges (82-100). | KILLED as audio witness (guest/scene lead). Mixed-pressure identical-call test (0/32/64/96 beds) not executed within cap - scoped, no witness generated. |
| 2 | Audible candidate repeats (owner symptom class) | (b) playlist repeat bias | drawprobeN serial stats (100 starts x3 streams/engine, collision/rock): stock adjacent-equal **0.0000** both layers (pool 5/4); native **0.191 / 0.281** (inside iid shuffle envelopes). Stock form = no-immediate-repeat (aligned-block violations ~50% kill shuffle-bag). Held-out collision/wood: stock 0/99, native pre-fix iid, post-fix 0/99. | **CONFIRMED + FIXED** (`cc4b3d1`): per-(event,group) last-pick exclusion in timeline/sheet/scatter picks. Post-fix native adj-eq 0/99 both rock layers + wood held-out. |
| 3 | Shortened loop tails (LOOP_TRUNCATED x3 cross) | (c) timeline-end deferral (Pass 38) | No duplicate-onset or post-stop-survival pattern in captures beyond 3 single-instance truncations inside guest-divergence noise (stock/stock self rows same classes). Identical-call restart schedule (stop/restart at +/-1 update PCM onset count) not executed within cap. | No witness generated; unresolved-scoped. PLAYED-vs-heard distinction for these rows rests on scenediff life-upd joins, not PCM (loopback unavailable; offline PCM only via identical-call lane). |

Planted controls: detector chain re-verified this
sprint via drawprobeN identical-call runs (stock and
native PLAYED/name streams both captured; the
Pass 36 DUAL_PLANT_STOP/PLANT_DB controls remain the
detector calibration for missing/attenuated starts).

### Unit 2 verdicts

(a) Voice pressure: no audio-side witness in paired
captures; all NO_REQUEST rows trace to guest
request divergence (start-op absence). Mixed-
pressure identical-call test remains the scoped
follow-up (spec priority 1 follow-up not executed
within cap).
(b) Playlist repeat bias: **CONFIRMED mechanism**
(stock no-immediate-repeat, native iid-with-
replacement) and **fixed** (`cc4b3d1`): identical-
call serial stats post-fix match stock form
exactly (adj-eq 0/99 rock both layers, wood
held-out 0/99). Gates: build clean, gated 39/39,
banks 78/78, banktest err=0, parity exact 30,246
(no emitter change). Catalogue vs fresh stock
oracle (frozen f.tsv lost in Pass 54 consolidation;
re-rendered this sprint): pre-fix native 1917
pass -> post-fix 1901 pass on the SAME oracle
(-16 band-edge candidate reshuffle; hot 41->40,
quiet 1->0, extremes unchanged; gate >=1900 holds
with thin margin - flagged). LANDED `cc4b3d1`.
(c) Timeline-end deferral: no witness isolated in
captures; identical-call schedule test scoped
(deferred restart/stop/loop-wrap PCM onset counts).

### Scorecard addendum

Catalogue 1918 (frozen oracle, Pass 52) -> 1901
(fresh oracle, this fix; same-oracle delta -16
reported honestly above). Banks 78/78, gated
39/39, parity 30,246, extremes 41 unchanged.
Live captures this sprint: hall x4 (2 stock +
2 native), clone md5 verified, none left running.
Blind listen 0/4 untouched. Remaining: owner-gated
items per Pass 52 split (blind listen, Firelight,
preview label) plus scoped measurements (mixed-
pressure identical-call, deferral schedule,
potion candidate forcing, cave key22 CTRO).

## Pass 56 (2026-12-15, poc/integration): send-path audit, cave nested-GBUS curve found (no landing)

Follow-up to Pass 55 (fade form native-identical).
Two scoped units, then stop for the merge endgame.
No code landed (Unit 1 variants previously reverted
stand; Unit 2 mechanism identified but not
contained-proven). Scratch: sampsolo3.c windowed
envelopes, segmap2_probe.py, sheetpan_probe.py.

### Unit 1: potion send-path staging audit - return factor confirmed, residual scoped

Paired decomposition (drawprobeN potion 20 iters,
candidate energies from decoded lp2 envelopes):
meas/pred energy ratio native/stock median
12.85x (+11.09 dB) beyond candidate draws.
Component measured by mutant: the hardcoded +5 dB
SFX return factor (mix_sfx x1.77827941) accounts
for exactly -5.08 dB when removed (whole-render
+15.92 -> +10.84, scratch mixprobe lane) - but
removal breaks land_gravel (-5.80, Pass 47
negative control), so the factor is load-bearing
for the gravel send path and is NOT removed.
Residual ~+6 dB beyond return factor: traced
native send products match stock walk reads
exactly (pair 0.3548, send 0.0891251, LP alpha
0.164124 = 1500 Hz, return unity) and fade/clin
match per Pass 55, leaving LP-return law details
(single DSP vs native double cascade at this
cutoff) and master-chain order as the remaining
candidates - not isolated within budget. Per-group
send-product table ( clin x pair x send, native
traced = stock walk): 548: 3.162x0.3548x0.0891 =
0.0999; 550: 0.335x0.3548x0.0891 = 0.0106; 549:
0.224x0.3548x0.0891 = 0.00708; gid0: 0.0398x
0.3548x0.0891 = 0.00126 - identical both engines.
Verdict: NO landing (return-factor removal breaks
the land witness; residual unisolated). Next locus:
return-bus DSP metering (Pass 56 A3 explosion-style
taps on the lowpass return, potion-sized signals).

### Unit 2: cave subgroup FADER hunt - nested-GBUS curve found, no landing

Authoritative biome mapping (CTRO param guid ->
spooky id -> ambience PARAM name): temple L-1
(parent -13.0), snowcastle L-2 (-10.0), rainforest
L-3 (0.0), vault L-4 (-3.0), cave L-5 (0.0),
fungicave L-6 (-15.0), desert L-7 (-10.5),
snowcave L-8 (-20.5), excavationsite L-9 (0.0),
hills L-10 (-10.5), crypt L-11 (-3.0), wandcave
L-12 (-8.0). No scatterer keys to the rain param.
Stock subgroup vols (single-instance walks,
reproduced burst values): cave subgroup 0.707946
(-3.0 dB, present only in cave walk), temple
0.141254 (-17.0 dB), rain 0.186579 (-14.58 dB);
all FADER DSP reads unity (vol is busctrl/group
automation, not FADER params). Locus FOUND for
cave: the scatterer's nested GBUS (9f5dd65f...)
carries a key0 PROP whose curve over the cave
param reads (0,-42) -> (1,-3): at cave=1 it gives
exactly -3.0 dB, matching the subgroup vol with
parent 0.0 and pair 0.0. Native misses it because
the emitter CLIPBUS chain for automated-volume
parents carries the CTRL guid (a41aa354...) where
native busctrl resolution expects GBUS own guids -
the curve never binds. Hills nested GBUS carries
TWO key0 curves (hills param (0,-42)->(1,+6) and
altitude_normalized plateau +6 at 0) which do NOT
sum to the measured hills subgroup -13.0 dB under
any simple combination (parent -10.5 + curves
would give up to +1.5 dB): hills subgroup
attribution/combination remains unresolved, so a
chain-resolution fix cannot be validated across
>=3 biomes this sprint (temple curve (0,-42)->
(1,0) also does not explain its -17.0 subgroup
vol against parent -13.0). NO landing. Scoped
fix path recorded: native CLIPBUS resolution
fallback for ctrl-guid chain entries (direct
BusCtrlDef from ctrl_by_guid) + per-biome
validation (cave burst delta, hills/temple/rain
guards, gold witness) before any landing.

### Final scorecard addendum

Catalogue 1901 (fresh oracle, standing; no audio
code landed since Pass 53 fix). Banks 78/78,
gated 39/39, parity 30,246, extremes 41. Live:
diagnosis captures Pass 53 (hall x4) stand as
last live set; no live runs this section.
Genuine list (final): potion (fade native-
identical; send-path residual ~+6 dB beyond the
load-bearing +5 dB return factor scoped to
LP-return law), cave (nested-GBUS -3 dB curve
found, chain-resolution fix scoped), hills
(distribution-matched, closed Pass 52),
explosion GBUS residue (route-split +
distant_reverb routing scoped, Pass 52),
snow borderline (unchanged). Remaining split
unchanged: (a) scoped engineering measurements
above; (b) owner-gated items (blind listen 0/4,
Firelight, preview label, Mod Settings
implementation via UI lane handoff b3-handoff.tar.gz).

## Pass 55 (2026-12-15, poc/integration): potion fade form measured native-identical, cave biome mapping resolved, no further landing

Final bounded audio sprint (coordinator endgame
instruction: potion pilot verdict + A3 probes as
budgeted, then stop; settings lane handed off in
Pass 54). No code landed this section (Unit 1
variants reverted; tree at HEAD behavior verified).

### Unit 1 (Pass 56 A3-1): explosion spawn-trace - cond split identified, route-split blocker (reverted variants)

Spawn evidence (size20 walks + windowed WAVs):
stock branch (subgroup vol ~1.0 decaying at dist0)
never spawns at dist375 (all stages to 4.3 s);
SEND (SEFB 58f42173 -> bus:/distant_reverb, curve
((0,-42),(120,-4)) over GLOBAL automatic Distance
param be527d13/ad71dfb2 range [0,1500]) active at
375 from stage 0 (0.630957 clamp). Bank cond
records identify the split: per-event automatic
Distance (8fb332b3, [0,400]) seek-smooths in stock
(Pass 41); global-param conds/curves read INSTANT.
Native variants measured (whole-render @375):
cond-only instant -28.76 dB, cond+cg instant
-28.76 dB, full binding -28.76 dB (all vs +9.31
baseline size20; size8 -1.72 unaffected in all).
Root cause of overshoot, traced: GBUS-chain curves
multiply into dry clip gain in native cg loop
(send-route curve at smoothed ~0 mutes dry at
-42 dB; instant dry curve mutes at 375), and the
distant_reverb SEFB send route does not exist in
native (send dead while dry mutes). ALL variants
reverted (`git checkout`, baselines spot-verified
+9.31/-1.72 exact). Scoped implementation path
recorded: (a) route-split GBUS evaluation (dry
curves smoothed-local, send curves instant-global,
conds instant-global), (b) distant_reverb SEFB
send routing, (c) held-out replay-dist validation.
Metering (Pass 56 A3) presupposes (a)/(b); not run.

### Unit 2 (Pass 56 A1 pilot): potion fade form - measured native-identical, no rule to land

Fade-point instrumentation (fadeprobe2: rate-locked
solo subgroup isolation + FMOD_Channel(Group)_
GetFadePoints over timeline): stock subgroup fade
envelopes match native event-eval application
EXACTLY at measured points on all three playlist
groups: gid549 CG 0.0596 @362 ms vs clin x
event-eval prediction 0.0591; gid550 CG 0.2824 vs
0.282; gid548 CG peak 2.255 @245 ms vs
clin x fadeprod predicted 2.255. Channel fade
points likewise match (gid0 0.0397 approx clin x
fade-out). Fade form = event-timeline exp-shape
evaluation at clin scale - byte-identical semantics
to native curv_eval_t application. The Pass 50
solo-energy ratios (+9.78/+12.35/-8.38 dB) are
therefore NOT fade-form errors: they decompose
into candidate-draw pools (glass 10 dB spread;
same-candidate gid548 +9.78 dB remains as a
staging-scale residual downstream of CG - pair/
send/LP return gain audit scoped) and the Pass 50
leak-exclusion slice artifact (stock solo slices
excluded attack windows). Full-event median stays
+12.8 dB; no fade rule exists to land (native
already applies the measured form). Pilot closes
as: form identified (native-identical), residual
locus = send-path staging downstream of group
fade, black-box ID reserve not triggered.

### Unit 3 (Pass 56 A3 cave): biome mapping resolved, cave term not in searched sites

CTRO resolution works: scatterer key22 ctrl ->
CTRO param guid -> spooky id pair (native
nf_guid_to_param_id) -> ambience PARAM name.
Authoritative mapping: temple L-1 (parent -13.0),
snowcastle L-2 (-10.0), rainforest L-3 (0.0),
vault L-4 (-3.0), cave L-5 (0.0), fungicave L-6
(-15.0), desert L-7 (-10.5), snowcave L-8 (-20.5),
excavationsite L-9 (0.0), hills L-10 (-10.5),
crypt L-11 (-3.0), wandcave L-12 (-8.0). No
scatterer keys to the rain param (rainforest/
wind layers carry rain biome sound). Corrections
to Pass 49: hills is L-10 (parent -10.5; stock
subgroup -13.0 = parent + pair -2.5 unexplained),
not L-2 (snowcastle; its -13.0 product match was
coincidental). Cave L-5: parent 0.0, pair 0.0, but
stock subgroup vol -17.0 dB - no native staging
value; searched sites with no key0 term found:
event MBUS busctrls, GBUS chain busctrls
(a41aa354...), scatterer instrument PROPs (key22
only). Candidate remaining: subgroup FADER curve
on the scatterer channel group (not in searched
records) - scoped next measurement (subgroup
FADER automation read via DSP params in burst
walks, as Pass 51 walk reads). No contained rule;
guards unchanged (temple +1.64, rain -0.26,
gold -0.52; no code change).

### Final scorecard (Astra s3, closing)

Catalogue 1901 (fresh oracle; frozen-oracle
standing 1918 pre-consolidation-loss - both
reported, gate >=1900 holds). Banks 78/78,
gated 39/39, banktest err=0, parity exact 30,246,
extremes 41 (25 music bench-lane artifacts
separated). Landed this cycle: demotion v3
(Pass 46), sheet-master PAN (Pass 50), playlist
anti-repeat (Pass 53), title status readout
(Pass 54). Live: last validated Pass 46 within
drift; diagnosis captures Pass 53 (hall x4).
Blind listen 0/4 (sealed pairs in scratch;
never consumed). Genuine final list: potion
(fade form native-identical; residual send-path
staging downstream of CG, scoped), cave (missing
-17.0 dB subgroup staging; biome mapping now
resolved), hills (distribution-matched; burst32
delta is stock-phase variance), explosion
distance (GBUS route-split + distant_reverb
routing scoped with negative controls recorded),
snow borderline (+3.11 dB @100, unchanged).

Remaining split (final):
(a) Documented blockers / scoped engineering:
potion send-path gain audit per group with
full-window matched-candidate solos; cave
subgroup FADER curve hunt (burst-walk DSP reads);
explosion GBUS route split + distant_reverb send
implementation with replay-dist held-outs;
mixed-pressure identical-call test (Pass 53
scoped); deferral restart-schedule test (Pass 53
scoped).
(b) Owner-gated: blind listen 0/4 (sealed pairs),
Firelight send decision (draft untouched,
deferred by owner), preview label (stays), Mod
Settings fallback implementation (UI lane,
handoff tarball b3-handoff.tar.gz in scratch
pass27 - do not merge poc/engine-settings;
coordinator merges UI branch + final PR).

## Pass 54 (2026-12-15, poc/integration): fade-point queries work, slider writes identical, title readout landed, native-tab NO-GO

Queued Pass 56 sequence (AUDIO-PASS-56 §§1-3) executed
in order after the Pass 53 diagnosis. STEP A probes
first, then STEP B settings sequence.

### STEP A1: channel/group fade-point queries - OBSERVABLE

FMOD 2.01.23 fade-point APIs exist and work:
FMOD_Channel_GetFadePoints / FMOD_ChannelGroup_
GetFadePoints (exports verified in libfmod.dylib).
Positive control: scheduled ramp readback exact
(2 points at +12000/+24000 frames, values exact).
On potion_drink (stock, lowpass=1): channels and
subgroups carry live scheduled ramps readable over
time - e.g. channel fade values at STEP5
0.03974/0.03974/0.03913 (approx clin 0.0398 x fade
~1 for gid0), subgroup envelopes rising
0.034 -> 2.255 over 245 ms (gid548 subgroup) and
0 -> 0.251 (gid550-candidate subgroup), gid549
subgroup appearing at its 295 ms spawn with fade
value 0 rising. Stock fade values are therefore
API-observable per group over time, contrary to
the volume/DSP-param reads of Passes 44-51.
Form identification (timebase/shape/tap per group
vs native curv_eval application) is the reserved
pilot (Pass 55 potion pilot 6-12 h, coordinator
trigger required): group attribution in walk order
shifts as subgroups spawn (prepend), values are
scheduled-point arrays (past + future), and
matched-window least-squares fitting per Pass 56
§2 steps 3-4 was not executed this sprint.
POTION OUTCOME: blocker downgraded from
"API-unobservable" to "pilot-scoped with working
instrumentation" (fadeprobe.c in scratch pass27);
no fade rule landed, median stays +12.8 dB.

### STEP A2: slider/bus transfer mapping - no defect

From the Pass 53 hall captures (identical writes by
construction at the bridge, compared by path/value):
bus:/music + bus:/music_intro_etc 1.0 -> 0.8 at upd2
(config slider), bus:/ui + bus:/ambience+reverb
identical ramp value sets, master 1.0, pauses 0 -
byte-identical sequences stock vs native (11025 vs
10593 ops = run-length difference only). No missing
or duplicated bus routing writes. In-UI slider-drag
experiment not executed (no drag harness; writes at
the boundary are already proven identical for
config-driven values). Settings hypothesis for
repeats/missing: KILLED at the write level.

### STEP A3: cave binding / explosion metering - not run (sequencing)

Per Pass 56 order these follow A1-A2 only as budget
allows: cave key22 binding (2-4 h oracle.c extension)
and explosion metering (requires routing committed
first; routing is the Pass 52 blocked route-split)
were not executed this sprint. Deferred with the
potion pilot trigger.

### STEP B1: effective status + title readout - LANDED

`runtime/engine_settings.c` (+ rt.h decls, build.swift
LAUNCHER list; build/engine rebuilt via
tools/build_engine.sh): one status model published
by the actual selectors - fmod.c select_backend
publishes effective audio + source (env/saved/
default) + fallback reason at EVERY return path
incl. soft-fail -> native; main.c publishes graphics
effective on metal-init outcome; sdl2.c title always
carries `A:<backend>(<src>) G:<backend>(<src>)`
(appended to the preserved guest title, FPS segment
unchanged when enabled and now independent of the
readout). nf_engines_request queues validated
key/value only (persistence = B3 single-writer step).
Gates: build 100214/0 (after build/engine rebuild for
the new runtime file - note for future units: editing
engine/build.swift requires tools/build_engine.sh to
take effect), gated 39/39, banks 78/78; bench-linked
audio files untouched (catalogue unchanged by
construction, 1901 fresh-oracle standing).
LANDED `7a57ca0`.

### STEP B2: native-tab insertion proof - NO-GO (cap stop)

Anchors verified in lifted C (build/noita/gen/
chunk049.c F_006d5620 lines 21510-36887): tab dispatch
at L_006d5900 reads the tab table at 0x1153430
(matching Pass 56 survey); panel bodies span the
function (Graphics rows ~0x6d64e9+, Audio volume rows
~0x6d8cd1+ guest PCs). The proof cap (2-4 h) was
consumed by diagnosis + B1; layout-helper trace
(guest this/ID/Y-advance/focus/click return through
the row helpers) and inert-row emission via an
adapter were NOT demonstrated within cap. Per the
Pass 56 stop rule (stop if either path cannot be
isolated / breaks layout contracts), native-tab
route is NO-GO this sprint - no sunk-cost extension.
Fallback selected: Mod Settings route (Pass 55 §3 /
Pass 56 §1.4 contract: mods/noitaforge_engines +
lua51 bindings + single-writer helper beside
fmodprobe; title readout from B1 is the interim
surface). Implementation is the next settings unit
(12-22 h class), not started here.

### Scorecard addendum

Catalogue 1901 (fresh oracle; bench-linked files
untouched by B1), banks 78/78, gated 39/39, parity
30,246, extremes 41. Audio fix landed this sprint:
playlist anti-repeat (`cc4b3d1`, Pass 53).
Settings: title readout landed (`7a57ca0`);
native-tab proof NO-GO at cap; fallback route
selected, implementation pending. Remaining split
unchanged from Pass 52/53: (a) blockers - potion
pilot (fade points now observable; fit reserved),
cave key22 CTRO resolution, explosion GBUS
route-split + distant_reverb routing, hills
distribution-matched (closed), snow borderline;
(b) owner-gated - blind listen 0/4, Firelight
send decision, preview label.

## Pass 58 (2026-12-15, poc/integration): PR #1 review fix - one draw per playlist group, banktest outfile guard

Fix unit from Astra PR #1 review (REQUEST CHANGES
on `4ab53fd`, finding 1 + evidence). Two changes,
one logical unit each.

### Picker starvation fix (`runtime/fmod_native.c`)

`playlist_pick` (cc4b3d1) could starve candidates:
it wrote last-pick history immediately and the outer
loop reprocessed a later winner with a shrinking
pool (for A/B/C, a first draw of B made B
un-final-pickable; a chain of redraws ending at the
pool tail skewed frequencies and draw counts).
Fixed per spec:
- One draw per group over the full layer-0 pool;
  last-pick exclusion applied once per group-draw.
  Winner marked with a decided sentinel (3) so the
  outer loop cannot reprocess it; converted to the
  caller-visible chosen mark (1) at return.
- History advances ONLY on actual spawns: callers
  (`voices_start`, `spawn_timeline_clips`,
  `sheet_group_pick` caller, scatter spawn) call
  `lastpick_set` only when `voice_spawn_clip`
  succeeds and the clip was not skipped (cond fail,
  retained/live group at wrap). `playlist_pick` and
  `sheet_group_pick` no longer write history.
- 1024-entry history cap: ring-evicts oldest slot
  instead of silently dropping new groups.
- Unequal weights: bank-wide scan of the C-emitter
  TSV shows ZERO unequal-weight groups (all pools
  equal-weight), so the two-candidate unequal case
  cannot arise from current banks; weighted path
  unchanged in form.

Qualification (drawprobeN, stock vs native, same
protocol as Pass 53 witnesses):
- rock (intensity 0.8, 100 iters): rock_large pool5
  adj-eq 0/99 both, coverage 5/5 both; rock_add
  pool4 adj-eq 0/99 both, coverage 4/4 both.
  Counts near-uniform both (stock 19-21/20,
  native 18-21/20; add stock 21-27/25, native
  22-28/25).
- wood held-out (intensity 1, 100): adj-eq 0/99
  both layers both engines, coverage full,
  counts near-uniform both.
- rock gated (intensity 0.28, 100): rock_large
  gated off in both engines (n=0); rock_add
  adj-eq 0/99, coverage 4/4, uniform.
- explosion sheet family (size 20, 30): general_
  medium pool3 adj-eq 0/29 both, coverage 3/3,
  counts 9/11/10 stock vs 9/10/11 native.
- pool1 (`event:/animals/boss_centipede/`
  `close_mouth`, 60): single candidate repeats in
  both engines (adj-eq 59/59, coverage 1/1) -
  correct last-pick exemption for ncand=1.
- pool2 (`event:/animals/bigbat/attack_dash`,
  100): adj-eq 0/99 both, coverage 2/2, counts
  exactly 50/50 both engines (equal weights;
  exclusion forces alternation, matching stock).
Transition shares broadly uniform in both engines
(max conditional share 0.37-0.54 at n=100 for
pools 4-5, comparable stock/native).

Mid-fix catch: the first attempt kept outer-loop
re-entry at the winner (chosen==1), drawing 2+
times per group-start; seeded banks test then
failed music_duck (candidate-dependent ratio).
Debug builds (scratch nfdbg) showed the draw chain
explicitly; the sentinel fix restored exactly one
draw per group-start and banks 78/78.

Gates: engine build 100214/0; gated 39/39; banks
78/78 (fresh nativetest compile; music_duck ratio
0.00527 with distinct base/duck candidates);
banktest err=0; emitter parity untouched (no
emitter change). Catalogue same-oracle render
(tag pass58): pass=1918 vs 1901 baseline on the
identical oracle. Oracle preserved BEFORE render:
copy at pass27/fresh-oracle-f.tsv, sha256
a42600d22c91cbb8ff1b1013bc8f156961ba8be8be5811ce7b
125bf3af6a35d3 (matches astra-audio2/f.tsv;
recorded in pass27/fresh-oracle-f.sha256).
Delta +17, gate >=1900 holds. No foreground
losses requiring revert.

### banktest OUTFILE guard (`poc/fmod-engine/banktest.c`)

PR #1 evidence companion: refuse OUTFILE
destinations resolving to the FMOD DLL (basename
fmod.dll after realpath, parent-canonicalized for
nonexistent paths) or anywhere inside BANKDIR.
Refusal prints usage to stderr and exits 2 before
any load/open. Verified: fmod.dll dest refused
(md5 unchanged 1008e387f52b506a59d4fd3eec375323),
existing bank input dest refused, new file inside
BANKDIR refused; normal scratch TSV write identical
(err=0, same record stream used by pass58 render).

### Remaining

Picker starvation closed (this section). Unchanged:
potion send-path residual (Pass 56 scoping), cave
nested-GBUS chain-resolution fix scoped (Pass 56),
explosion GBUS residue, snow borderline. Blind
listen 0/4 untouched. Settings lane (Ember-B,
poc/engine-settings) untouched by this unit.

Corrigendum (PR #1 re-review, comment 7726443099):
banktest outfile guard basename bug fixed - the
basename is now preserved in its own buffer before
the parent dir is cut (bare filenames previously
aliased the parent buffer and lost the name), and
every canonicalization failure refuses the run
(fail closed). Verified: nonexistent bare fmod.dll
in scratch cwd refused with no file created; bare
existing fmod.dll refused, md5 unchanged
(1008e387f52b506a59d4fd3eec375323 before/after);
bare benign name allowed with byte-identical TSV
(sha256 219e1426..., err=0); absolute DLL path and
new-file-inside-BANKDIR refusals unchanged. Banks
spot-check 78/78, gated 39/39 (fresh harness).

## Pass 60 (2026-12-15, poc/integration): voice promotion indexing defect confirmed and fixed, publication ordering hardened

Astra Pass 59 spec (AUDIO-PASS-59-LIFTED-FMOD-AND-
REALTIME.md sec 5-6): verify native promotion
findings independently. Offline witness first (no
live runs; Ember-B acceptance runs live in parallel
in the settings lane - pgrep-checked, untouched).

### Promotion witness (deterministic, sample-accurate)

Scratch probe (pass27/promowit.c + instrumented
runtime copy): synthetic loop-bed event (clip len
200000 > ui.bank sample 19, 28540 frames), cap=1.
Instance A plays, instance B starts (demotes A),
B stops, Update reaps and re-promotes A. Resumed
PCM matched sample-exactly against a direct fsb5
decode (scale 1.0, err 0 in control).

Pre-fix (mid-sample): DEMOTE spos=8192.0 src_base=0
ring_write=104052 ring_read=8192. PROMOTE_IN
spos=16384.0 src_base=0. PROMOTE_OUT spos=16384
src_base=0 (NOT rebased) ring_write=2048 skip=
16384. Resumed audio: 1024 silent frames, then
ref[4228] - the double-skip (16384+16384)%28540.
Correct resume is ref[16384] (control confirms:
offset 16384 exact). Indexing defect CONFIRMED:
demoted promote seeks the decoder to source+
spos and re-primes ring slot 0, but src_base stays
0, so render idx=spos-src_base reads spos slots
past the prime (underrun silence until the
producer writes past spos, then content advanced
by spos again). Wrap variant (spos=32768): correct
ref[4228], observed ref[8456]=(4228+32768)%28540 -
same law. Every demoted re-promotion jumps
spos frames forward (mod sample) after a gap:
audible glitch class fully explained offline.

Publication race (code-verified): reap cleared
virtual before promote (old 3421); ring reset and
prime ran outside the voice lock (old 3331-3346),
so a concurrent render could consume the stale
pre-demotion ring (virtual==0) and advance spos
during the decode-skip, drifting the snapshot.
Non-demoted promote failure paths (malloc,
pthread_create) returned without restoring virtual:
voice counted real with no producer/no ring
(permanent slot wedge). Demoted-path failures did
restore virtual. Offline sequential harnesses
cannot interleave render with promote, so the race
window itself is fixed by construction, not
concurrency-witnessed (see Remaining).

### Fixes (runtime/fmod_native.c, narrow)

- src_base rebase on promotion (both branches):
  under the voice lock, src_base=floor(src_pos),
  ring counters zeroed, decoder seek/prime starts
  at source_frame+spos (loop_fill modulo, as
  before). Non-demoted branch: prime content
  unchanged (it never skipped spos), stall gone;
  fresh decoder per attempt so retries are clean.
- Publication ordering: new promoting claim flag
  (reap-set under VOICE_LOCK, also held across the
  demote join). virtual stays set during
  seek/prime; render treats a promoting voice as
  position-frozen (idx 0 vs emptied ring, underrun
  hold) instead of silent-advancing. virtual
  clears only after prime + producer thread exist,
  under VOICE_LOCK+v->lock. Cap accounting counts
  a claimed promotion as real (unchanged slots).
  Reap never finishes/destroys a promoting voice.
- Failure paths restore virtual (non-demoted
  malloc/thread-create now return failure with
  virtual set; reap retries next reap, no spin).

Held-outs post-fix (same probe, instrumented):
mid spos=16384: src_base=16384 rebased, resumed
firstnz=0, offset 16384 exact, full 8192-frame run
exact. Wrap spos=32768: offset 4228 exact, no gap.
Never-real (non-demoted) promotion witness
attempted: post-v3 steal/demote preempt virtual
admission (finite victim stolen instead), so the
branch is unreachable via the public API today;
kept consistent + failure-restore landed, gated by
banks/catalogue below.

### Callback timing (plan B): deferred, not run

A fully explains the promotion glitch class
deterministically; no timing evidence of AUHAL
overruns exists yet, and live quiet/busy runs
would serialize against Ember-B's parallel
acceptance launches. No callback instrumentation
landed (avoiding behavior-changing probes without
a timing question to answer). If audible glitches
persist after this fix, the timing lane (prealloc
counters, off-thread drain, 512@48k=10.67ms
budget) is the next unit; until then scheduling/
ring changes are unwarranted. Direct callback
Vorbis decode remains ruled out (Astra sec 5).

### Gates

Engine build 100214/0; gated 39/39; banks 78/78
(fresh nativetest compile); banktest unchanged
err=0 (pass58 evidence stands; emitter untouched).
Catalogue same-oracle (preserved oracle sha256
a42600d2...d3, pass27/fresh-oracle-f.tsv): pass60
pass=1917 vs 1918 (Pass 58) / 1901 (pre-picker-fix
baseline), gate >=1900 holds; eligible inside-set
unchanged vs pass58 (0 lost, 0 gained - delta is
one onset-category row).

### Remaining

- Timing lane deferred above (quiet/busy AUHAL,
  lock wait/hold split, alloc sites) - only if
  glitches persist post-fix.
- Residual by inspection (not witnessed, not
  changed): demoted loop_fill skip formula can
  exceed sample length when source_frame>0
  (pre-existing; promote then fails and retries
  until the window ends); paused/volume control
  reads without the voice lock (Astra sec 5).
- Unchanged queue: potion send-path residual,
  cave nested-GBUS chain fix, explosion GBUS
  residue, snow borderline. Blind listen 0/4.

## Pass 61 (2026-12-15, poc/integration): demote claim freeze enforced in render, demotion finalized under lock

Astra PR #1 final re-check (comment 7727297240):
the Pass 60 claimed freeze was not enforced -
render skipped only `virtual && !promoting`, so a
claimed voice fell through to PCM consumption
(stale ring during demote-join; positive
ring_write prime before publication), and demote
cleared its claim outside any lock, racing
render's read.

### Controlled-interleaving witness (pre-fix, deterministic)

Scratch threaded probe (pass27/promowit2.c) against
an instrumented runtime copy with gate pauses:
demote gate (after claim+stop, before join),
prime gate (after ring prime, before producer
create), and forced producer-start failure.
Pre-fix on 50a2770 code:
- S1 demote gate: gate capture 4096/4096 nonzero
  (maxabs 0.0627) - stale-ring consumption during
  demote-join; promote spos0 drifted to 12288.
- S2 prime gate: 2048/4096 nonzero (exactly the
  prime), spos advanced 8192->10240 pre-publish,
  resumed offset drifted +2048 with a 1024 gap.
- S3 create-fail: same 2048 pre-publish drift on
  the failure attempt (fail print spos 11264 vs
  snapshot 9216).

### Fix (runtime/fmod_native.c)

- Render: a claimed virtual voice (virtual &&
  promoting - promoting or demoting) is skipped
  ENTIRELY under the voice lock, before any ring
  or position state is touched (ambient-buffer
  memset hygiene kept ahead of the check).
  Ordinary virtuals keep silent advance.
- Demotion finalize: after the join (outside
  VOICE_LOCK), started/stop/promoting are cleared
  under VOICE_LOCK+v->lock - the same discipline
  render (holds both) and reap (VOICE_LOCK) read
  them with. No unlocked claim writes remain.

Post-fix witness: S1 gate 0/4096, DEMOTE spos=4096
exact, promote spos0=8192 (=4096 frozen gate +
4096 post-demote silent advance), resumed offset
8192 exact. S2 gate 0/4096, spos frozen
8192->8192, resumed 8192 firstnz=0. S3 gate
0/4096, CREATE_FAIL spos==snapshot (8192), resumed
12288 (=8192+4096 post-failure silent advance)
exact. Pass 60 held-outs re-run exact: mid offset
16384, wrap offset 4228, both firstnz=0.

### Gates

Build 100214/0; gated 39/39; banks 78/78 (fresh
harness); banktest err=0 (in pass61 render log).
Catalogue same-oracle (preserved sha256
a42600d2... in pass27/fresh-oracle-f.tsv): pass61
pass=1918 vs 1917 (Pass 60), gate >=1900 holds.

Remaining: AUHAL timing lane still deferred (only
if glitches persist post-fix); residuals from
Pass 60 unchanged (loop_fill demote-skip overflow
edge, unlocked control reads). Blind listen 0/4.


## Passes 62-64 (2026-12-15, poc/integration): lifted-FMOD route - map, milestone review, S2/S3 protocols

Standalone documents (docs-only commits, [skip ci]):

- Pass 62 `AUDIO-PASS-62-LIFTED-FMOD-IMPLEMENTATION-MAP.md`
  (`30c3b2e`): complexity-ranked implementation map for
  the lifted game-owned FMOD route (selective guest
  registration, COM endpoint-notification gate first,
  NOSOUND_NRT -> custom direct-output plugin -> worker
  -> AUHAL ring, realtime-NOSOUND + DSP tap fallback).
  Cumulative forecasts from S0: silent init 18-44,
  silent event 30-70, audible 46-108, playable 84-200+.
- Pass 63 `AUDIO-PASS-63-LIFT-ATTACH-COM-REVIEW.md`
  (`82b935a`): milestone review of attach-complete and
  notification-only COM pass; corrects the S1 measuring
  instrument (no `FMOD_System_GetDSPClock`; use
  master group + ChannelGroup_GetDSPClock, separate
  slots, 64-update protocol, three separate verdicts);
  rules MXCSR rounding fixed before S1 qualification.
- Pass 64 `AUDIO-PASS-64-LIFT-S2-S3-PROTOCOLS.md`
  (`66df72e`): conditional S2 silent bank-event and S3
  audible-output witness protocols, reconciled with the
  static EH/threading-TLS/bank census (first event
  `event:/ui/button_click` in `ui.bank`, 594 ms, non-3D;
  dynamic TLS the one confirmed WP2 gap).

Scratch spike evidence (S1 binding witness, attach/COM/init
primitives, census runs) is archived out of tree in
`archive-pass53/evidence-lift-vertical.tar.gz`; forecasts
are planning ranges, not spend authorization.

Pass 65 (cont81): lifted-FMOD productionized — the game's own FMOD
translated (EVEX lifter, x87 m80, true SRW/CV, pin protocol), soft
default resolution with native fallback, production AUHAL on the
default device. Completion record: docs/AUDIO-PASS-65-LIFTED-FMOD.md.

Pass 66 (2026-12-16): Steam saves + signing — Windows AutoCloud import
via CDP (798 files imported/validated, parallel + kept-existing 404
semantics), Save Manager delete/wipe/validate findings, Keychain
marker-list status (no launch prompts), stable dedicated signing
identity end to end (dev + bundle + CI secrets). Completion record:
docs/AUDIO-PASS-66-STEAM-SAVES-AND-SIGNING.md.
