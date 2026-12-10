# NoitaForge × FMOD replacement — POC findings

Research + proof-of-concept: can NoitaForge replace FMOD with its own native
engine that reads Noita's `.bank` files directly, so users download nothing?

**Short answer: yes for extraction and playback (done, proven audible), and
the path for a full event engine is mapped — but the event-semantics layer is
the genuinely hard part.** Details, evidence, and an honest effort estimate
below. Everything here was built against the user's licensed game at
`~/Library/Application Support/noitaforge/game` (read-only) and lives entirely
in `poc/fmod-engine/` (no shipping code touched, nothing committed, no
game-derived audio in the repo).

POC status at a glance:

| Goal | Status |
|---|---|
| 1. Extraction: banks → decoded samples | **DONE — all 2164 samples of all 25 banks** (6.88 h of audio), durations verified exact |
| 2a. Audible playback via `afplay` | **DONE** (UI click, crypt ambience, music snippet, explosion) |
| 2b. Own-engine playback via CoreAudio, no FMOD | **DONE** — `player/nfplay` (AVAudioEngine + stb_vorbis), full-length real-time playback of mono SFX and 32 s stereo music |
| 3. Event layer taste | **DONE (partial)** — event path → samples resolves UI clicks, explosions, footsteps/jumps/lands; playable. Some events need deeper RE (documented) |
| 4. FEV puzzle | **SOLVED** — FEV/RIFF *is* FMOD's standard baked-bank container; stock FMOD consumes it natively |

---

## 1. What the game actually needs (the API contract)

`runtime/fmod.h` enumerates ~40 FMOD functions; `runtime/fmod.c` shows the
exact calls Noita's recompiled code makes (`HOST()` handlers):

- **System**: `Studio_System_Create/Initialize/Update/Release/IsValid`,
  `GetCoreSystem`, `SetCallback`, `SetListenerAttributes`, core
  `System_SetOutput/SetDSPBufferSize/Set3DSettings/SetSoftwareChannels/
  GetVersion/GetMasterChannelGroup`, `ChannelGroup_SetVolume` (master volume).
- **Banks**: `Studio_System_LoadBankFile(path, ...)` — noita.exe passes the
  literal paths `data/audio/Desktop/*.bank` (found as strings in the exe).
- **Events**: `GetEvent("event:/...")`, `CreateInstance`, `Start/Stop/Release`,
  `SetParameterByName`, `Set3DAttributes`, `SetPaused`, `SetVolume`,
  `GetTimelinePosition`, `GetLength/MinDistance/MaxDistance/GetPath/
  GetUserProperty/IsSnapshot/LoadSampleData`, `Bank_GetEventCount/GetEventList`.
- **Callbacks**: timeline marker, timeline beat, nested-timeline beat,
  event-destroyed; system bank-unload callback.
- **Buses**: `GetBus`, `Bus_SetVolume/SetPaused`.

Noita runs **FMOD 2.01.05** (stated in the shipped modding project's
`READ_ME_FIRST.txt`). Event names in the exe are bare paths (`ui/button_click`)
prefixed with the constant `"event:/"` (from `source/audio/audio.cpp` strings).
No `SetBankKey`/decrypt calls anywhere — **sample data is not encrypted**
(confirmed: FSB5 magics readable in every bank).

An own engine must satisfy exactly this contract; the marshaling layer in
`runtime/fmod.c` (guest→host thunks, handle table, callback trampolines) would
stay — only the `F` backend table changes from "dlopen'd FMOD" to "native".

---

## 2. The FEV puzzle — solved

**Premise checked:** "the FEV RIFF wrapper is unusual; stock FMOD does not
use it." **This premise is wrong.** FEV *is* stock FMOD:

- Noita's banks are `RIFF <size> "FEV "` containers: `FMT ` chunk (format
  version pair `0x87`=135, `0x84`=132), one big `LIST "PROJ"` with all
  metadata sections, top-level `BUS ` chunks, and `SND ` chunks holding the
  audio. Inside `LIST PROJ`: `BNKI`, the `LISTxxxx` metadata sections
  (`EVTS/WAIS/WAVS/MUIS/EVIS/PRMS/PMLS/CTRS/CRVS/MPGS/SPIS/...`), **`SNDH`**
  (table of `{u32 offset, u32 size}` → each embedded FSB5 container),
  `STDT/STBL/HASH`, `DEL/MUTE/REFI/PLAT`.
- vgmstream parses exactly this format in `src/meta/fsb5_fev.c`, with the
  definitive comment: *".fev is an event format referencing various external
  .fsb, but **FMOD can bake .fev and .fsb to form a .bank**, which is the
  format we support here"* — its known-good list includes Just Cause 3,
  Hades, Fall Guys, Forza 7, Transistor, Shantae, Carrion… All are shipped
  FMOD Studio games whose `.bank` files carry the same `RIFF....FEV ` header.
  vgmstream even documents the version-dependent `SNDH` entry size (4-byte
  entries for bank version ≤ 0x28, 8-byte offset+size after) — Noita is 0x87,
  so 8-byte entries, which is what we parse.
- Decisive local evidence: noita.exe hands these exact files to
  `Studio_System_LoadBankFile` (see `runtime/fmod.c` `loadBankFile` host
  handler + the `data/audio/Desktop/*.bank` strings in the exe), and the game
  plays fine with stock FMOD on Windows.

**Conclusion:** there is no unpack step, no custom FMOD build, no in-memory
bank trickery. `Studio_System_LoadBankFile` natively consumes RIFF/FEV/.bank.
The earlier "first-pass FSB5 header didn't line up" confusion came from
reading FSB5 at the wrong offset — the FSB5 containers are *inside* the bank
at `SNDH`-listed offsets (also mirrored as top-level `SND ` chunks).

`Master Bank.strings.bank` uses the same container; its `STDT` section is the
project-wide GUID→path table (1053 entries: `event:/…`, `bus:/…`, `bank:/…`,
`parameter:/…`).

---

## 3. FSB5 format as Noita uses it (fully decoded)

Per-FSB5 layout (little-endian), verified against all 25 banks:

```
0x00 "FSB5"
0x04 u32 version (=1 in Noita; version 0 would use a 0x40 header)
0x08 u32 num_samples
0x0C u32 size_of_sample_headers
0x10 u32 size_of_name_table
0x14 u32 size_of_data
0x18 u32 audio_type   (Noita: 15=VORBIS, 2=PCM16 — see §4)
0x1C u32 0
0x20 u32 flags
0x24 u64 hash_lo, 0x30 u64 hash_hi, 0x34 u64 unknown   → header = 0x3C bytes
then num_samples × 8-byte packed sample headers:
    bit 0    has_chunks
    bits 1-4 frequency id (index into a small table; Noita samples carry
             explicit FREQUENCY chunks anyway — all 48 kHz)
    bits 5-6 channel code (0→1ch, 1→2ch, 2→6ch, 3→8ch)
    bits 7-33 data offset, in units of 32 bytes, relative to data section
    bits 34-63 sample count (frames per channel; = granulepos end)
    followed (while has_chunks) by chunks: u32 {more:1, size:24, type:7}
      types seen: 1 CHANNELS(u8), 2 FREQUENCY(u32), 3 LOOP(u32,u32),
      11 VORBISDATA (u32 CRC32 + 0-12 pad bytes), 13 PEAKVOLUME
then name table: num_samples × u32 offsets + NUL-terminated names
   (Noita's banks carry the real artist names: button_click_soft,
    tnt_explode, step_gravel_01, wandcave_c02_action_120, …)
then data section: sample i spans [off_i, off_{i+1}), last → size_of_data
```

Notes:

- Two public references disagree on the packed header bitfields
  (python-fsb5: 1-bit channels + 28-bit offset ×16; Fmod5Sharp: 2-bit
  channels + 27-bit offset ×32). They are **bit-identical for mono/stereo
  data** (bit 6 always 0); we use Fmod5Sharp's (strictly more general) and
  verified monotonic offsets + exact data sizes on Noita's banks.
- Codec coverage across **all 25 banks** (exhaustive sweep):
  **1921 × VORBIS (type 15)** and **243 × PCM16 (type 2)**. ambience.bank is
  entirely PCM16 (131 MB raw); every music bank is Vorbis. No FADPCM/VAG/IMA/
  MPEG/XMA samples exist in Noita. (Decoders for PCM8/24/32/float, FADPCM,
  VAG, IMA-ADPCM are implemented in `decoders.py` for generality but are
  **untested** — Noita ships none; FADPCM is a faithful port of
  Fmod5Sharp/vgmstream's.)

---

## 4. The Vorbis crux (hardest extraction problem — solved)

FSB5 Vorbis is not a standard Ogg bitstream:

1. **The three Vorbis header packets are stripped.** Each sample's
   `VORBISDATA` chunk holds only a **CRC32 "setup id"** identifying a prebuilt
   Vorbis setup (codebook) header that lives inside FMOD's runtime binary.
2. Audio packets are stored as a bare `[u16 size][packet]…` sequence
   (size 0 or 0xFFFF = end) — no Ogg framing, no granulepos.

**Where the setup packets live — and the nice part:** Noita *ships* `fmod.dll`
(32-bit PE). Its `.rdata` contains a table of 24-byte entries
`{buf1_va, len, crc32, buf2_va, ofs, len2}` describing every Vorbis setup
packet (split packets are patched: main buffer in `buf2`, fragment from `buf1`
at `ofs`). `vorbis_tables.py` harvests them directly:

- parses the PE32 sections (VA↔file mapping, **ImageBase matters** — refs are
  image VAs like `0x10123bf8`, not section VAs),
- finds every `\x05vorbis` occurrence → candidate packet VAs,
- finds 4-byte refs to them (entry starts at the ref, or ref−12 for split
  packets whose main buffer is `buf2`),
- assembles per python-fsb5's generator and **self-checks every candidate**
  (`\x05vorbis` prefix + CRC32 match).

Result: **161 setup packets harvested from Noita's own fmod.dll in 0.03 s;
all 4 CRCs referenced by the game's banks are covered; every harvested packet
is byte-identical to the independently-harvested python-fsb5 table** (161/161
overlap, 161/161 identical). A shipping engine bakes this tiny table once at
build time — users need no FMOD download, and a game update is handled by
re-harvesting from the new fmod.dll.

**Reconstruction to playable Ogg** (`decoders.vorbis_to_ogg` + `oggmux.py`,
pure Python, no third-party data):

- ident header (channels, rate, blocksizes 256/2048 — nibbles are log2 per
  spec §4.2.2), comment header, harvested setup header;
- audio packets with **granulepos = Σ (bs_prev + bs_cur)/4** — the spec's
  overlap-add rule ("the amount of data returned is
  blocksize(prev)/4 + blocksize(current)/4"); blocksizes come from
  libvorbis's `vorbis_packet_blocksize` via ctypes (Homebrew libvorbis).
  Verified: ffmpeg decodes our Ogg to within ~60 frames of the FSB5 metadata
  sample count on every spot-check.

**Ogg page details that matter** (each one cost debugging time — recorded so
nobody re-learns them the hard way):

- Page granulepos must be **carried forward** (monotonically non-decreasing,
  = granule of last packet completed on the page) — the ffmpeg/libvorbisenc
  convention. Zeroing mid-stream pages confuses position tracking.
- Pages that open mid-packet **must set the continued-packet flag (0x01)**.
- **Flush a page after the three header packets** so the first audio packet
  starts on a page boundary. Otherwise stb_vorbis's `first_audio_page_offset`
  (see its @TODO) lands mid-page and `stb_vorbis_stream_length_in_samples`
  fails (`VORBIS_cant_find_last_page`) for files < 64 KB — i.e. *every short
  SFX*. This was a real bug we shipped-then-caught; small files now decode
  correctly in both ffmpeg and stb.
- `stb_vorbis_get_samples_float_interleaved` returns **frames per channel**,
  not float count (divide-by-channels twice = half-length stereo — we did).
- CRC: Ogg page CRC = poly 0x04c11db7, init 0, no reflection, no final XOR
  (all our pages verify; ffmpeg and stb agree).

---

## 5. Playback POC — "we can do it ourselves" (proven)

`player/nfplay` — ~350 lines of ObjC/C, **no FMOD, no SDL, no ffmpeg at
runtime**:

```
bank → (extract.py, dev-time) → .ogg/.wav
     → nfplay: stb_vorbis decode (public domain, single file)
       → AVAudioConverter → device format (mono→stereo upmix, rate conversion)
       → AVAudioEngine graph: AVAudioSourceNode render block (pull-style)
       → CoreAudio device
```

Build: `clang -O2 -fobjc-arc -x objective-c nfplay.m stb_vorbis.c
-framework AVFoundation -framework CoreAudio -framework CoreFoundation -o nfplay`

**Proven audible** (all full-length, real-time paced; user's speakers):

- `button_click_soft` (UI click, 0.6 s mono) — wav + ogg paths
- `tnt_explode` (1.5 s), `explosion_far` (4.0 s stereo)
- `step_gravel_01` (0.29 s), `step_ice_01` (0.26 s) — *via the event layer* (§6)
- `crypt_amb_single_13` (6.7 s PCM16 ambience)
- `wandcave_c02_action_120` — **full 31.86 s stereo music track**, 3058310
  samples rendered in 32.35 s wall time (real-time pacing confirmed)
- plus everything via `afplay` on ffmpeg-decoded WAVs

**macOS 27.2 API field notes** (matters for the real engine):

- **AudioQueue is a trap here**: `AudioQueueNewOutput`/`AudioQueueStart`
  return success but the queue never runs and callbacks never fire in this
  (non-AppKit shell) context. Abandoned (`nfplay_audioqueue.c` kept as the
  record). This matches the reviewer's note that AudioQueue's callback
  contract can silently stall off the main AppKit thread.
- **AVAudioPlayerNode** renders fine (taps fire) but its `scheduleBuffer`
  **completion handlers are not delivered until teardown**. Usable for
  playback, unusable for completion-driven sequencing.
- **AVAudioSourceNode render block** works exactly as advertised: pulled by
  the real-time I/O thread, gives exact pacing, no callback-contract
  dependencies. **This is the pattern a NoitaForge engine should use.**
- On macOS 27, `scheduleBuffer`-style APIs require the buffer's channel
  count to equal the device's — convert to device format up front
  (AVAudioConverter), which is what a real engine's output chain does anyway.
- AVAudioPlayer (the simple one) works everywhere, but offers no graph/mixing
  — fine as a smoke test, not an engine.

**Threading model** (reviewer point 3 — adopted): the POC pre-decodes whole
files before starting the engine; the render block only `memcpy`s. A shipping
engine should: pre-decode short SFX to in-memory float32 PCM; stream
music/ambience by decoding on background threads into lock-free SPSC ring
buffers that the render callback copies/mixes from; **never decode inside the
render callback**.

---

## 6. Event layer — taste, and where the wall is

Chain implemented in `events.py` (format knowledge from fuckula/rebank,
verified against Noita's data):

```
strings.bank STDT:  GUID → "event:/folder/name"
LISTEVTS/EVNT/EVTB: event GUID @0x00, track GUIDs @0x20/@0x40
LISTWAIS/WAIT:      WAIB{instrument GUID, waveform GUID} + INST{track GUID}
LISTMUIS/MUIT:      playlist instruments (items → WAIT instruments)
LISTWAVS/WAV:       waveform GUID → (fsb index, sample index)
LISTEVIS/EVIT:      nested-event instruments (Noita's layout ≠ ReBank's — see below)
```

**Working, playable examples** (all extracted + played through nfplay):

| Event path | Samples resolved |
|---|---|
| `event:/ui/button_click` | `button_click_soft` |
| `event:/ui/button_select` | `button_select` |
| `event:/explosions/tnt` | `tnt_explode`, `_02`, `_03` (+ `bullet_fire_heavy_01..03` layers) |
| `event:/player/damage/explosion` | `player_damage_explosion_01..03`, `animal_explosion_01..03` |
| `event:/player/step_gravel` | `step_gravel_01..07` |
| `event:/player/step_ice` | `step_ice_01..08` |
| `event:/player/jump_rock` | `jump_rock_01..03` |
| `event:/player/land_water` | `land_water_01..03` |

`events.py list/show/find` enumerate these per bank (explosion.bank: 52
events, 211 instruments, 80 waveforms, 54 playlists; 18/52 events have
directly-routed instruments).

**Where it stops working (honest limits):**

- Events like `event:/explosion` and `event:/explosions/nuke` resolve to
  **0 samples**: no WAIT/MUIT instrument sits on their EVTB track GUIDs.
  Noita's `LISTEVIS/EVIT` records don't match ReBank's War-Thunder-era
  layout — their `INST` chunks are 162-byte polymorphic blobs whose first
  GUIDs resolve to *parameters* (`parameter:/explosion/size`,
  `parameter:/distance`), not events, and `EVIB` carries embedded floats/
  counts. These events evidently route through nested-event instances and/or
  parameter sheets (PMLB modulators) that need deeper serialization RE.
- Not implemented at all: parameters/curves (`PRMS/CRVS`), parameter sheets
  (`PMLB`), timelines (`TLNS`) + marker/beat callbacks, snapshots
  (`IsSnapshot` is queried by the game!), commands (`LISTCMDS`), scatterers.
- The game drives all of this at runtime: `SetParameterByName("size"/
  "distance"…)` per instance, 3D attributes per position, timeline beat
  callbacks for music-synced behavior. A "pre-render everything" shortcut
  therefore **cannot** cover the whole game — parameters are computed live.

**Buses & DSP (reviewer point 4 — confirmed in data):** strings.bank lists
the real bus hierarchy: `bus:/` (master), `bus:/music`, `bus:/music_intro_etc`,
`bus:/music_reverb`, `bus:/game_sfx`, `bus:/ambient`, `bus:/ambience+reverb`,
`bus:/distant_reverb`, `bus:/reverb`, **`bus:/lowpass`**, `bus:/Ui`. The banks
also carry `LISTBEFX` effect definitions (`BEFB` + `PMEF` parameter floats
that look like filter freq/Q/gain) — consistent with Noita's underwater/
lowpass states and the `bus:/lowpass` routing trick. A full engine must
mirror: bus volume/pause (the game calls both), master channel-group volume,
3D distance attenuation + pan law (`Set3DSettings`/`Set3DAttributes`/
`SetListenerAttributes` are all used), and the lowpass/reverb DSP chains
(FMOD's reverb algorithms are the least replaceable piece).

---

## 7. What a full FMOD-compatible engine would require

1. **Bank loader** — FEV/RIFF + FSB5 + name tables: **done in POC** (Python;
   port to C/C++ for shipping; trivial).
2. **Vorbis setup table** — harvest from the game's fmod.dll once, bake in:
   **done** (161 packets, self-verifying).
3. **Decoders** — Vorbis (stb_vorbis or libvorbis) + PCM16: **done**
   (extraction side; player side uses stb_vorbis).
4. **Event graph engine** — the big remaining piece:
   - EVTB/track/instrument deserialization (partially RE'd; Noita's
     INST/EVIT/EVIB layouts need more work — §6),
   - parameters + curves + parameter sheets (runtime `SetParameterByName`),
   - timelines, marker + beat callbacks (music-synced gameplay depends on
     these; the runtime already marshals them into guest code),
   - nested events, snapshots, commands, playlists/random containers,
   - exact FMOD-compatible behavior or audio/visual sync breaks.
5. **Mixing/output** — bus hierarchy + volumes, master group volume, 3D
   attenuation/pan, DSP (lowpass/reverb), CoreAudio output via
   AVAudioSourceNode (**pattern proven**), render-thread real-time safety
   (no allocs; SPSC streaming for music).
6. **Loading/memory** — `LoadSampleData` preloading, bank-unload callback.
   Note: full pre-decode of the game's 6.88 h of audio ≈ 4-5 GB as float PCM
   — on-demand/streaming decode is mandatory (the POC extracted the entire
   game — 1.2 GB of banks, 2164 samples — in a single pass in a few minutes,
   and Vorbis decode runs at hundreds of × realtime per core, so lazy decode
   is cheap enough).
7. **Compatibility surface** — keep `runtime/fmod.c`'s host layer; swap the
   `F` backend table. The ~40-function surface is small and fully enumerated.

## 8. Effort estimate (honest)

- **Extraction + standalone playback (this POC): done** — days of work, not
  weeks. Every sample of the game extracts and plays.
- **Shipping-quality "sample player" replacement** (pre-decode/cache samples,
  play events as sample + gain + 3D position, bus volumes, ignore the event
  graph): **~2-4 weeks**. Covers UI clicks, many SFX, ambience, music
  playback — but *not* parameter-driven or timeline-driven events (a large
  share of Noita's combat/world audio).
- **Full FMOD-compatible event engine**: **3-6+ months** for one experienced
  developer, with the dominant risk being RE of FMOD's serialized event
  semantics (EVTB/INST/EVIT/PMLB/TLNS are undocumented, version-specific,
  and must match FMOD's behavior exactly). Music beat/tempo callbacks driving
  gameplay are the highest-stakes correctness item.
- **Recommended middle path**: hybrid. Keep the current "user downloads FMOD
  dylibs" path as the high-fidelity backend; land the native engine
  incrementally behind `NOITAFORGE_AUDIO=native`: first as extractor/auditor
  (done), then as a fallback player for the event subset that resolves
  cleanly, growing the resolved subset by tracing real game sessions
  (the `HOST()` handlers in `runtime/fmod.c` already log every call —
  instrument them to learn exactly which events/parameters Noita exercises,
  and implement only that).

## 9. Risk list

- **Event-semantics RE** — biggest unknown; formats undocumented and
  FMOD-version-specific (Noita: 2.01.05 / bank format v135).
- **Music sync** — beat/marker callbacks feed gameplay; wrong granulepos/
  tempo handling desyncs music-driven events.
- **DSP fidelity** — FMOD's reverb (the `*_reverb` buses) and lowpass chains
  are algorithms we'd approximate, not replicate; underwater states will
  differ subtly unless carefully matched.
- **Performance** — 6.88 h of audio; streaming decode + mixing must hit the
  render deadline on Apple Silicon (feasible: the POC's Vorbis decode ran at
  hundreds of × realtime per core — the whole game's audio extracts in
  minutes; a real-time mixer has far more headroom than that).
- **Game updates** — banks/fmod.dll can change; the harvester reads the
  game's own fmod.dll, so setup tables self-heal, but bank-format changes
  (new `LISTxxxx` sections) would need re-RE.
- **macOS audio API quirks** — AudioQueue/PlayerNode behaviors observed on
  27.2 (AudioQueue dead in shell contexts; PlayerNode completions deferred
  to teardown). The AVAudioSourceNode pattern avoids both, but re-validate
  across macOS versions.
- **Legal/license ambiguity** — the FEV/FSB5 formats are FMOD proprietary;
  RE-derived interoperability tools exist in the wild (vgmstream,
  python-fsb5, ReBank) under permissive licenses, but FMOD's EULA forbids
  reverse engineering. Shipping an FMOD-format-compatible engine carries the
  same gray-zone risk those projects live with. (Not legal advice.) Note the
  current setup already distributes *nothing* — users download FMOD from
  fmod.com under their own free account; a native engine removes that
  friction step for users.

## 10. Reproducing this POC

```sh
cd poc/fmod-engine
G="~/Library/Application Support/noitaforge/game/data/audio/Desktop"

# list banks / FSB5s / samples
python3 extract.py list "$G/ui.bank"

# extract everything from a bank (ogg; --wav also ffmpeg-decodes)
python3 extract.py extract "$G"/*.bank -o /tmp/noita-audio --wav

# event layer
python3 events.py list "$G/explosion.bank"
python3 events.py show "$G/player.bank" "event:/player/step_gravel"
python3 events.py find "$G"/*.bank footstep

# own-engine playback (no FMOD, no ffmpeg)
cd player && clang -O2 -fobjc-arc -x objective-c nfplay.m stb_vorbis.c \
  -framework AVFoundation -framework CoreAudio -framework CoreFoundation -o nfplay
./nfplay /tmp/noita-audio/all/player_fsb0/step_gravel_01.ogg
```

Dependencies: Python 3 (stdlib only), `ffmpeg` (dev-time ogg→wav checks
only), Homebrew `libvorbis` (extraction-time blocksize queries only), clang
(player). The player itself links only Apple frameworks + vendored public-
domain stb_vorbis.

### Files

| File | Role |
|---|---|
| `fsb5lib.py` | FEV/RIFF + FSB5 parser (documented bit-for-bit) |
| `decoders.py` | PCM/FADPCM/VAG/IMA/WAV + Vorbis→Ogg rebuild (granulepos via libvorbis ctypes) |
| `oggmux.py` | pure-Python Ogg page muxer (CRC, continued-packet flag, granule carry-forward) |
| `vorbis_tables.py` | Vorbis setup-packet harvester from a 32-bit FMOD PE (self-verifying) |
| `extract.py` | CLI: list / crcs / extract (manifest.json per run) |
| `events.py` | strings.bank + EVTS/WAIS/MUIS/WAVS/EVIS → event→samples chain |
| `probe.py` | early RE scratch tool (chunk tree + FSB5 headers) |
| `player/nfplay.m` | AVAudioEngine/AVAudioSourceNode + stb_vorbis player |
| `player/stb_vorbis.c` | vendored public-domain Vorbis decoder |
| `player/nfplay_audioqueue.c` | abandoned AudioQueue experiment (kept as record) |

### References studied

- vgmstream `src/meta/fsb5_fev.c`, `fsb5.c`, `vorbis_custom_utils_fsb.c`,
  `libs/vorbis_codebooks_fsb.h` (BSD-2-clause) — FEV container, FSB-Vorbis
  framing, vendored FMOD codebooks
- AssetRipper/Fmod5Sharp (FSB5 header/bitfields, FADPCM port, Vorbis
  rebuild semantics)
- HearthSim/python-fsb5 (MIT) — setup-CRC lookup table, granulepos
  algorithm, DLL harvest method
- fuckula/rebank — FEV metadata sections, strings.bank STDT, event→sample
  chain
- Vorbis I spec (xiph.org) — ident-header blocksize nibbles, mode layout,
  overlap-add/granulepos rules