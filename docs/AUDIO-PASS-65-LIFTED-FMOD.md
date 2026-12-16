# Audio Pass 65 — lifted-FMOD is the default (cont81 completion record)

Status: frozen candidate `e1ce9e3e…` (integration tree, cont81),
ready for Astra + Terra final review. Shipment HOLD pending owner
hearing confirmation of the witness run (coordinator-owned).

## What shipped

The game's own FMOD (`fmod.dll`/`fmodstudio.dll`) is lifted from x86
to ARM64 by the same engine that lifts `noita.exe`, bound at the
plugin boundary, and driven by a free-running producer ring into a
CoreAudio AU HAL output unit on the **system default device**.
Resolution (cont81):

- **Default (unset) and saved `lifted-fmod` are SOFT**: the resolver
  chain (sh → launcher → binary preflight in `main.c`, before any
  guest mapping) verifies the 4-module artifact (capability marker,
  pinned DLL MD5s, embedded provenance manifest). Any failure falls
  back to audible native-HLE **in the same fresh process**, with the
  reason logged (`source=soft`, `source=default`/`saved` in launch
  logs). The path is decided once, pre-mapping — never switched
  inside an initialized guest.
- **Explicit env `lifted-fmod` is HARD** (fail-closed as before):
  artifact failure aborts rc4, no substitution.
- Production mode (`NOITAFORGE_AUDIO_SOFT=lifted-fmod`, no diagnostic
  env): default device resolved internally (no UID env), **uncapped**
  (no supervisor alarm, no session cap), gain default **−6000
  milli-dB** (owner-confirmed level; env override validated
  [−24000, 0], malformed fails closed). Verdicts name the real
  output (`output=auhal`, device id/name/uid in OPEN).
- Diagnostic contract preserved behind explicit env
  (`NOITAFORGE_LIFT_OUTPUT=m4b-auhal` + UID/ID + supervisor deadline
  5–300 s + session cap, gain default −24000).
- Build default is the 4-module artifact
  (`engine build` with no module args); stale 2-module installs
  regenerate the missing modules on rebuild (verified cont81).
- Writers accept `lifted-fmod` everywhere choices persist
  (in-game settings request, `engines_write`, Lua settings bridge,
  Setup UI choice). Existing saved choices are preserved.

Graphics default flipped in the same tranche (separate change):
unset `NOITAFORGE_GL` resolves **Metal** (saved/env `gl` preserved;
Metal init failure falls back to host GL honestly). See
cont79/cont80 for the Metal viewport fixes this depends on.

## Evidence digest (cont32–81)

- Lifted FMOD device runs PASS at ratio 1.000 (30 s, 60 s endurance,
  cont53/cont60/cont64 lineage); cont78–80 disconnected null/fake
  suites green throughout (envtest 313, sdltest 91, luatest 85,
  gltest 52).
- A/B/C comparison (cont61–63): silent/PAIR-only, deferred, and
  lifted paths compared on identical scripts; lifted-null tap WAV
  exploratory equivalence held after normalization; CPU interleaved
  native 21.0% vs lifted 105.7% (guest FMOD busy profile, no
  bridge spin — `sample` attribution cont65).
- Cont81 witness (saved lifted-fmod via `tools/noitaforge.sh`, no
  audio env): ordinary launch → production AUHAL on the default
  device, **115.25 s device-fed** (`cb_frames=5,532,160`) inside a
  330 s wall session (DSP demand froze after ~115 s, unattended
  display sleep; cont82 errata), verdict pass, gain −6.000 dB;
  fresh relaunch clean. Cont82 reruns at 48 kHz realtime ratio
  ~0.99 (42.2 s/44 s, 61.3 s/62 s, 164.1 s/166 s device-fed/wall;
  wall ends were owner clicks, logged). A coordinated ≥300 s
  quiet-window rerun + owner hearing confirmation = coordinator
  gate for release (Astra HOLD). Cont64's 60 s endurance PASS
  remains the longest uninterrupted device run on record.
- Flipped-default launch (empty settings): `effective=lifted-fmod
  source=default`, `effective=metal source=default`, verdict pass.
  Capability-absent (provenance removed): same-process native
  fallback rc0, logged. Explicit native/saved-gl/env-gl paths
  verified unchanged by dry tests (sh_test81, resolver unit).

## Known limitations (honest)

- **Fresh-process-per-session**: the lifted guest audio stack is
  initialized once per process; switching engines mid-session is
  not supported (restart the game). No in-process restart path.
- **Thread slot-reuse gate OFF**: `LIFT_THREAD_SLOT_REUSE` stays
  default-off; frozen candidates are gate-off builds (pin protocol
  maintained, reuse-gating inert).
- **TLS compatibility limitation**: `TlsFree` keeps stale per-thread
  values on reallocated indexes (documented MSDN direction, not a
  Windows-exact proof). Exercised lifted sessions import zero
  `Tls*` calls (census cont73), so this is inert today; risk is
  confined to future guest code depending on undocumented
  slot-clearing behavior.
- **Watermark default 8192 frames** (capacity-bound; env-tunable
  for experiments, not a production knob).
- **Gain default −24 dB diagnostic / −6 dB production**: FMOD's own
  output is hot through this path; levels measured, not guessed.
- Letterbox: guest present-pass math anchors content bottom in
  windowed letterboxed geometry (cont80 discriminator: bridge and
  host present verified faithful; displacement is guest-side).
  Fullscreen/16:9 surfaces are unaffected. No bridge compensation
  shipped (would guess guest intent); cursor alignment in normal
  play confirmed perfect by owner on cont79 binary.
