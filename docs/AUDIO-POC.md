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
