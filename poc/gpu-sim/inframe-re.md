# GPU sim Slice A: Steam frame-boundary and offline bridge

**Outcome 3 landed:** decoded all 18 Steam save chunk rasters and ran one
populated 512×512 save chunk through exact offline CPU/Metal simulation.
There is no verified swap-time read or game reload.

Steam `noita.exe` SHA-256:
`808d2a0ab51ea0b46e9ad2aeb3327a4b0ce3feae04f32ba26326bf585b5779bd`.
Addresses below are guest VAs. See [Steam grid recon](steam-grid-re.md)
for cell layouts, material dispatch, and the move/swap path.

## Outcome 1: a root in the update path, no verified read at present

| VA | Evidence |
| --- | --- |
| `0072a0f3`–`0072a101` | On the non-null initialization path, when `[edi+45c]` is null, a virtual call through `[vtable+0c]` supplies the pointer stored into `[edi+45c]`. This is per-object state. |
| `007222b0`, `007222c0` | `GridWorldThreaded@grid` slots 3 and 2 (MSVC RTTI): both return `[ecx+45c]`. |
| `0072a15c`, `0072a1ab`, `0072a1c9` | `FullUpdate` saves the owner from `ecx` in `edi`, loads `[edi+45c]`, and then loads the chunk table at `[grid+8]`. `0072a5a5` loads the same root into `ecx` for checked slot lookup `0089c0d0`. |
| `006b32ab` → `006f1eea` → `0071a76e` | The `DeathMatch[3]` update enters `006f1d40` with `[DeathMatch+20]`; it calls `0071a6b0` with `[this+44]`, except on the branch where `byte [01207e2e] != 0`. The latter passes `[world+5d0]` as `this` and the world as an argument to the threaded driver `00726340`. `006f1940` stores the newly constructed main world in `[this+44]`. `00718655` stores its driver in `[world+5d0]`; the destructor path at `0071835e` calls `00729010` on it. |
| `00727e5f`–`00727edd`, `00727fd0`–`00728083` | `01225a54`/`01225a58` are the begin/end of a scratch vector. The driver resets its logical length and fills it during the update, then passes entries to `FullUpdate`. No current-world or chunk-lifetime guarantee follows from a nonempty vector at present. |
| `007280a2`, `00728301`, `0072839e` | Steam worker wait loops read a pending count at `[edi+1c]` and exit when it is nonpositive. The latter phase advances the loop cursor by 8 up to `0x20`. This supports a join for those submissions. At `007283ad` and later, the driver continues processing grid jobs and chunk/world state (e.g. `00728433` calls `0072a8f0` with a per-chunk receiver). |
| `00ddb8b8`, `00ddbe30`, `0044c3cd` | The platform loop `00ddb860` has an initial graphics-only path to `0044c280` as well as the call via its frame routine `00ddbd80`. The latter calls the update/render virtuals before `0044c280`, which dispatches graphics slot `+168` (slot 90) at `0044c3cd`. A swap count alone therefore cannot select a world-bearing frame. |
| `00dd9450`–`00dd945d` | `GraphicsOpenGL@poro[90]` pushes `[ecx+98]`, calls `SDL_GL_SwapWindow` through IAT slot `00f07540`, and returns. Neither the wrapper nor `runtime/sdl2.c` supplies the world or takes a grid lock. |
| `004ac0d0` | Material virtual (`+30`) for `ICellBurnable` (`00ff2040`), `CSolidCell` (`00ff8a6c`), `CGasCell` (`01007bcc`), `CFireCell` (`010096e0`), and `CLiquidCell` (`0100bb90`): `mov eax,[ecx+14]; ret`. A synchronized reader can mirror that getter for these exact vtables, avoiding a guest call at swap. Arbitrary cells are unverified; liquid and gas coordinates still differ. |

There is a concrete candidate upstream starting point: `0122374c` is
the singleton allocated by `00439bb0` through `00635c20`. `007421a3`
passes the singleton's `+10` member to `0073d6a0`, the same world method
called with the main update receiver at `0071a825`. In the main-world
constructor, `00717cdb` installs vtable `010013bc` (`GridWorld@grid` by
RTTI); its slot `+0c`, `004ad900`, returns `this+500`, the embedded grid.
This makes
`[ [0122374c] + 10 ] + 500` a candidate to validate by confirming the
main-world vtable and matching the root seen by the live update. The
`+544` member accessed by save code at `007419f8`–`00741a22` is a
**different**, 256×256 lookup. The candidate is still missing live
identity and lifetime proof. The proven update chain supplies the world
in a register or as a stack argument; its direct lifted calls bypass
`rt_hook`.

The joins establish completion of particular checkerboard submissions, not
coverage for streaming and object lifetime. In particular the Steam image
has `DeleteCellsPartJob` and `DeleteCellsJob` worker RTTI nested in
`IMPL_SaveWorldChunk_Thread`. The save/unload path supplies a null
replacement at `00741951`–`00741959` to `0089c3f0`, which stores it into
the indexed chunk-table entry at `0089c415`. The shutdown/save path
`007420f0` repeatedly calls `0073d6a0` while `[0120800c]` is nonzero
(`00742160`–`007421b9`). This is separate from the checkerboard pending
count; `00dd9456` has no comparable drain check. Next evidence needed:
trace who can enqueue streaming work and identify a normal frame boundary
after the final relevant commit, with no further enqueue before the
read. An idle checksum tests that boundary alongside the ownership and
scheduling proof. No guest grid was dereferenced at swap, and no such
live checksum assertion ran.

## Outcome 2: world-serialization boundary

`00740e80` checks that a chunk exists via `[edx+8]` at `00740f0f`, uses a
chunk-specific path, and builds a `0x200 × 0x200` rectangle at
`00740fe6`–`00740ff0`. It also invokes a world virtual at `00740f6b`
and sets a byte in its returned state at `00740f79`. It is unsafe to treat
this worker as a pure dump API. The autosave paths reference
`??SAV/world/.autosave_world_state` (`00742b22`, `00742fa0`) and
`??SAV/world/.autosave_world_pixel_scenes` (`00742b78`, `007435be`).
The load-side task code calls `0073e950` at `0073b343`; it assembles the
chunk's `.png_petri` path and takes a task record (`this+74` is its world,
`this+20/+24` its coordinates). The later commit at `0073d78f` invokes
`0073c440` with a real task result; `0073c473`–`0073c47a` installs its
chunk pointer through `0089c3f0`. These are guest state transitions with
live world/task objects, not an entry point that takes an arbitrary
float buffer.
There is no verified inverse mapping from density to material/object state
and no verified point to replace cell objects while streaming is idle.
A density file cannot be passed back to the game loader as a chunk.
The [save-grid inventory](savegrid.swift) confirms that the grid belongs
to `world_<x>_<y>.png_petri`; `area_*.bin` carries area metadata and
entity references. Its `--grid` mode still refuses to write output. The
independent decoder below resolves the **on-disk** raster without changing
that tool. The serialized chunk format carries material names, sparse
colors, and physics data. The CA density projection discards that
information, so output `.f32` is not a valid reload input.

## Outcome 3: saved world, depot asset and synthetic fixtures

### Saved world

The [Noita Wiki format record](https://noita.wiki.gg/wiki/Technical:_File_Formats#*.png_petri)
and [NoitaMapViewer's parser](https://github.com/pudy248/NoitaMapViewer/blob/2d0d5d22e3b4a1fb55ce6d8547961b2806ee8473/chunks.h)
identify the missing codec: FastLZ. In this Steam save the envelope is
two little-endian `u32`s: compressed and uncompressed byte counts.
FastLZ starts at byte 8. The second word in Ember's inventory is
**uncompressed bytes**. The decompressed body starts with three big-endian
`u32`s `(24, 512, 512)`, then 262,144 raster bytes. The low seven bits
index a local palette, and bit 7 signals a sparse color. After the pixels
is a big-endian `u32` palette count and, for each name, a `u32` byte length
and those UTF-8 bytes. Next is the `u32` sparse color count followed by
four bytes per color in flagged-pixel order; remaining bytes are out of
scope for the raster probe. This on-disk format is distinct from the
guest rasterizer's intermediate 16-bit material representation.

The native Swift probe used FastLZ's C decoder. On all 18 `.png_petri`
files, envelope lengths, decoded sizes, headers, palette indices and
sparse-color counts agreed. The three 1,071-byte chunks decoded as all
air; the snow chunk above `(1024, -1024)` decoded as 262,105 air and 39
snow pixels. Two independent decodes generated identical input bytes.

The selected chunk, `save00/world/world_1024_512.png_petri`, had the most
water/lava cells: 8,153 `water` and 95 `water_fading`, with no lava.
The local palette resolves by name against `data/materials.xml` from the
current depot WAK. The CA projection uses `air=0`, water and its
descendants `=1`, lava and its descendants `=1.5`; every other saved
material is frozen at `3` to isolate the liquid-under-test. The resulting
grid has 144,741 air and 109,155 fixed cells. No guest save was modified.
The result is the CA's evolution of a real raster at an isolated chunk
boundary; it does not model omitted materials, physics or adjacent chunks.

Source file SHA-256:
`079425142391c205b521854ffd79da2faac2b6f9395f06c7983b2a8005814cbe`.
Density input SHA-256:
`0fed8ef8751bc7d2c3322391e5bcfe79aa6b84013b06e8382c0acf28efe6410e`.
Density output SHA-256:
`20b452f5917d7ed5537b1dd2c594ec1f6cf190312ef1788a30aac71202b17d94`.
The native probe and its sources are tracked under `poc/gpu-sim/`:
`saveprobe.swift` (linked to the vendored MIT FastLZ decoder `fastlz.c`) and
`wakextract.swift` (the depot-WAK extractor for `data/materials.xml`, which
resolves palette names to CA densities). Raw artifacts are in
`build/gpu-sim/`: the decode log, `save-in.f32`/`save-out.f32`,
`inframe-save-{before,after}.png`, and `inframe-save.log`. The `.f32` output
contains host densities only.

```text
# vendored codec + probe + WAK extractor are tracked under poc/gpu-sim/
clang -O2 -dynamiclib -o build/gpu-sim/libfastlz.dylib poc/gpu-sim/fastlz.c
swiftc -O -L build/gpu-sim -lfastlz -Xlinker -rpath -Xlinker @executable_path \
      poc/gpu-sim/saveprobe.swift -o build/gpu-sim/saveprobe
swift poc/gpu-sim/wakextract.swift "$NOITAFORGE_GAME_DIR/data/data.wak" \
      data/materials.xml build/gpu-sim/materials.xml
build/gpu-sim/saveprobe "$NOITAFORGE_SAVE/save00/world" \
      build/gpu-sim/materials.xml build/gpu-sim/save-in.f32
clang -O2 -fobjc-arc -framework Metal -framework Foundation -o build/native/gsim \
      poc/gpu-sim/gsim.m
build/native/gsim grid 512 512 60 build/gpu-sim/save-in.f32 build/gpu-sim/save-out.f32
```

### Control fixtures

Used the Crypt `data/biome_impl/crypt/water_lava.png` material image named
in `data/scripts/biomes/crypt.lua`, extracted from Steam `data/data.wak`.
It is a 220×440 stock pixel scene, not a runtime snapshot or a save. The
offline projection uses the CA's material palette. Water and lava have
game densities 4 and 6 in `data/materials.xml`; the CA uses 1 and 1.5
respectively. Black was treated as empty; white outside-scene pixels and
the three structural colors were treated as fixed boundaries for this test.

| PNG RGB | Cell interpretation | CA value | Pixels before breach |
| --- | --- | ---: | ---: |
| `000000` | cavity | 0 | 41,065 |
| `2F554C` | water | 1 | 12,751 |
| `FF6000` | lava | 1.5 | 10,423 |
| `644600` | wood-wall platform | 3 | 4,938 |
| `786C42` | temple brick | 3 | 15,942 |
| `A16065` | static glass | 3 | 684 |
| `FFFFFF` | outside mask | 3 | 10,997 |

The stock geometry was already settled under the CA. To exercise flow
without inventing an entire scene, the second fixture opened only 240
static barrier pixels: `x ∈ [66,78)` for glass within `y ∈ [78,95)`
and for wood within `y ∈ [276,314)`, with top-left origin. A separate
512×512 synthetic fixture puts lava at every fourth x and water elsewhere
in the top 256 rows, with air below.

Apple M5 Pro, 60 passes; seven invocations per kernel/fixture. Times are
median (min–max) in ms. CPU/GPU columns are the engine's in-loop timings;
wall includes process startup, the CPU reference, Metal compilation and
warmup, transfers, and file I/O. These are **offline** timings.

| Fixture | Metal proposal kernel | CPU ms | GPU ms | CLI wall ms |
| --- | --- | ---: | ---: | ---: |
| Save `(1024,512)` | default | 30.11 (27.90–31.15) | 2.37 (1.61–5.05) | 165.53 (153.53–202.09) |
| Save `(1024,512)` | branchless | 30.47 (26.41–30.69) | 2.79 (1.54–9.79) | 163.31 (156.18–174.47) |
| Crypt | default | 10.68 (9.06–11.52) | 1.87 (1.79–2.25) | 141.32 (136.32–153.85) |
| Crypt | branchless | 10.90 (10.17–11.39) | 2.01 (1.43–2.77) | 137.72 (136.70–143.92) |
| Crypt breach | default | 11.85 (11.73–12.05) | 2.15 (1.73–2.70) | 142.50 (138.01–151.28) |
| Crypt breach | branchless | 11.87 (11.73–12.42) | 2.13 (1.72–2.88) | 140.04 (136.10–142.69) |
| Synthetic | default | 40.05 (39.82–40.96) | 4.26 (4.24–4.61) | 170.23 (165.42–826.74) |
| Synthetic | branchless | 40.16 (39.85–40.70) | 4.31 (1.11–4.71) | 172.18 (167.78–240.24) |

All 56 invocations reported byte-exact CPU/GPU grid and wake and produced
repeat-identical outputs per fixture across both kernels. Per-density counts
were conserved. Save, stock asset, breached asset and synthetic fixtures
respectively changed 440, 0, 832 and 26,164 raster slots. The save GPU
spans and synthetic branchless GPU span are unstable; timings are indicative.

Artifacts in `build/gpu-sim/`: `inframe-crypt{-breach}-{in,out}.f32`,
`inframe-crypt-breach-{before,after}.png`, `inframe-synthetic-{in,out}.f32`,
`inframe-synthetic-{before,after}.png`, and `inframe-{crypt,crypt-breach,offline}.log`.
The before/after images are host-produced density previews. For example:

```text
build/gpu-sim/gsim-slice-a grid 220 440 60 build/gpu-sim/inframe-crypt-breach-in.f32 build/gpu-sim/recheck.f32
```

The breached input SHA-256 is
`4149be051769848021c027e1c50feb18e5f638d2201b918647db4f3a6bfb7f96`;
the output is `78870829ed5661e203477bf15f522c82250fe85fc427caa0553df533b8f3ea90`.
To generate the input from the stock WAK, its little-endian file count is at
byte 4, and its directory starts at byte 16. Entries are `(u32 fileOffset,
u32 fileSize, u32 pathBytes, pathBytes of UTF-8)` with absolute file offsets.
Extract the material PNG above, read the RGBA samples in row order (e.g.
`NSBitmapImageRep.getPixel`), apply the table and optional breach, and write
one native float32 per pixel. The extracted PNG SHA-256 is
`d56172250375a0760cf9cee6f6aa7044d1d302ed72181189637b6e3b72f59d99`.

### Runtime switch and gate

No runtime switch is installed in this outcome: unset, `off`, `cpu`, and
`gpu` leave the existing guest sim in charge. The offline entry point is
`gsim grid`; `GSIM_BL=1` selects its branchless Metal proposal kernel.
There is no frame-effect or dump/reload cost to quote.

`swift tools/check.swift 12345`, explicit Steam depot and isolated save:
`NOITAFORGE_SIM=off` and `NOITAFORGE_SIM=gpu` both exited 0 with scripted
click delivery and launcher exit 0. Both ran the same guest sim. The
Steam-inapplicable GOG address test and unavailable FMOD SDK test were
skipped; the bundle emitted stale-copy warnings. Logs:
`build/gpu-sim/inframe-check-off.log` and `build/gpu-sim/inframe-check-gpu.log`.

`swift tools/noitaforge.swift gsim --no-build --bl` passed 24/24;
`swift poc/gpu-sim/grid-test.swift` passed byte-exact parity, determinism,
and malformed-input rejection.

## Held result contract for Slice B

Version the snapshot and move log together. Record the executable and kernel
versions, frame, world generation, grid origin and extent, chunk identities,
and an initial raster-indexed slot table: identity, material, density,
guest coordinates and occupied/empty status. Indices refer to
`(y - originY) * width + (x - originX)` in that snapshot. Preserve distinct
identities even when densities match.

Emit one variable-length sequence per GPU pass: a little-endian `uint32`
event count followed by ordered `int32` `(src, dst)` raster-slot pairs.
Record **accepted elementary moves**. `src` and `dst` are the positions
immediately before each move, so replay against the initial slot table
identifies the mover and displaced object; repeated moves by one identity
are represented separately. Include empty passes. Deterministic serialization
of independent moves is fine; dependent cascade moves must preserve their
actual order. A final source-index permutation, a set of proposals, or an
unordered atomic append cannot encode that ordering. For faithful replay the
event stream also needs initial mover/displaced identities and guest
eligibility/RNG evidence, or equivalent validation against guest decisions.
Reject out-of-window moves when the snapshot cannot represent their effects.
The current simultaneous GPU cascade is not proof that a guest-valid
sequence exists.

Before replay, validate world generation, chunk/slot identity and a window
of exclusive access that lasts until all calls return. The same read point
must first pass the consecutive idle-swap checksum assertion. Then establish
both position-setter outcomes, conditional displaced removal, dirty-region
expansion, counter decrement, and weighted accumulators as specified in the
[writeback recon](steam-grid-re.md#writeback-synchronization-and-data-contract).
A failed validation must leave the guest untouched.

## Outcome 4: the in-frame read point is established and the switch is installed

The runtime reads the live grid at a safe frame boundary and runs the GPU sim
on it, every quiescent frame, holding the result. The instrumented binary
(`tools/build.swift`-built with `--no-harness`; three game launches, the
decisive log `build/gpu-sim/inframe-live-trace3.log`) proved the boundary;
`runtime/gsimrt.m` + `runtime/gsimrt.h` install it; one batched quiet launch
carries the firing proof.

### The boundary, as traced

- **Read point**: the top of the host `SDL_GL_SwapWindow`
  (`runtime/sdl2.c`), gated on streaming pending `[0120800c] == 0` plus a
  valid singleton/world/vtable; anything else fails closed (guest sim stays in
  charge, the frame is skipped and counted).
- **Root identity**: `[[0122374c]+10]` is the main world (vtable `010013bc`,
  slot `+0c` = `004ad900` = `lea eax,[ecx+500]; ret` -> the embedded grid).
  Chunk-update workers' `[this+45c]` equals the main root: MATCH 59/59 (run 3)
  and 45/45 (run 2), zero mismatches; the root is stable across ~6840 sampled
  swaps.
- **Lifetime**: 24 enqueues (all load bursts; `F_0095d460`, callers
  `0095d4e9`/`0095d52c` <- `F_0073dab0`); commit=60, unload=24; save=12
  (autosaves at ~1s cadence, main thread, caller `00743e48`), delete-all=12
  (one per save), delete-part=96; world-bg=1 per frame (`009a48d0` <-
  `0084c449`, joined pre-swap). `active=000` and `pending=0` at every sampled
  swap; grid updates freeze only on pause (menu/inventory).
- **Idle equality**: PASS at swaps 4102,4103 — checksum `f66622592f9becc2`,
  12 resident chunks, 1,197,096 occupied slots, root `2deb7b10`. Two
  consecutive idle swaps read identical grids: the read point is safe.

### The install

`runtime/gsimrt.m` (module) + `runtime/gsimrt.h` (interface), wired beside
`poc/gpu-sim/gsim.m` through the engine's `SIM_FILES` list
(`engine/build.swift` — launcher-only link; the test links resolve the weak
symbols to stubs, `tools/gl_metal_stubs.c`, because Mach-O ld does not zero
undefined weak symbols). `gsim.m` grew `GSIM_LIB` hook-facing entries (the CLI
`main` steps aside): the library and PSO are cached process-wide, queue and
buffers per sim object, `run` resets the wake buffers and all passes go through
in one command buffer — mirroring `run_gpu` exactly. `sdl2.c` calls
`gsimrt_frame` at the swap top; `main.c` brackets `gsimrt_init` (after chdir,
so `data/` resolves) and `gsimrt_finish` (post-entry AND `atexit` — the guest
quit exits via CRT `exit()` inside guest code, bypassing post-entry, the
lift-ga precedent; a once-guard makes the two paths the same finish).

Env contract: `NOITAFORGE_SIM` (`gpu|off`; unset/off -> guest sim; anything
else -> warn + off), `NOITAFORGE_SIM_PASSES` (default 60),
`NOITAFORGE_SIM_CAP` (bbox cap, chunks per side, default 10 — the trace-save
world is 7x9 disconnected clusters; over-cap is an honest skip with
diagnostics), `NOITAFORGE_SIM_ARTIFACT` (held density PPM; the census tables
land beside it), `GSIM_BL` (the engine's branchless kernel selector).

Per frame the module: resolves the grid (singleton -> world -> grid+8 chunk
table); computes the resident chunks' bounding box as the smallest enclosing
arc per axis on the wrapped 512-wide index space (largest-gap method —
anchor-delta decode broke at the 255->256 index boundary, and the arc's start
out-parameter was itself a dead-store elimination bug the compiler proved by
dropping it); projects every occupied cell slot into the CA density field
(cell+0x14 -> material, the getter `004ac0d0` shared by all five cell vtables;
material+0x34 -> u16 id; the family table — air=0, water=1, lava=1.5,
fire=0.25, else frozen 3, the saveprobe projection plus the engine's fire);
runs the passes through the cached Metal pipeline; holds the result (PPM +
stderr record at run 1, every 600 runs, and at exit). A cell whose material
or id does not resolve is counted and frozen at 3, never a crash.

### The census verdict: the id space is two-pass, not document order

The first run's census (per material id: live count + the live movement
density at material+0x15c, the `0070b2b4` comiss operand, against the
materials.xml inherited density) **refuted** plain document order and
established the live id space: **ids 0..223 are the CellData list in document
order; ids 224..468 are the CellDataChild list in REVERSE document order**
(a prepend-style registration). Evidence: id 5/8/34/116/135/140/158 ==
sand_static/rock_static/wood_static/soil/gold/coal/grass with exact density
matches 10/10/11/6/9/6/6; water=4, oil=1, fire=1 match too. 37 of the 39
census ids match the inherited XML density exactly (cell-weighted
density-match 622512/624077 = 99.75% at run 1, ~959965/1005539 = 95.5% at
run 600 — the residual is exactly the two ids below). Both exceptions have a
mechanism: id 203 (rock_box2d — the name also exists as a child entry under
aluminium; the loader's overwrite leaves the child's density 8 = aluminium's)
and id 319 (meat_cursed_dry — a grandchild registered before its parent under
the reversed order, which falls back to the default density 10 vs chain 6).
Full per-id tables dump to `build/gpu-sim/census-run*.txt` (run 1 + every 600
runs). The census also caught three parser bugs on the way: the child
attribute is `_parent`, a calloc'd 0 density masqueraded as a real 0 instead
of NaN, and parent resolution had to become two-pass (a child's parent can
carry a HIGHER id than the child under the reversed order).

### The proof run

One batched quiet launch (`NOITAFORGE_SIM=gpu`, depot `NOITAFORGE_GAME_DIR`,
scratch `NOITAFORGE_SAVE=build/gpu-sim/trace-save/Nolla_Games_Noita`,
`NOITAFORGE_CLICKS=115:quit`, `-no_logo_splashes -gamemode 0`; log
`build/gpu-sim/inframe-live-gpu-final.log`):

- init: `mode=gpu passes=60 materials=469 cap=10chunks`; the first swaps skip
  fail-closed (root x3 pre-world, pending x3 mid-load), then the sim runs.
- **run #1** swap=303 root=2debdb10, 7 resident chunks, origin (-1536,-1024),
  extent 1536x1536, occupied=624077, mass=1872231.0, gpu=13.47ms (total
  17.01ms), resmass identical, hash `fc7f71a3f3976283`, awake=0 (settled).
- **run #600..#5400**: 12 resident chunks, 2048x2048, gpu 7.77-8.31ms per
  frame, awake 574-630 (water/oil genuinely moving), mass 2991729.5-2992377.0
  with resmass identical at every milestone (drift <= 0.022%, the CA's own
  conservation). The sim runs EVERY quiescent frame: 5657 runs over 5961
  swaps; finish skipped=304 (pending=252, root=52 — the load phase only).
- The held artifact: `build/gpu-sim/inframe-live-sim.ppm` (2048x2048,
  12,582,929 bytes), rewritten at every milestone and at exit.

### Gates and harness

`swift tools/check.swift 12345`: `NOITAFORGE_SIM=off` and `NOITAFORGE_SIM=gpu`
both exit 0 (the bundle-repack WARNINGs are pre-existing noise; the launcher
log carries the gsimrt lines — off: `guest sim in charge`; gpu: init, and the
gate never enters the world, so the finish reports runs=0). `swift tools/noitaforge.swift gsim`
passed 19/19 and `--bl` 24/24 — the harness stayed green through the
`GSIM_LIB` wiring; `build/native/gsim 512 512 60` remains EXACT on both
kernels.

### Bench (owner contract: jungle, uncapped, both mods, NOITAFORGE_FPS=1)

`UNCAPPED=1 swift tools/noitaforge.swift batch jungle 3` — baseline
(`NOITAFORGE_SIM` unset) vs `NOITAFORGE_SIM=gpu`, in TWO machine-quiet
windows. The first window predates two `tools/dev.swift` fixes this tranche
needed: the fps-log parser read the wrong fields (the mod's lines carry frame
avg / worst at t[5]/t[8], not t[3]/t[6] — "no valid runs" before), and the
per-run stderr log was not truncated (`FileHandle(forWritingTo:)` overwrites
from 0 without truncating, so a stale tail leaked into the copied fps logs).
Window 2's gpu arm has both fixes and clean per-rep logs (1 init + 1 finish).
Records: `build/benchbatch/20261217-{221509,221720,222621,222910}/results.txt`.

| metric | base w1 | base w2 | gpu w1 | gpu w2 |
|---|---|---|---|---|
| fps | 63.43 (62.26-66.59) | 47.70 (46.23-48.69) | 29.72 (28.51-30.36) | 29.63 (29.46-29.74) |
| work_ms | 15.81 (15.31-16.15) | 20.43 (19.68-21.64) | 34.09 (33.51-34.85) | 33.99 (33.92-34.47) |
| cpu_ms | 13.42 (12.91-13.80) | 17.31 (16.64-18.68) | 22.42 (21.79-22.96) | 22.33 (22.25-22.80) |

The gpu arm is stable across windows (work_ms within 0.3%); the base arm
(CPU-bound jungle) drifts 15.81 -> 20.43 between windows — the tool's own
usage text warns ~15% per-session noise and repeat sessions, and no owner
input events were logged in either window. The frame effect is honest in
both windows: the in-frame sim adds **+13.6-18.3ms of work per frame** (gpu
34.0 vs base 15.8-20.4) and halves uncapped fps (63.4/47.7 -> 29.7/29.6).

The bench's own gsimrt records (gpu arm): run #1 at swap ~640, 2048x2048 over
10 chunks (gpu 23-29ms, first-run); milestone runs #600-#1800 at 2048x2048,
occupied 1.65-1.85M, mass 4.86-5.41M conserved (resmass identical at every
milestone), awake 7.4k-15.4k, gpu 8.5-11ms. The field FOLLOWS the live grid
(the origin moved with streaming, (-1024,-1024) -> (-1536,5120)). Window-1
rep-1 simulated 1799 of 2802 frames — the skips are the load phase (pending
725, root 119) plus 159 bbox-cap frames where a stray chunk at (-2,13)
stretched the resident arc to 5x16 (the diagnostic line names it; cap 10).
The independent [fps] source (clean window-2 gpu logs) agrees with perfbench:
settled 28.2/28.0/24.9 fps vs 29.63 median.

### Repro

```
export NOITAFORGE_GAME_DIR="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_881100/depot_881101"
build/engine build                                    # product tree (re-lifts clean)
NOITAFORGE_SIM=gpu NOITAFORGE_ROOT=$PWD \
  NOITAFORGE_SAVE=$PWD/build/gpu-sim/trace-save/Nolla_Games_Noita \
  NOITAFORGE_CLICKS=115:quit \
  build/noitaforge -no_logo_splashes -gamemode 0      # the proof run
NOITAFORGE_SIM=off swift tools/check.swift 12345      # gate, both arms exit 0
NOITAFORGE_SIM=gpu swift tools/check.swift 12345
UNCAPPED=1 swift tools/noitaforge.swift batch jungle 3                    # bench baseline
UNCAPPED=1 NOITAFORGE_SIM=gpu swift tools/noitaforge.swift batch jungle 3 # bench switch arm
```

Artifacts (untracked, `build/`): `inframe-live-gpu-final.log`,
`inframe-live-trace3.log` (the decisive trace), `census-run*.txt`,
`inframe-live-sim.ppm`, `check-off.log`, `check-gpu.log`, `bench-*.txt`
(the first, superseded flood-config runs), `benchbatch/<stamp>/` (the
owner-contract matrices).

## Outcome 5: the result lands — the writeback is installed, proven, measured

The GPU sim's densities now write back onto the game's cell objects at the
same proven frame boundary (top of host `SDL_GL_SwapWindow`, gated on
streaming pending == 0): the kernel records every accepted move, the runtime
validates the log against the live grid, and the guest's own move sequence
(position setters, conditional displaced removal, dirty-region merge, counter
decrement, weighted accumulators) replays through the guest's vtable slots on
the **threaded world** receiver — inside the same exclusive window the read
took. Writes are explicit opt-in (`NOITAFORGE_SIM_WRITEBACK=on|gpu`); `gpu`
alone stays the safe shadow command (Slice A's hold-only semantics). The proof
run (trace-save world): **1826 runs, 112,848,026 events, every one applied,
every failure counter zero, reproject EXACT**. The bench rep (jungle): 1786
runs, 109,523,060 events, zero counters; the idle-swap checksum assertion
holds in both directions (delta != 0 logged under play; delta=0 PASS on quiet
intervals — five lines in the probe rep, below). The frame cost is honest:
jungle UNCAPPED work_ms 15.28 -> 53.73 (fps 63.4 -> 18.8), ~+20ms/frame over
Slice A's hold-only arm.

### The contract as built

- **Versioned snapshot** (`RT_SIM_WB_VERSION`): the projection snapshots the
  slot table (cell pointer per raster slot) + the material pointer per slot
  (`snapMat`) + the resident chunks' slot-array bases, and logs
  `snapshot v1: frame=... kernel=3 recv=... origin=... extent=... chunks=...
  passes=... sum=...` (the executable/kernel versions, the frame, the world
  root, the scope and the initial checksum — the contract's header).
- **Event log**: the kernel's sparse mover lists (u64 entries
  `i | dir<<40` — a 40-bit index covers the 5120² default cap; the review's
  "24-bit index fits 4096², not the default cap" is answered by the widening)
  + the dense `Mv` rec log (every slot written every pass — no stale records).
  One exchange per unordered slot pair: mutual head-on pairs deduped (the
  lower-index mover emits), chain events replay in raster order, and the mover
  is whatever occupies src at replay time — the contract's own identification
  rule. Sequential swap replay reproduces the kernel's simultaneous
  resolution: proven EXACT on every CLI scene AND, for the first time,
  **per pass on the live scene** (below).
- **Phase A — validate before the first store**: the live grid must be
  byte-identical to the snapshot (a full re-read of the resident slots — the
  exclusive window) and the chunk table unchanged; then every event is
  prefetched read-only: the cell at each position must still be the expected
  one, with its material (`matRun` — the running expected materials, swapped
  along with the pointers) and a PROVEN vtable. Any incompleteness — a
  missing-chunk event, a pass that outgrew the sparse list, an unsupported
  setter, a material drift — rejects the WHOLE dependent batch (a dropped
  event would make a later move refer to the wrong object or a null mover).
- **Hole handling**: missing chunks are masked as STONE 3.0f in the field (the
  guest's moves verify present slots — the `0089c0d0` sentinel is not
  writable), so the sim never proposes moves into object-less hole air; an
  empty slot in a RESIDENT chunk is air. Holes in the log would reject the
  batch — measured: holes=0 across the whole proof window.
- **Phase B — apply with immediate verification**: the slot swaps + the
  guest's side effects through `call_guest` thiscalls, each event's live slots
  and the mover's/displaced's coordinates re-checked at apply time (a
  partly-committed replay cannot roll back: it records ITS prediction and
  holds the rest). The displaced setter's FALSE AL removes the cell from the
  grid (world slot 18); the mover flag (slot 25) feeds the dirty-region merge
  (world slot 5) as `!AL`; the counter decrement + weighted accumulators run
  on LIQUID movers only — both accumulator groups (+08 and +128) share the
  layout (x-weighted, y-weighted, weight, count), and a false BYTE can select
  the true accumulator (the AL-vs-full-register fix).
- **The idle-swap assertion extends to the writeback path**: the replayed
  table's checksum is the prediction; the next quiescent swap's grid checksum
  must equal it slot-for-slot — compared only on an identical extent +
  generation (origin, chunk count, extent travel with the prediction), with
  the SAME hash initial values both sides (FNV u32 steps, basis
  1469598103934665603). During active play the guest sim legitimately moves
  cells between writebacks (delta != 0 — logged); on a quiet interval the
  prediction lands: `idle-swap check: predicted == actual delta=0 PASS`
  (x5 in the probe rep's window; the final bench reps logged delta != 0
  lines instead — the guest sim was active between their writebacks).

### The receiver: the threaded world, found by breadth not chain

The review's table row `01017b24` (grid `+0c` = `007222b0`, dirty `+14` =
`0072b080`, removal `+48` = `0072b320`) matches the observed move context —
and the observed move context is NOT the main world the frame resolves.
Discovery, in order: (1) the singleton's and main world's own fields — no
match; (2) the threaded driver at `[mainWorld+0x5d0]` (inframe-re.md:
`00718655` stores its driver there) — the field holds a value whose first word
is not a vtable in this state (`vtable=00000080`); (3) a full guest-memory
scan for the vtable word — two hits: `00729c5c` (a code immediate inside a
constructor instruction — its "+0x45c" is adjacent code bytes, rejected by
the grid check) and the real object. The receiver is re-validated per run
(vtable + its grid's table identity).

Two facts the scan had to learn the hard way:

- **`GridWorldThreaded@grid` returns `[ecx+45c]` — the grid is BEHIND a
  pointer** (unlike the main world's embedded grid at +500): the table is
  `[grid+8]`, not `[world+0x464]`. The first implementation read the wrong
  offset and found nothing.
- **The window has PROT_NONE holes and sentinels.** A raw field scan reads
  values that are not object pointers: `-1` sentinels (a word read at
  `0xFFFFFFFF` crosses the 4 GiB mapping's end) and stack-region pointers
  (the bench jungle world's main world holds `0x1A004000` — on the thread
  stack guard, at `STACKS_LO+0x4000`, NOT at a slot boundary). The scan's
  plausibility gate skips `[0x10000, 0xC0000000)` and the whole thread-stack
  slot region; the full-memory scan skips the same region (the per-slot guard
  arithmetic covered the observed guard only by luck).

### The movers are not just liquid: CFireCell classified

The first live mover that failed classification was a FIRE cell (vtable
`010096e0` = `CFireCell`, the vtable row at the top of this file; material id=1
fire, XML density 1 -> CA 0.25). The guest code bytes settle it:

| vtable | slot 19 (set_position) | coords | returns | slot 25 (mover flag) | slot 21 marker |
|---|---|---|---|---|---|
| CLiquidCell | `0070cd80` (`mov [ecx+18],eax; mov [ecx+1c],edx`; notifies via `+3c`) | +18/+1c | true | `0070b110` (material byte, AL) | `0070c6e0` |
| CGasCell | `0070ab80` (`mov [ecx+20],eax; mov [ecx+24],edx`) | +20/+24 | true | — | ~~`00709fc0`~~ `0070a670` (Outcome 6 §9: the real `01007bcc` row — review 2's correction; the old value was fire's marker and would reject a real gas cell. Unexercised: gas=0 in every window) |
| CFireCell | `0070a480` (`mov [ecx+18],eax; mov [ecx+1c],edx`) | +18/+1c | true | `004abfb0` = `xor al,al; ret` — ALWAYS 0 | `00709fc0` |

So fire movers get the proven setter + the dirty merge (third argument 1,
since their flag is always 0) — and NOT the counter/accumulator step (step 5
stays liquid-only: "a CA density is not permission to write liquid +21/+24").
An unknown vtable still rejects the batch; across the proof window the
counter stayed zero (`unsupported=0`): liquid/gas/fire cover every mover and
displaced cell the sim actually produces.

### The bug the proof exposed: a u32 pointer into a u64 list

The prediction walk initially declared the sparse list as
`const uint32_t *evList` (the pre-widening type) — `evList + p *
GSIM_EV_CAP` then advanced 4 bytes per entry instead of 8, so the walk's
"pass p" read the wrong region of the list (pass 4 read pass 2's entries).
Symptoms: null movers with `rec[i]=0` — the event belonged to an earlier
pass than the rec it was validated against. The CLI had already proven
sparse==dense per pass (the check there used the right type); the live walk
had not. Fixed to `const uint64_t *evList`; the null-mover diagnostics
(backward scan of the materialised list for the slot's earlier touches,
per-pass boundary bookkeeping) stay — they found the bug and cost nothing on
the clean path. Same family as the review's `mv[j]` vs `mv[p*n+j]` find:
index arithmetic that the dense path hides.

### Per-pass proof on the live scene (`checkdump`)

The CLI scenes only ever proved replay==kernel at the FINAL table; the
writeback needs it per pass. `NOITAFORGE_SIM_DUMP=path` writes the first
writeback run's scene (the projected field + the rec log + the sparse lists);
`build/native/gsim checkdump FILE` then runs the kernel's own pass machinery
(the CPU reference the harness proves bit-exact vs the GPU kernel) against a
sequential replay of the log, EVERY pass, and compares the rec logs. On the
live trace-save scene (2048x2048, 60 passes, 180357 events):

```
checkdump: 2048x2048 passes=60
  sparse==dense: EXACT (dense 180357 events, sparse 180357)
  rec log cpu==gpu: EXACT at ALL passes
  per-pass kernel == sequential replay: EXACT at ALL passes (unless diverged above)
```

The equal-density identities the review warned about (two waters swapping —
invisible in a density table) are exactly what this check covers with
pointers on the writeback side and densities on the kernel side.

### The review's six corrections, as resolved

(REVIEW-Astra-2026-12-17.md §3 + verdict; cited throughout.)

1. **Fail-closed writes via explicit opt-in** — `NOITAFORGE_SIM_WRITEBACK`
   `on|gpu` installs; `gpu` alone stays hold-only (Slice A's semantics);
   unknown values warn and hold. The shadow commands are safe to run again.
2. **Threaded-world receiver** — discovered by breadth (fields -> driver ->
   full-memory scan), re-validated per run; the dirty merge, the removal
   handoff and the +08/+128 accumulator groups all go through the threaded
   world's vtable slots (the review's "don't assume +08/+128 writes on main
   reach those aggregates"). The `0070cc00` world argument is captured by
   construction: the receiver IS the object whose vtable row matches the
   observed move context, and its grid is checked to be the projected table.
3. **AL byte returns** — the mover flag and the displaced setter are tested
   as `(r & 0xff)`; a false byte can select the true accumulator (both
   branches compared against the guest's move semantics in the contract).
4. **Incomplete logs rejected before the first store** — hole/overflow/
   unknown-setter/material-drift reject the whole dependent batch; missing
   chunks masked as stone (holes=0 measured); the sparse index widened to 40
   bits (u64 entries — the 5120² cap fits); the mutual check reads
   `rec[j]` with `rec = mv + p*n` (the review's off-by-pass find).
5. **Transaction validation** — pinned scope (origin/extent/chunk count
   travel with the prediction; the idle comparison happens only on identical
   extent + generation); per-event preflight of identity, material (`matRun`)
   and proven vtable before the first store; immediate slot+coordinate
   verification at apply time; both hash sides start at the same FNV basis;
   a recreated cell can reuse an address — the coordinate check catches it.
6. **The census needs a wider sample** — the census runs at every milestone
   (run 1 + every 600): `census-run1/600/1200/1800.txt` survive from the
   proof run (03:53-03:55), and `census-run2400..5400.txt` from the probe
   rep killed mid-window (02:48-02:50 — the final bench reps reached 1786
   runs, and their own census files were overwritten by the later proof
   run). The review's evidence stands and is reproduced live:
   `census id=255 n=338298 live=10
   xml=gem_box2d_yellow_sun/8` (bench log
   `20261217-222910/jungle_1.fps.log`) — the two-pass ordering stays a
   working map, not an identity oracle; per-admitted-family name/density
   verification (fire id=1: `1 5783 1 fire 1` — live density == XML density);
   unknown builds/mappings stay lifted (frozen 3 + counted: bad-mat=0
   bad-id=0; density-match 971533/1393356 on the trace-save world — the
   residual is the gem/box2d family, exactly the wider-sample story).

### The proof run (final binary)

One batched quiet launch (`NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on`,
trace-save scratch, `NOITAFORGE_CLICKS=115:quit`; log
`build/gpu-sim/inframe-live-wb-final3.log`):

- init: `mode=gpu passes=60 materials=469 cap=10chunks wb=1`; the receiver
  found (threaded world, vtable `01017b24`, its grid == the projected table).
- **run #1**: swap=320, 10 chunks, 2048x2048, 31585 events, all applied;
  `wb=15.51ms [verify=3.30 pred=6.07 apply=1.55 post=4.59]`;
  **`wb reproject: EXACT (0/4194304 cells differ: holes/removals)`** — the
  writeback landed in-world, not just on paper.
- **milestones #1200/#1800**: ~57-58k events each, wb=12.0-12.3ms.
- **finish**: `runs=1826 swaps=2147 skipped=321 [pending=253 root=68] wb
  events=112848026 applied=112848026 removals=0 holes=0 verifyFails=0
  mvFails=0 sparseFails=0 overflow=0 unsupported=0 matFails=0 midFails=0`.
- The idle-swap deltas are non-zero here (the guest sim genuinely moves cells
  between writebacks during active play — logged at milestones; zero PASS
  lines in this run's log); the PASS lines (predicted == actual, delta=0)
  come from the probe rep's quiet intervals — five of them, below — the
  assertion holds when the world is quiet, exactly as contracted.
- The wb artifact: `build/gpu-sim/inframe-live-wb.ppm` (the result's colours
  with every slot the writeback moved highlighted white — the world's own
  change), beside the held `inframe-live-sim.ppm`.

The bench rep (jungle, the final binary) carries the same record under play:
`runs=1786 swaps=2835 skipped=1049 [pending=731 root=151 bbox-cap=167] wb
events=109523060 applied=109523060` + every counter zero, reproject EXACT
(3 lines in the rep's log, 0/4194304 cells differ), and idle-swap deltas
non-zero under play (the guest sim genuinely moves cells between writebacks —
the honest case). The five `idle-swap check: predicted == actual delta=0 PASS`
lines belong to the probe rep killed mid-window (its fps log was overwritten
by later reps; `census-run2400..5400.txt` survive from it) — the assertion
holds when the world is quiet, exactly as contracted.

The bench also stress-tested the scope machinery the review asked for: the
field FOLLOWS the live grid (sim recreated across 2048x2048 -> 2560x2048 ->
15-chunk bboxes -> 2048x5120 -> ...; the bbox-cap skips are honest diagnostics;
the pending prediction is dropped, never compared, across an extent change).

### Bench (owner contract: jungle, uncapped, both mods, NOITAFORGE_FPS=1)

ONE machine-quiet window, two arms, `swift tools/noitaforge.swift batch
jungle 3`: records `build/benchbatch/20261218-031915/` (base) and
`build/benchbatch/20261218-032144/` (gpu+wb). The gpu arm needed
`TIMEOUT=600` — at ~19 fps the mod's 1800-frame window outlasts the default
120 s wait (the first 300 s attempt was killed mid-window; its writeback
record was clean to the kill point — every counter zero, five idle-swap PASS
lines, reproject EXACT — but the mod's window never completed, so it scores
no fps).

| metric | base | gpu+wb |
|---|---|---|
| fps | 63.40 (56.07-63.86) | 18.82 (18.63-18.94) |
| work_ms | 15.28 (14.42-16.71) | 53.73 (53.70-54.61) |
| cpu_ms | 12.97 (11.82-13.94) | 40.67 (40.47-41.07) |

The frame effect: **+38.45ms of work per frame** (15.28 -> 53.73), fps 63.4
-> 18.8. Against Slice A's hold-only arm (work_ms 33.99-34.09, fps 29.6-29.7,
same bench, prior window): the writeback adds **~+20ms of work per frame**
(~11 fps) — the wb's own ~10-15ms on quiescent frames (verify ~2-3, pred
~2-6, apply ~1.2-1.9, post ~4-5; measured at the milestones), plus the
guest's own sim paying for a world that genuinely changes. The gpu arm's
reps are tight (work_ms span 1.7%) — the sim dominates the frame
deterministically; the base arm drifts 12% (the tool's known session noise).
`fps_per_300_frames 19.6 -> 16.6` and the independent `[fps]` source
(15.4-16.2 late) show the entity-accumulation tail both arms have.

### Gates and harness (final binary)

`swift tools/check.swift 12345`: `NOITAFORGE_SIM=off` and
`NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on` both exit 0 (one x87
difftest trial timed out at 10 s under the bench window's load — a flake,
clean on the re-run). `swift tools/noitaforge.swift gsim` passed 19/19 and
`--bl` 24/24. The CLI: `build/native/gsim 512 512 60` match=EXACT + move log
EXACT (102220 events) + replay EXACT + sparse==dense EXACT on BOTH kernels,
the cascade scene EXACT (43454 events), the 4-size sweep EXACT throughout;
`checkdump` per-pass EXACT on the live scene (above).

### Repro

```
export NOITAFORGE_GAME_DIR="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_881100/depot_881101"
build/engine build                                    # product tree
clang -O2 -fobjc-arc -framework Metal -framework Foundation \
  -o build/native/gsim poc/gpu-sim/gsim.m             # the CLI proofs
NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on NOITAFORGE_ROOT=$PWD \
  NOITAFORGE_SAVE=$PWD/build/gpu-sim/trace-save/Nolla_Games_Noita \
  NOITAFORGE_CLICKS=115:quit \
  build/noitaforge -no_logo_splashes -gamemode 0      # the proof run
NOITAFORGE_SIM=off swift tools/check.swift 12345      # gate, both arms exit 0
NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on swift tools/check.swift 12345
UNCAPPED=1 swift tools/noitaforge.swift batch jungle 3                    # bench base
UNCAPPED=1 NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on TIMEOUT=600 \
  swift tools/noitaforge.swift batch jungle 3                              # bench wb arm
```

Artifacts (untracked, `build/`): `inframe-live-wb-final3.log` (the proof),
`inframe-live-wb-final2.log` (the pre-fix proof — the u64-list walk),
`wb-dbg*.log` (the discovery chain: receiver, fire cell, the u32/u64 list
bug, the guard-page crash), `live-scene.bin` (the checkdump input),
`inframe-live-wb.ppm` + `inframe-live-sim.ppm`, `census-run*.txt`,
`benchbatch/20261218-{031915,032144}/` (the owner-contract window).

### What Slice B does NOT claim (later tranches)

- The Swift RNG constants vs Steam `0070b200`'s (the sim's hash3 is the
  engine's own — the eligibility decisions are the sim's, validated against
  the guest's move SEMANTICS, not the guest's RNG).
- The mass-spread reading (the field's density mapping is the saveprobe
  projection; the live densities at material+0x15c differ per material).
- The Metal kernel races (`smAny |=`, the `WkPrev`/`WkN` aliasing) — proven
  benign for the final table and the rec log (checkdump: cpu==gpu EXACT at
  every pass), not re-derived from first principles.
- The replacement bench arm (guest vs exactly-once GPU) — the double-
  simulation cost is measured, not removed.
- The live lava/water interface probe before any default-consideration: the
  writeback is opt-in; making it default needs that probe.

## Outcome 6: the transaction clears the bar — priced, probed, kept experimental

> **Superseded in part.** Review 3 corrected the pricing and ownership claims
> (Outcome 7 §6's supersede table); review 4 corrected the timing sum, the
> drift scene attribution, the control and the rates (Outcome 8). The blocks
> below are kept as history — where a number still matters, Outcome 7 §6 and
> Outcome 8 point at the correction.

Basis: [review 2](REVIEW-Astra-2-2026-12-18.md) — its six corrections and the
verdict they carry ("fail closed **before mutation** and prove update
ownership ... Don't widen live writes on the strength of these runs"). Slice C
clears the transaction bar on the installed code, prices the liquid-only batch
against it, runs the interface probe, closes the small leaks, and takes the
stop condition review 2 §4.3 set. Writes stay opt-in.

### 1. Ownership: the inventory, the attribution, the consumers

`rt_find_tworld` no longer returns at the first match: it inventories EVERY
vtable-`01017b24` object whose `+0x45c` grid is our projected table
(`RT_RECV_MAX 64`), logs each receiver's state
(`region/bounds/dirty/folded/acc1/acc2/st46`), and picks the commit receiver
by the proven test (its grid `==` the projected table). The memscan's
`rt_plausible` hole is closed too: the `g=574` stack-field case (review 2
§1.2's `00729c5c` immediate) no longer dereferences — the scan logs it and
falls through (`grid=00000574 grid+8=00000000`).

The proof run's inventory: **449 vtable hits, 64 with our grid** (the jungle
bench window: 641 hits, 64); the commit receiver `2b1b4610` (vtable
`01017b24`; its grid `2ded7010` == the projected table). The 64 are the
driver's pooled receivers (`0072956b–007295cc` allocates/pops;
`007295d5–00729603` sets region fields; `007297d5` maps).

Attribution telemetry (review 2 §1.2's "commit in the owning context"
question): per event, count the receivers whose REGION field contains the
destination and those whose CURRENT BOUNDS contain it. The result is the data
for the rule: **owned=0, ownerless=100%** (8,710,070/8,710,070 trace-save;
jungle reps multi=1389/1134/884, bounds=774/150/644, ownerless the rest).
The inventory's region fields are stale job assignments — they contain no
committed destination. The grid-match proof stays the operative ownership
test; a region-based rule has no data behind it yet.

The consumer-side brackets (the trace's job — effects reaching consumers
BEFORE the next reset):

- **dirty**: our merge writes the owner's `+0x480..48c` rect (0072b080:
  `+480/+484` min, `+488/+48c` max); the post-commit readback compares it
  against the committed bbox — **dirty landed=3108/3108** trace-save
  (1822/1825, 1825/1825, 1825/1825 jungle reps): the committed extent lands
  on the owner's dirty rect every time.
- **fold**: the next run observes `+0x570..57c` against the previous
  commit's bbox (covers/not/empty). Trace-save: **empty=3109/3110** — the
  folded rect is consumed and reset before our next observation (the
  driver's per-receiver read at `007284a4–cb`); the effect reaches the
  consumer. Jungle (active world): covers=3/29/28, not=1818/1795/1796,
  empty=0 — the fold persists and mostly EXTENDS past our bbox (the guest's
  own moves widen it; ours are a subset).
- **ACC**: pre-commit snapshots, post-commit readback, and an entry bracket
  (pre vs the last commit's post). **accMoved=0 across 3108 runs**
  (trace-save): nothing touches the accumulator groups between commits.
  `GSIMRT_ACCDBG` shows the groups move only INSIDE the commit window — the
  rem-gated merge plus the liquid setter's `+3c` notify: jungle run #1
  `dacc1=(...,+42)`; trace-save run #600's `count=14` accumulated inside an
  earlier commit's window. FullUpdate's reset (`0047da20(this+8)`, records 0
  and 4 at `+08`/`+128`) never races our observation on the commit receiver.
  Jungle reps: accMoved=1/7/2 — the guest's own activity, bracketed.

### 2. The transaction: separated counts, whole-batch preflight, gates

> *Corrected (review 4 §2, Outcome 8 §2): the rejected batch's materialised
> prefix now counts separately (`rejected`); a post-store mid-fail INVALIDATES
> the prediction and captures the actual slots (the old code recorded the
> replay's prediction, which cannot represent callback effects); removals
> accrue before the mid-fail return; midFails=0 means the path was never
> exercised in the proof run.*

- **produced / committed / verified counted separately**: `wbProduced` at
  materialization; `wbApplied += applied` AFTER the loop — a mid-fail prefix
  INCLUDED (the old code accrued events+applied together after the return,
  losing both); `wbVerified` = post-store gate passes. Proof run:
  **produced=committed=verified=8,710,070** (jungle reps: 120,423,890 /
  148,534,170 / 108,433,821 — same equality).
- **Reject reasons 1–11** (overflow, holes, unsupported, matFails, realloc,
  recFails, dupFails, geomFails, acctFails, kindFails, flagFails) — all
  zero in every run; a `continue`-on-geom hole became reason 8.
- **Whole-batch preflight before any store**: duplicates, `rec[i]==m`,
  geometry, accounting, mover class, and the census binding — the live
  POINTERS against the census's first-wins per-id vtable (`idVT`) and veto
  byte (`idFlag`, material+`0x160`). Names stay XML's (no live name field
  located — flagged); the census dump now carries `live-vt veto-flag miss`
  columns, and the mismatch families print from the census's own numbers
  (this world: `319/meat_cursed_dry(miss=88372) 203/rock_box2d(270)
  463/spark_red(138)` — the world mutates between debug runs).
- **Post-store gate**: both objects AND their coordinates after the
  callbacks — the pre-store checks caught the ENTRY state; this catches the
  EFFECT. A mid-fail records the committed prefix's prediction and holds the
  rest (midFails=0).
- **checkdump rc**: 0 only when every gate held (rec log bit1, sparse bit2,
  controls bit4). Both negative controls FAIL as required: zeroed pass-0
  count -> failed as required; duplicated entry -> failed as required
  (180357 EXACT).
- **snapshot v2** prints the INITIAL checksum + the prediction + the exe id
  (`exe=808d2a0a` — `EXE_SHA256`, the image the layout is bound to); v1
  printed the after hash as "sum".
- **reproject**: the RESIDENT mask (`nchunks × 512²` slots — 2,621,440 at
  run 1, not the 4,194,304 box area), comparing live POINTERS to the
  prediction's table: **EXACT 0/2621440** (0/3145728, 0/3407872 at later
  milestones; 1.3–1.9ms).

### 3. Determinism: the wake buffers (Design B)

The old `WkPrev==WkN` alias was SEMANTIC: the triple-static skip needed WkN
to hold S_{p-1} so a skipped cell's stale bit was already 0. A naive
3-buffer rotation broke it (wake DIFF 258394 vs 6385). The fix keeps the
alias's invariant explicit: three buffers (cur=p%3, prev=(p+2)%3,
next=(p+1)%3) + UNCONDITIONAL WkN writes — every non-skip path always
fetch_and, the skip path clears the stale bit — and `smAny` became a
threadgroup `atomic_uint`. Don't regress: the three buffers must stay
distinct. Verified: wake EXACT, move log EXACT (102220 events), both
kernels; 512² EXACT; cascade EXACT (43454); sweep 12/12 EXACT; checkdump
60-pass EXACT. `gsim_gpu_create`'s area cap went 16,777,216 -> 26,214,400
(a 5120² key fits; the sim doesn't — review 2 §1.4), and `NOITAFORGE_SIM_DUMP`
writes `dc/dl` only when the sparse buffers exist (passes > 1024).

### 4. The controlled no-update pair (strict idle)

> *Corrected (review 4 §2, Outcome 8 §2): strict FAILS count-and-continue —
> it never holds a batch; the check scene's `runs=0 swaps=2981` (launcher
> log, not 2,983) supplies no controlled no-update comparison — the pair is
> OWED; predDrops=6/7/7 confirm the adjacency test.*

The prediction now pins `predRecv/predTable/predSwaps` — a different
generation drops it without comparing. `NOITAFORGE_SIM_STRICTWB` makes the
check strict: with the pins held, delta==0 PASS; **delta!=0 FAILS**
(`strictFail`) instead of `guestMoved` — review 2 §1.5's "fail on any
change". The proof run under strict: **strictFail=3107** — every compared
pair had the guest sim move cells between writebacks (active play; the pins
held and the change was caught), `idle pass=0`. The jungle reps log the
honest play case: guestMoved=1786–1790. The five overwritten PASS lines are
retired — the totals live in the finish record
(`idle pass/guestMoved/strictFail` counted separately).

### 5. The interface probe (review 2 §4.2)

> *Corrected (review 3 §4, review 4 §F, Outcome 8 §1): "zero lava
> opportunities in-world" stands, but the probe's numbers were rebuilt — the
> buffer-lifetime bug is fixed, driftGeo=805 is NOT the gas-only rule's
> doing (only 7 L→W rolls discriminate it), the causal settling claim is
> retracted (the sensitivity replay settles too), and the mixed-axis rates
> are dropped for the candidate/roll/executed stratification.*

The live worlds have no lava: the trace-save census has no lava row
(saveprobe: 8153 water, 95 water_fading, no lava) and the jungle reps' fams
agree (lava=0). Zero lava opportunities in-world — recorded inconclusive, as
the review allows. The crafted CLI probe (`gsim probe W H passes`;
`build/gpu-sim/probe-interface.txt`) supplies the interface: a water pool
beside a lava pool on a stone floor — the horizontal lava|water pair (the
vertical boundary), water|water (pool interior) and water|air (side edges)
controls, "a controlled interface with supporting solids so other motion is
excluded" (steam-grid-re.md).

Counted per pass on the CPU reference: opportunities (the pair classes
present), attempts/rolls (`move_of_s`'s gates, stratified), swaps (accepted
moves, by mover density = identity in this scene), settling (the swap curve
to a SUSTAINED zero tail). The GPU runs the same scene for the matched
per-pass swap counts: **EXACT**. Results (128×128, 1200 passes):

- the interface **settles**: swaps=0 from pass 111 through 1199 — the
  drift-into-gas-only rule is what makes a settled lava/water interface come
  to rest (the header's claim, measured);
- the rule gap is **stratified**: at pass 0, drift rolls OK=815 of which
  driftGeo=805 were rejected by the gas-only rule — the absence of horizontal
  liquid swaps is the rule, not the rolls; lava's viscous fall rejections
  (fallRej) count separately;
- swaps 1525 (lava=51, water=1474, fire=0): the interface mixes via vertical
  exchange, then rests; water|water never proposes (equal density: no
  candidate — the control holds);
- the sim's rolls are hash3-position-seeded; the guest's own roll
  (`0070b200`: `%101 < 75`) is NOT reproduced — the counts are the sim's
  gates, stratified, not guest parity (steam-grid-re's rule-gap contract).

### 6. Pricing the liquid-only batch (review 2 §3/§4.3)

> *Corrected (review 4 §3, Outcome 8 §3): the 2.26%/97.7%/2.3% mix is the
> run-1-distorted sample count, not a representative rate (0.394%/0.419%
> later milestones); "only apply scales / at most 6.5 ms / 44×" are retracted
> (removing fire changes proposals and wake); "10–15 ms" is replaced by the
> per-row sums (23.25 C / 29.01 D excl-run-1); the displacement row is
> B 252% / C 326.6% / D 384.8%.*

Fams telemetry (per-run mover family breakdown, vtable-classified): jungle
milestone samples — **liquid=19,461 (2.26%), fire=840,849 (97.7%), gas=0,
lava=0**; trace-save — liquid 0.07–1.1% of the milestone-window movers
(run #1 is 100% liquid — the early world before fire shows), fire dominates,
lava=0 (Slice B's checkdump replay agreed: 94.5% fire movers, zero lava). A
liquid-only batch replays ~2.3% of the jungle movers (~44x less mover work).

But the bridge's fixed costs don't shrink with movers: verify (projection +
preflight) 1.9–5.7ms, pred (copy+hash) 2.8–5.3ms, post 3.9–4.6ms, and the
GPU's own 60 passes over the full grid (encode-through-completion median
12.84ms, review 2's table) — the kernel cost is per-cell, not per-mover.
Only apply (1.4–6.5ms) scales with movers; zeroing it saves at most ~6.5ms.

The frame increment (owner-contract bench, this window — jungle, UNCAPPED=1,
both mods, NOITAFORGE_FPS=1, TIMEOUT=600):

| metric | base | gpu+wb |
|---|---|---|
| fps | 70.77 (70.11-71.41) | 17.64 (17.13-18.01) |
| work_ms | 13.55 (13.49-13.88) | 57.80 (57.01-60.00) |
| cpu_ms | 11.38 (11.26-11.60) | 42.81 (42.09-44.17) |

**+44.25ms of work per frame** (Slice B's window: 15.28 -> 53.73 = +38.45;
the delta is cross-window plus the new telemetry's own cost). Holding the
increment fixed still needs 252%+ displacement (review 2 §3); deleting ALL
baseline work leaves a deficit. The cheapest safe bridge — liquid-only —
still pays verify+pred+post+GPU ≈ 10–15ms per quiescent frame against a
removable budget smaller than the increment.

**Verdict: no batch closes the budget. Keep the writeback experimental
(opt-in); don't widen live writes.** The stop condition review 2 §4.3 set —
taken. The bench records: `build/benchbatch/20261218-{053638,053841}/`; the
knobs lines now record the effective mode (`sim=off wb=- passes=60 cap=10` /
`sim=gpu wb=on passes=60 cap=10` — the dev.swift leak closed).

### 7. The fidelity fix (review 2 §4.2, fidelity.swift:400–414)

`canMove` now matches the `0070b200` disassembly: a NULL target is accepted
WITHOUT consuming a roll; the two vtable early-outs (dst `vt+0x60` flag,
class `vt+4 == 4`) are documented as unmodeled; the roll comes first
(`214013/2531011` — Steam's constants), `%101 < 75` rejects (ge75 = Steam;
lt75 kept as the sensitivity); THEN flags/density (mover strictly denser).
The world+4 consumer trace (including fire's `00709fe8–fc` body) is
documented in the header. `swiftc -O` compiles; runs exit 0. Correcting
Swift doesn't preserve the stream when guest calls disappear — the writeback
replays the guest's own sequence, so the fidelity model stays the reference,
not the stream.

### 8. The small leaks (review 2 §1.1/§1.4/§4)

- `SetupApp.swift`: the GUI bench's shadow preset clears
  `NOITAFORGE_SIM_WRITEBACK` — the bench no longer inherits an exported
  writeback variable when selecting `gpu`.
- `dev.swift`: benchbatch records the effective knobs (`sim= wb= passes=
  cap=`; defaults off/-/60/10) + the usage docstring.
- The area cap, the SIM_DUMP sparse guard, snapshot v2 and the reproject
  mask: §2/§3 above.

### 9. The gas row (review 2 §1.3)

`RT_SIM_VT_GAS_M21` 00709fc0 -> **0070a670**: the real CGasCell `01007bcc`
row (`+4c=0070ab80` setpos, `+54=0070a670` @grid) — review 2's correction;
the old table required fire's marker and would reject a real gas cell.
Unexercised: gas=0 in every window (no gas mover observed in any world
sampled) — the row is corrected but unproven; "keep it excluded unless
needed" stands until a world produces gas.

### 10. Gates (final binary)

- `checkdump` rc=0: sparse==dense EXACT (180357 events), BOTH controls fail
  as required, rec log cpu==gpu EXACT at ALL passes, per-pass kernel ==
  sequential replay EXACT.
- Harness 19/19 + `--bl` 24/24; `check.swift 12345` off / gpu+wb /
  gpu+wb+strict all exit 0.
- CLI: 512² EXACT (102220 events, replay + sparse==dense EXACT), cascade
  EXACT (43454), probe GPU-matched EXACT.
- Proof run (trace-save, CLICKS=115:quit, STRICTWB=1;
  `inframe-live-wb-final5.log`): runs=3110 swaps=3426 skipped=316
  [pending=253 root=63]; produced=committed=verified=8,710,070;
  removals=0 holes=0; every reject counter 0; midFails=0; reproject EXACT.

### 11. What Slice C does NOT claim

> *Corrected (review 3 §1/§3, review 4 §1, Outcome 8 §1): the fold
> consumer's covers/not/empty counts observe the fold RECT only — the fold
> and read sites are sampled by nothing, so empty is also consistent with
> never-folded; the region rule got thin jungle data (owned=337/multi=426 of
> 123M, all at run 600); the ~6ms increment growth is cross-window, the scan
> cost unestablished.*

- **The attribution rule**: the region/bounds telemetry says ownerless —
  the grid-match proof remains operative; a region-based ownership rule has
  no data behind it yet.
- **The fold's downstream consumer** beyond the driver's read
  (`007284a4–cb`): the covers/not/empty counts observe the fold RECT, not
  what the driver did with it.
- **Guest RNG parity**: the sim's hash3 rolls vs `0070b200`'s `%101` —
  eligibility semantics validated, not the RNG.
- **The gas row** (corrected, unexercised); fire setter safety is not fire
  movement semantics.
- **The frame increment's ~6ms over Slice B's window** (57.80 vs 53.73) is
  cross-window plus the telemetry's own cost — not a clean regression
  measurement.
- **Replace**: still parked (P6.8's render/compute timeline gate); the
  double-simulation cost is measured, not removed.

### 12. Numbers and repro

```sh
# CLI proofs
clang -O2 -fobjc-arc -framework Metal -framework Foundation \
    -o build/native/gsim poc/gpu-sim/gsim.m
build/native/gsim checkdump build/gpu-sim/live-scene.bin   # rc=0, controls fail
build/native/gsim 512 512 60                               # EXACT, 102220 events
build/native/gsim dump 512 512 60 out.ppm cascade          # EXACT, 43454 events
build/native/gsim probe 128 128 1200                       # the interface probe

# harness + gates
swift tools/noitaforge.swift gsim          # 19/19
swift tools/noitaforge.swift gsim --bl    # 24/24
NOITAFORGE_SIM=off swift tools/check.swift 12345
NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on swift tools/check.swift 12345
NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on NOITAFORGE_SIM_STRICTWB=1 \
    swift tools/check.swift 12345

# the proof run (trace-save world)
NOITAFORGE_GAME_DIR=<depot_881101> NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on \
NOITAFORGE_SIM_STRICTWB=1 NOITAFORGE_ROOT=$PWD \
NOITAFORGE_SAVE=$PWD/build/gpu-sim/trace-save/Nolla_Games_Noita \
NOITAFORGE_CLICKS=115:quit build/noitaforge -no_logo_splashes -gamemode 0
# GSIMRT_ACCDBG=1 for the accumulator brackets

# the owner-contract bench (two arms)
UNCAPPED=1 NOITAFORGE_FPS=1 TIMEOUT=600 swift tools/noitaforge.swift batch jungle 3
UNCAPPED=1 NOITAFORGE_FPS=1 NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on \
TIMEOUT=600 swift tools/noitaforge.swift batch jungle 3
```

Evidence: `build/gpu-sim/{inframe-live-wb-final5.log,accdbg2.log,
probe-interface.txt,checkdump-final.txt,census-run*.txt}`,
`build/benchbatch/20261218-{053638,053841}/`.

## Outcome 7: the decision recorded — keep lifted; the probe, the gates and the record corrected

Basis: [review 3](REVIEW-Astra-3-2026-12-18.md) — ON TRACK WITH CORRECTIONS,
and the strategic decision taken: **KEEP THE LIFTED DEFAULT, park the
present-time writeback, don't send the owner into a write-enabled play-test
to decide it.** Slice D is correctness: the probe's buffer lifetime and pair
accounting, the gate hardening, the attribution recomputation, the corrected
pricing — and the record corrected where review 3 supersedes Outcome 6's
numbers (pointers, not deletions). No new strategy; no new benches beyond the
attribution recomputation.

### 0. The decision, as recorded

Two separate statements, kept apart:

- **The full-box stop (MEASURED).** B's full-box writeback costs what it
  costs: the bench increments below. Holding the increment fixed needs 326.6%
  displacement (review 2's window) / 384.8% (Slice D's window); even deleting
  the entire baseline leaves 30.70 ms / 39.28 ms to cut. "No demonstrated
  batch pays" — this is the demonstration.
- **The replacement hypothesis (UNPRICED).** A liquid-only / active-rect
  replacement has never been measured: no suppress-only bound, no matched
  no-store arm, no active-region/cadence measurement, no heavy/flood
  comparison — item 5(a-c) is DEFERRED, not passed or falsified. "No batch
  closes the budget" overclaimed; "no demonstrated batch pays" is the claim.

**Reopen conditions** (any one): a trace showing expensive, separable liquid
jobs in a target scene; a guest change giving a safe batch boundary; a
cheaper bridge. The pricing protocol when reopened: isolated active
rectangles plus halos at actual job cadence, persistent wake and
touched-slot validation, against the same restored tick with only eligible
work suppressed — including exposed wait, replay, fallback and barrier tails.
Stop if there's no margin or the first dependent read forces per-cell
synchronization. P6.8's combined render/compute timeline is a separate
question, not the Replace gate.

### 1. The probe: buffer lifetime, pair accounting (review 3 §4)

**The regression, fixed.** `gsim probe 128 128 2` returned 1 ("final grid
DIFF"): the CPU loop aliased `aC` through `dst` — even counts copied the
penultimate grid over the final (hidden by the long zero tail), odd counts
freed `aC` via `dst` and freed it again. The scratch is now DEDICATED; the
final state is always in `src` after the loop, the final wake always in `wk`;
`rc=0` on 2-pass, 3-pass and 1200-pass runs. The GPU comparison now compares
DIRECTION BYTES (not `!!` occupancy), the final wake and the final grid —
all EXACT.

**The pair accounting, corrected.** The old rates divided ALL swaps by each
pair denominator — sleeping pairs kept contributing to the 57,600 adjacencies,
so 0.0265 was not a lava/water swap rate. Now: opportunities count pairs with
AT LEAST ONE AWAKE cell (the all-pairs adjacencies print too, for reference);
drift rolls stratify by DIRECTED target (mover × side); accepted moves are
attributed by directed pair (mover × displaced, vertical/horizontal) to the
opportunity classes; early-outs (awake, no roll) count separately.

**The corrected fixture reproduces Astra's independent replay exactly**
(`build/gpu-sim/probe-interface.txt`, 128×128, 1200 passes):

- 1,525 moves, last move at pass 110, settled tail from 111 ✓;
- of the successful drift rolls only **7** (L→W) distinguish gas-only from
  strictly-lighter drift — not 805: at pass 0 the 805 geo rejections included
  W→W (497), L→L (292) and W→L (9), which BOTH rules reject (Astra's p0
  table: W→W 497, L→L 292, W→L 9, L→W 7, W→air 6, L→air 4). The cumulative
  matrix prints W→W=819 L→L=300 W→L=9 L→W=7 W→air=284 L→air=14 — every L→W
  roll in the window happened at pass 0;
- ALL accepted moves go into air: water 1,359 down / 115 sideways, lava
  40 down / 11 sideways (0 into lava|water: the pools drain at the outside
  edges — they don't mix);
- the sensitivity replay (lava's side test admitting water) gives 12 lateral
  + 65 downward L→W exchanges and STILL settles at 110 — settling time alone
  can't identify the rule.

**So the probe identifies the scalar subset — the gates, the stratification,
the settling — NOT the interface rule.** The live guest experiment
(steam-grid-re.md: attempts, early-outs, rolls, flags, actual identity swaps
per eligible directed opportunity, matched ticks, interface flux) stays open
as the promotion prerequisite, not to declining it.

### 2. Controls and gates (review 3 §2)

- **The equal-density fixture.** The built-in duplicate picks entries 0/1 —
  both fire→air on this dump, so it doesn't exercise equal densities. A
  third control substitutes a pass-0 entry whose mover and displaced cells
  share a density (fire/fire here) for entry 0. All three fail as required;
  **rc=0** (zeroed count, duplicated entry, equal-density entry — all
  "failed as required"; sparse==dense EXACT 180,357; rec log + per-pass
  kernel==replay EXACT at ALL passes).
- **Bit 4 hardened.** A skipped (-3) or allocation-failed (-2) control no
  longer escapes the rc: a control holds ONLY by running and failing.
- **Pre-mutation completeness.** The dense record is scanned INDEPENDENTLY
  before mutation — every nonzero dense record must be accounted by the
  supplied list (the old `entriesSeen = deduped + emitted` closed 0 = 0 + 0
  on an empty one; covFails=0 across every run). The full source index is
  checked BEFORE narrowing/indexing `rec[i]`: direction 1-4, row boundaries,
  then the record. Null movers reject EXPLICITLY (reason 12 — the zero-key
  memo can return stale values; nullFails=0). The scan's cost was recorded
  as 7-12 ms/run (8-byte all-zero-word skip; ~33 GB/s) — *(corrected:
  review 4 §3 — no isolated scan timer or matched gates-off arm
  establishes it; it is an arithmetic estimate, marked UNESTABLISHED. The
  scan stays.)*
- **Mutations counted BEFORE verification.** The replay swap + `applied++`
  now follow the WRITES; `verified++` follows the post-store gate — a failed
  postcheck's write is in the committed count AND the saved prefix prediction
  (it was in neither). Preflight all first touches: the preflight walk
  materialises every event read-only before phase B; the immediate
  slot/coordinate checks at apply time remain the sequential proof. Pointer
  readback and dirty misses stay diagnostics, not hard gates.
- **Census binding, honestly.** An id with NO registered vtable PASSES — now
  counted (`unbound`, not silent): 50,571,126 of 123M bench events (rep 1;
  reps 2/3: 53,751,915 / 49,444,312 — ids that appear between the first-wins
  censuses, the world's honest growth); 280,897 in the trace-save proof
  (final7). Missing binding allocations count separately (`bindSkip=0`). And
  the binding is CLASS-level: census-run1.txt has water, oil and radioactive
  liquid all `0100bb90 0` (one CLiquidCell vtable, three materials) —
  material identity comes from the material pointers (matRun/matM), not from
  the binding; the XML names are not a positive layout/material allowlist.
- **The controlled idle pair: predSwaps is now TESTED.** The comparison must
  happen on the VERY NEXT quiescent swap (`S.swaps == predSwaps + 1`); an
  intermediate skip drops it (`predDrops=6` in bench rep 1 — the test catches
  non-adjacent pairs). What the pins still don't give: an INDEPENDENTLY
  witnessed no-update interval (no guest update token exists), chunk
  generations beyond the extent/count, and a failing status on an unexpected
  delta outside strict mode. `launcher.log:12561`'s `runs=0 swaps=2983` under
  strict: the check scene runs no writeback at all — the strict gate there is
  vacuous. **Owed, with the reason**: the swap hook has no update token
  (review 3 §5: "a disposable save limits persistence; it doesn't give the
  swap hook a real update token"); normal play (guestMoved) is the separate
  control and stays counted.

### 3. Attribution: the coordinates, the frozen inventory, the brackets (review 3 §1)

**The coordinate reading, corrected.** +540/+544 are INDICES; +548/+54c are
the same values shifted by CL (×64) — an origin pair in two units, NOT a rect
(the old test read (c,d) as widths: `region=(8,7,512,448)` became [8,520)×
[7,455); Steam `007295d5–00729603` stores the first pair, shifts the same
values by CL, stores the second). The runtime now checks the relation per
receiver: **64 ok, 0 bad** (all 256 logged rows satisfy (c,d)=64×(a,b), as
review 3 found). The bounds rect (+550..55c, inclusive, signed pixels) is
re-read LIVE per event — the inventory's frozen fields are kept for contrast
only.

**The recomputation.** Trace-save (final7): bounds are degenerate there
(final5's inventory: 63/64 all zero) — owned=0, ownerless=100%, unchanged
conclusion, grid-match operative. Jungle (bench 063842, rep 1):
**owned=337, multi=426, ownerless=123,040,408** (frozen-bounds contrast:
310). The live bounds rects DO contain committed destinations — owned+multi
together are 0.0006% of events. *(Corrected — review 4 §1, Outcome 8 §1:
ALL 337+426 hits are by run 600 (jungle_1's #600 milestone already shows
them; neither count rises over the remaining 90,458,652 events). That is
destination overlap with a capped sample — it does NOT establish "the commit
happens between active windows", nor that the unique hit was the receiver
used. The region rule has a little data, not none; it still doesn't identify
which job advanced a mover across a seam.)* **Grid equality stays the
operative ownership test — it proves shared storage, precisely why a wrong
receiver can pass every slot test.**

**The frozen-inventory reconciliation — which is true.** `S.twLogged` takes
the inventory ONCE; the kept≤64 cap means "449 vtable hits, 64 with our grid"
establishes AT LEAST 64 (kept counts successful insertions); first-match
still wins commit selection; the full-memory scan is retired from commit
selection only on reopen, not tuned. *(Corrected — review 4 §1: "the scan
stays a diagnostic" (QUEUE:221) isn't — `if (!chosen)` still selects at
gsimrt.m:749-752, and final7:1540 logs "wb memscan: receiver 2b18f610
[COMMIT]". The scan IS the commit authority today; grid equality proves
shared storage only. Retire it before any more write trials — see the owed
list.)* What IS revalidated per run: the chosen
receiver's vtable and its grid (`+0x45c` → `[grid+8] == table`, every run).
What was frozen and is now live: the attribution's bounds fields. Outcome 5/6
said "revalidated per run" — true of the chosen receiver only.

**What real ownership proof looks like (reopening tranche).** Capture the
actual `this` at `0072a150` (FullUpdate) and the world argument at
`0070cc00`, keyed by tick, job and source, through submission/join and reuse;
reject an unassigned batch. Not another scan cap.

**The brackets, restated as what they prove (local state, not delivery).**

- **Dirty**: "3108 landed, 0 missed" means the chosen +480..48c CONTAINS the
  destination bbox after each nonempty commit — it could already contain it
  (the guest's own merges widen the rect; rep 1: 1,822/1,822 landed, not
  1,822 of 1,825). Containment after the write; not delivery.
- **Fold**: the observation says `not` when a nonempty rect DOESN'T contain
  the previous bbox — Outcome 6 reversed that implication. Jungle totals:
  60 covers / 5,409 not (SLICE C's window, 053841); final5: 3,109 empty
  observations. *(Slice E adds D's: rep 1 shows fold covers=27 of 1,771 and
  accMoved=6 — 063842/jungle_1's finish line.)* Empty is also
  consistent with NEVER folded. Nothing samples `0072a73d–cf` folding these
  edits or `007284a4–cb` reading them; present comes after that path. The
  claim "the effect reaches the consumer" was consistent, not proven.
- **ACC**: accMoved=0 means EQUAL ENDPOINTS, not "nothing touches" — reads
  are invisible; reset and reuse can be too. accdbg2.log shows 0→0, 14→14,
  49→49 at the three printed brackets (the change happened inside an earlier
  commit's window). Jungle rep 1:2126 does show count +42 inside a commit
  (SLICE C's window) —
  real, but its attribution (the rem-gated merge vs the setter's optional
  `+3c` callback) is NOT isolated. Nothing proves a consumer saw either group
  before `0047da20(this+8)` cleared it. Reopening traces a known nonzero
  contribution through the actual read and reset, including the first
  dependent `00863fd0` calls at `0072a5f1/0072a6ab`.

### 4. Pricing: the corrected numbers (review 3 §3)

**Review 2's window (053638/053841), corrected.** work 13.55 → 57.80 ms,
median of rep p95s 18.27 → 69.63, fps 70.77 → 17.64. Holding +44.25 fixed
needs **326.6%** displacement; even deleting the entire baseline leaves
**30.70 ms** to cut (69.4% of the increment). The increment grew 5.80 ms and
the enabled frame grew 4.07 ms vs review 2's window — neither isolates
telemetry cost. The mix: the published 19,461 liquid / 840,849 fire adds up,
but 16,137 liquid events are the three run-1 samples before the jungle
window; the nine later milestones give **3,324/844,173 = 0.394%** liquid —
and neither mix is time-weighted guest work. Review 2's 94.5% meant fire
MOVERS — 170,404 of 180,357 (replayed mover densities), of which 46,747 are
fire/fire (density-neutral) — not "46,747 of 180,357". No sampled lava is
not an exhaustive opportunity census. The floor (per-row medians, 053841):
verify 2.06 (1.94–2.29) / pred 4.61 (2.78–7.40) / apply 5.82 (3.67–8.16) /
post 4.11 (3.90–4.25) / gpu 11.66 (11.47–13.85); the per-row sum EXCLUDING
apply has median **23.25 ms**, not 10–15; dropping all pred and apply still
leaves **18.05 ms**. These are samples, not a replacement lower bound — they
omit projection, entry hash, transfers/readout and changed guest work.
**"Only apply scales," "at most 6.5 ms" and "44× less mover work" are
retracted**: removing fire also changes proposals and wake — filtering the
old log isn't a liquid-only run.

**Slice D's window (063641/063842), with the new gates installed.**

| metric | base | gpu+wb |
|---|---|---|
| fps | 71.97 (69.70-72.10) | 15.28 (14.66-15.44) |
| work_ms | 13.79 (13.25-14.40) | 66.86 (66.46-69.87) |
| cpu_ms | 11.54 (11.19-12.11) | 51.72 (51.46-54.89) |
| rep p95 medians | 18.31 | 78.85 |

The increment: **+53.07 ms** (displacement 384.8%; deleting the baseline
leaves 39.28 ms = 74.0% to cut). The growth over review 2's window (+8.82 ms)
is cross-window — no isolated scan timer or matched gates-off arm isolates
the gates' own cost (review 4 §3; the 7-12 ms scan estimate is unestablished,
§2 above). The new floor (10 milestone rows): verify 2.19 (2.05–5.65) /
pred 12.03 (10.58–21.82, dense scan included) / apply 4.08 (1.27–6.80) /
post 4.13 (4.02–5.05) / gpu 11.58 (11.45–71.72); the per-row sums excl-apply
(verify+pred+post+gpu) have medians **30.525 ms (all 10) / 29.01 ms (excluding
the three run-1 rows)**; verify+post+gpu: 17.965 / 17.78 (the 18.45 figure
Slice D reported was below every observed sum — a median-of-components,
corrected by review 4 §3 and Outcome 8 §3). Fams with the MOVING
material counted (the fix — the old labels read the original S.field[i]):
later-milestone samples give **liquid=1,994 of 476,288 (liquid+fire movers)
= 0.419%** — 474,294 is the FIRE count, not the denominator;
dens1.5=0, dens1.0=1,994 (every liquid mover is a density-1.0 material);
run #1 is 100% liquid (the early world before fire shows) — the run-1
distortion, measured.

**The verdict stands, restated: keep the writeback experimental (opt-in).**
The full-box stop is measured; the replacement hypothesis is unpriced; item
5(a-c) is deferred. Writes stay research-only; the owner decision is taken.

### 5. Fidelity: the gate, executed (review 3 §4)

The scalar fix is confirmed right (null proxy, wrapping 214013/2531011, high
15 bits, ge75 reject-below-75, roll before density). The omissions were
documented-not-executed — now **executed**: `runCanMoveTests` runs the full
Steam gate (0070b200-b2c2, re-read) on a model with per-cell members: null
target accepted without a roll; gas (+60) accepted without a roll; fire
(class 4) accepted without a roll; the +58 requirement; the both-+160 veto;
the %101<75 gate across 200 LCG values; the lighter mover never accepted
even on a gate pass. Eight tests, all pass; a failure exits 1 before any
drift comparison is quoted. *(Corrected — review 4 §4, Outcome 8 §4: "8/8"
overstated coverage — at seed 123456789 the first two consumed rolls mod
101 are 28 and 7, so the +58 and veto cases rejected BEFORE their branches;
deleting both flag checks still passed. Slice E resets each case to a known
passing roll and checks the exact next state — 13 tests, each proven to
reach its branch by mutation.)* The scene-driven RefCA keeps density-only
cells (the early-outs stay dormant there — the PPM carries no gas/flag/veto
members); `.lt75` stays the sensitivity reading only. SteamGateModel is a
SEPARATE model — not the RefCA scene, not a guest differential test.

**The old drift comparisons, rerun for the corrected model**
(`build/gpu-sim/fidelity-sliced.log`, artifacts in
`build/gpu-sim-fidelity/`): *(scene attribution corrected — review 4 §E,
Outcome 8 §4: the 54/35 floor and the 87-88 f600 medians belong to
COLUMNS, whose ge75 f600 medians are 88/88 (range 87-88). BASIN ge75 line
medians are 13/22 (f1), 62/65 (f60), 84/87 (f600) — 1×/4× passes at each
frame — and basin's own f600 seed-pair distance is 29 (lt75 33). Both
scenes exceed their seed-pair comparison; one seed pair is NOT a general
noise bound.)* Consistent with the tool's own validation note: rule and
time-scale differences may contribute; the numbers are on the gate's scale,
reported not gated. The world+4 sites are real, including `0070f9f1` and
`00709fe8`; a single model stream doesn't trace per-receiver consumption
after suppression (owed with the live experiment).

### 6. Outcome 6's numbers, superseded

| Outcome 6 said | review 3 / Slice D says |
|---|---|
| "fold empty=3109/3110 — consumed and reset before our next observation (the driver's read)" | empty is also consistent with never folded; nothing samples the fold (`0072a73d–cf`) or the read (`007284a4–cb`) (§3 above) |
| "accMoved=0 — nothing touches the accumulator groups between commits" | equal endpoints; reads invisible; the +42 in-commit delta's attribution not isolated (§3 above) |
| "dirty landed=3108/3108 — the extent lands on the owner's rect every time" | containment AFTER the commit; it could already contain it; diagnostic, not delivery (§3 above) |
| "owned=0, ownerless=100% — the region rule has no data" | the test was wrong (point pair, not rect; frozen fields); live re-read: owned=337/multi=426 of 123M (jungle) — thin data; grid-match stays operative (§3 above) |
| "driftGeo=805 rejected by the gas-only rule" | only 7 (L→W) distinguish the rules; 805 included equal/heavier targets both rules reject (§1 above) |
| "swaps per lava\|water opportunity-pass: 0.0265" | retracted — all swaps / lw denominator; sleeping pairs contributed; the corrected attribution gives 0 L→W accepted swaps (§1 above) |
| "2.26% liquid (jungle fams)" | run-1 samples dominated; 0.394% later milestones (053841), 0.419% with moving-material labels (063842) (§4 above) |
| "only apply scales / at most 6.5 ms / 44× less mover work" | retracted; excl-apply sums 23.25 (053841) / 29.01 excl-run-1 (063842), both sum-based; fire removal changes proposals and wake (§4 above) |
| "verify+pred+post+GPU ≈ 10–15 ms" | the per-row sums: 23.25 (C, excl-run-1) / 30.525 all / 29.01 excl-run-1 (D); verify+post+gpu 17.965/17.78 (D) (§4 above, Outcome 8 §3) |
| "reproject EXACT 0/2,621,440" | final5's run-1 line is 0/1,835,008 (seven chunks, four moves, same initial and final hash); 0/2,621,440 is jungle rep 1 — compare like masks |
| "the five overwritten PASS lines retired" | kept retired; predSwaps now tested (predDrops=6 catches non-adjacent pairs); the controlled idle pair is OWED (§2 above) |

### 7. What Slice D does NOT claim (the owed list)

- **Real job ownership**: capture the actual `this` at `0072a150` and the
  world argument at `0070cc00`, keyed by tick/job/source, through
  submission/join and reuse; reject unassigned batches; retire the
  full-memory scan from commit selection. (The scan, the 64 cap and
  first-match stay until then.)
- **Consumer delivery**: trace a known nonzero ACC contribution through the
  actual read and reset, including the first dependent `00863fd0` calls at
  `0072a5f1/0072a6ab`; sample the fold (`0072a73d–cf`) and the driver's read
  (`007284a4–cb`).
- **The controlled idle pair**: an independently witnessed no-update
  interval — stable generations, nonzero coverage, failing status on an
  unexpected delta. The swap hook has no update token yet.
- **The live guest experiment**: directed opportunities, attempts,
  early-outs, rolls, flags, actual identity swaps, matched ticks, interface
  flux — the promotion prerequisite.
- **Exactly-once Replace + in-world f600 coverage**: the play-test shape
  (review 3 §5) — one commit on the next real tick, zero commits without
  updates through pause/inventory, resume once, stream out/back, save/reload,
  quit; guest-relative tolerances; a direct heavy/jungle win without tail
  regression. Reserved for the reopening.
- **The gas row** (corrected, unexercised — zero gas movers in every window);
  **guest RNG parity** (semantics validated, not the RNG); the displacement
  growth's telemetry share (cross-window, not isolated).

### 8. Numbers and repro

```sh
# CLI proofs (all rc=0)
build/native/gsim checkdump build/gpu-sim/live-scene.bin   # 3 controls fail as required
build/native/gsim probe 128 128 2                          # the regression config
build/native/gsim probe 128 128 1200                       # the fixture (Astra's replay)
build/native/gsim 512 512 60                               # EXACT, 102220 events
build/native/gsim dump 512 512 60 out.ppm cascade          # EXACT, 43454 events

# gates
swift tools/noitaforge.swift gsim          # 19/19
swift tools/noitaforge.swift gsim --bl    # 24/24
NOITAFORGE_SIM=off swift tools/check.swift 12345
NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on NOITAFORGE_SIM_STRICTWB=1 \
    swift tools/check.swift 12345

# fidelity (the gate tests run first; a failure exits 1)
build/native/gsim-fidelity --no-build

# the proof run + the owner-contract bench (two arms)
NOITAFORGE_GAME_DIR=<depot_881101> NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on \
NOITAFORGE_SIM_STRICTWB=1 NOITAFORGE_ROOT=$PWD \
NOITAFORGE_SAVE=$PWD/build/gpu-sim/trace-save/Nolla_Games_Noita \
NOITAFORGE_CLICKS=115:quit build/noitaforge -no_logo_splashes -gamemode 0
UNCAPPED=1 NOITAFORGE_FPS=1 TIMEOUT=600 swift tools/noitaforge.swift batch jungle 3
UNCAPPED=1 NOITAFORGE_FPS=1 NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on \
TIMEOUT=600 swift tools/noitaforge.swift batch jungle 3
```

Evidence: `build/gpu-sim/{inframe-live-wb-final7.log, probe-interface.txt,
checkdump-final.txt, fidelity-sliced.log, census-run*.txt}`,
`build/benchbatch/20261218-{063641,063842}/`,
`build/gpu-sim-fidelity/`.

## Outcome 8: Slice E — the last correctness tranche; the track closes for ratification

Basis: [review 4](REVIEW-Astra-4-2026-12-18.md) — ON TRACK WITH CORRECTIONS,
closing the track: **"Ratify KEEP LIFTED now. Close the track with writeback
parked... Nothing between here and ratification. The owner has a decision to
record, not a test to run. An ask timing out isn't assent."** Slice E is pure
correctness: no new measurements, no new benches, no strategy. Every
review-4 finding gets a disposition below — **FIXED** (code or control),
**CORRECTED-ON-PAPER** (the record), or **OWED-WITH-REASON** (a gate for
reopening/promotion, not for the default). The corrections are folded into
Outcome 7's text at the cited lines (pointers, not deletions); Outcome 6's
heading and status blocks carry the supersede pointers review 4 §5 directs.

### 0. The decision

Unchanged: **KEEP the lifted default, park the live writes.** Review 4 adds
the closure — nothing stands between here and the owner's ratification, and
an ask timing out isn't assent. The reopening trigger's FIRST NUMBER
(review 4 §5): **removable liquid-job time on the same restored tick** — it
bounds the entire bridge budget. Outcome 7 §0's reopen criteria are
sufficient; no new ones.

### 1. Ownership — the coordinate correction holds; the inference doesn't (review 4 §1)

- **256/256 shifted origins hold** across final7 and the three 063842
  inventories ((c,d)=64×(a,b) for every logged receiver).
- **FIXED — the degenerate rects.** The containment test counted (0,0,0,0)
  as owning pixel (0,0); 63/64 final7 rows start all-zero, and the guest's
  chunk sampling loop skips equal endpoints (`00726b94–b6`). The live bounds
  now skip the all-zero rect — no active membership is inferred from a
  successful range comparison.
- **FIXED — the per-run revalidation.** The attribution loop re-read bounds
  at FROZEN addresses without checking the receivers' lifetime, grid,
  assignment or generation. Every run now revalidates the WHOLE inventory
  (the vtable word, the getgrid slot behind it, the grid at `+0x45c` must
  still head the projected table); stale receivers are skipped by
  attribution and counted (`attrStale`). Final8: `attrStale=0` — no stale
  receivers in the trace-save world.
- **CORRECTED-ON-PAPER — the hits' timing.** All 337 single + 426 multiple
  hits are by run 600 (063842/jungle_1's #600 milestone); neither count
  rises over the remaining 90,458,652 events (finish: owned=337, multi=426,
  ownerless=123,040,408; reps 2/3 likewise reach their final counts by 600).
  That is destination overlap with a capped sample — it does NOT establish
  Outcome 7's "the commit happens between active windows", nor that the
  unique hit, when unique, was the receiver used.
- **CORRECTED-ON-PAPER — the scan's authority.** "The scan stays a
  diagnostic" (QUEUE:221) isn't: `if (!chosen)` still selects at
  gsimrt.m:749-752, and final7:1540 logs "wb memscan: receiver 2b18f610
  [COMMIT]". The scan IS the commit authority today — grid equality proves
  shared storage only, precisely why a wrong receiver can pass every slot
  test. Retire it before any more write trials. Real authority (owed, §6):
  the actual `this`/world at `0072a150`/`0070cc00`, keyed by tick, job and
  source, through submission/join and reuse; reject unassigned batches.
- **Brackets — corrected on paper, appropriately.** Dirty containment after
  the fact, fold non-containment/emptiness, equal ACC endpoints: the
  observations; none witnesses delivery. The 60/5,409 fold and the +42 ACC
  examples are **SLICE C's window**; D rep 1 has fold covers=27 of 1,771 and
  `accMoved=6`. The fold/read and nonzero-ACC-through-consumer-before-reset
  traces stay owed (§6).

### 2. Transaction — a counted write is still a write (review 4 §2)

- **FIXED — the blind control.** The built-in equal-density control replaced
  entry 0 (fire→air) with 44 (fire→fire): losing the unequal exchange
  changed density, so a density-only checker could pass the suite. Replaced
  with Astra's case — a DISJOINT, DENSITY-NEUTRAL pair: entry 44
  (2738940→2738939) omitted, entry 51 (2693886→2693887) duplicated. The
  generic first-valid-pair scan lands on exactly (44, 51) on this dump. All
  three controls fail as required; rc=0. Zeroing pass 0 now returns 6 (DIFF
  plus skipped controls); bit 4 is fixed for sparse dumps.
- **FIXED — the wide-key hole.** gsimrt.m narrowed the 40-bit source to
  `int` BEFORE the bounds check: sort and duplicate detection used 40 bits,
  lookup used 32. Astra's feed (pass-0 entry 58 changed to entry 76 +
  1<<32) survived the whole suite — rc=0, EXACT 180357/180357, all controls
  green — one dense source missing, the other duplicated after narrowing;
  the permutation survived. A completeness failure, not evidence about a
  live permutation. The shared validator (`gsim_ev_validate`) validates the
  WIDE key FIRST — source in range, direction 1-4, row boundaries held — in
  BOTH paths (the CLI checkdump and the runtime preflight). The feed now
  returns rc=2 (DIFF); the suite returns rc=0 on the clean dump.
- **FIXED — the failed prefix's accounting.** (a) The rejected batch's
  materialised prefix counts separately (`rejected`) — produced still starts
  after acceptance, so the input no longer vanishes from the record.
  (b) A post-store mid-fail INVALIDATES the prediction and captures the
  actual slot contents: the saved replay said M at aj while the live grid
  said otherwise (a callback moved it), and the prediction cannot represent
  callback/dirty/accumulator effects. A pre-store mid-fail keeps its
  prediction — no write happened past the prefix, so the replay IS the
  reality. (c) Removals accrue BEFORE the mid-fail return (they were lost
  after it). (d) The bbox + attribution count VERIFIED events only — a
  failed event's destination never committed (the old code counted a failed
  pre-store event's destination).
- **OWED-WITH-REASON — the path itself.** `midFails=0` in every proof run:
  the partial-failure path is never exercised by the live worlds, and the
  zero-midFails runs don't exercise it (review 4 §2). First-touch
  coordinates remain checked in phase B — the coordinate expectation depends
  on earlier events' setters, so it cannot be preflighted read-only. The
  two failure shapes (right slots wrong coordinates; callback changed aj to
  non-M) are caught, but a failing strict trial with real coverage is owed
  (§6, fail-closed replay).
- **Visibility, restated (corrected on paper).** `unbound=50,571,126`
  counts mover AND displaced lookups (gsimrt.m:1177-1222), not distinct
  events or IDs; a missing vtable binding still faces the zero-initialized
  flag check; missing `idFlag` alone skips without `bindSkip`; first-wins
  isn't a positive build/material allowlist; the moving object's CA label
  follows it correctly (:825-830,1384) but is an XML-DERIVED mapping, not a
  read of its physical density. `predDrops=6/7/7` confirms the adjacency
  test. `strictFail=2584` — strict counts and CONTINUES (:1837-1849), it
  never holds a batch. `build/check/launcher.log:12559` is `runs=0
  swaps=2981` (not 2,983). Neither supplies a controlled no-update
  comparison — the idle pair stays owed (§6).

### 3. Pricing — keep the stop, correct the sum (review 4 §3)

The stop holds: work **13.79 → 66.86 ms**, median of rep p95s **18.31 →
78.85**, fps **71.97 → 15.28**; holding +53.07 fixed requires **384.8%**
displacement; even removing the whole baseline leaves **39.28 ms** to cut.

- **CORRECTED — the timing sum.** "18.45 ms excluding apply" was below
  every observed sum — a median-of-components, not a sum-of-medians taken
  correctly (rep 1 #600 alone: 2.10 + 10.58 + 4.13 + 11.55 = 28.36). The
  per-row sums, then medians (063842, the 10 milestone rows):

  | Per-row sums, then median (ms) | All 10 | Exclude three run-1 rows |
  |---|---:|---:|
  | verify + pred + post + gpu | 30.525 | **29.01** |
  | verify + post + gpu | 17.965 | 17.78 |

  The seven later sums span **28.36–31.64** including pred. Compare 29.01
  with **C's 23.25** on the same sampling convention (per-row sums, median
  over the non-run-1 rows; 053841: 23.88 all / 23.25 excl-run-1). These are
  samples, not replacement floors — they omit projection, entry hash,
  transfers/readout and changed guest work. (Outcome 7 §4 and both supersede
  table rows carry the correction; EXECUTION-MODEL/QUEUE were folded by the
  coordinator.)
- **CORRECTED — the denominator.** 474,294 is the FIRE count, not the
  denominator: later D samples are **1,994 / 476,288 = 0.419%** liquid.
- **CORRECTED-ON-PAPER — the +8.82 increment change.** Cross-window: no
  isolated scan timer or matched gates-off arm establishes the 7-12 ms scan
  cost — the figure is an arithmetic estimate (~33 GB/s word scan), marked
  UNESTABLISHED. The growth over C is cross-window, not attributed.
- **CORRECTED-ON-PAPER — the 94.5% parenthesis.** Review 2's 94.5% meant
  fire MOVERS: **170,404 of 180,357** (replayed mover densities — the
  initial-field count gives 88,380, because movers move), of which **46,747
  are fire/fire** (density-neutral). Not "46,747 of 180,357".
- No avoided guest time was measured. Suppress-only, matched no-store,
  active rectangles plus halos at actual cadence, and heavy/jungle/flood
  remain deferred (items 5(a-c); Outcome 7 §0's reopen criteria suffice).

### 4. Fidelity — the fixture reproduced; the tests reach their branches (review 4 §4)

- **The probe, reproduced.** rc=0 on `gsim probe 128 128` with 2, 3 and
  1,200 passes; per-pass direction bytes EXACT, final wake EXACT, final grid
  EXACT; last move 110; all 1,525 moves into air; 7 L→W rolls (all at p0)
  discriminate the two side tests. Agreement about this CA — it doesn't
  select a guest rule. **FIXED — the "shimmering forever" comment** (both
  sites, gsim.m's header and the drift branch): the sensitivity replay
  admitting water to lava's side test settles at the same pass, so the
  settling is not attributed to the gas-only rule. The rule stands on its
  own; the comment no longer claims the causal role.
- **FIXED — the mixed-axis rates.** DROPPED: 0.4401 = (1359 down + 115
  side)/3349 horizontal; lava's 0.2589 = (40+11)/197 — both-axis numerators
  over horizontal-only denominators. PRESERVED: the raw matrices plus the
  candidate/roll/executed stratification, which reproduces Astra's
  independent tally EXACTLY (probe-interface.txt:34):

  | Directed side | Candidate sides | Roll selected | Executed sideways |
  |---|---:|---:|---:|
  | W→air | 1,659 | 284 | 115 |
  | L→air | 121 | 14 | 11 |
  | L→W | 48 | 7 | 0 |

  Candidates = each in-range side of an awake mover that reached the drift
  branch, BEFORE the random choice. Falls stay separate (water 1,359/1,359;
  lava 40/54 — the gate totals). `earlyOut` renamed: it counts air/stone
  cells (13,312 at p0), NOT Steam eligibility early-outs.
- **FIXED — the Swift tests.** "8/8" overstated coverage: at seed 123456789
  the first two consumed rolls mod 101 are 28 and 7; `canMove(3)` and
  `(4)` rejected BEFORE +58 or both-+160; deleting both flag checks still
  printed all eight labels with zero failures; the old lines 585/587
  asserted the same `gateOK` twice. The suite now resets each case to a
  known PASSING roll (state 563814604 draws 84 next), flips ONE input at a
  time, includes EQUALITY, and checks the EXACT next state (the roll is
  consumed exactly once on the gate path, never on an early-out). **13
  tests, all pass.** PROOF the branches are reached (mutation): delete the
  +58 check and test 4 fails; delete the both-veto check and test 5 fails;
  make the density test `>=` and the equality test fails. SteamGateModel is
  a SEPARATE model — not the RefCA scene, not a guest differential test
  (the header says so); the Boolean simplification of Steam's two +58 calls
  (`0070b262`, `0070b28f`) matches the scalar reading. The exit-on-failure
  hook is real (exit 1 before any drift comparison).
- **CORRECTED-ON-PAPER — the drift scene.** The quoted 54/35 belongs to
  COLUMNS (fidelity-sliced.log:139-155), whose ge75 f600 medians are
  **88/88** (range 87-88). BASIN ge75 line medians are **13/22 (f1),
  62/65 (f60), 84/87 (f600)** — 1×/4× passes at each frame — and basin's
  own f600 seed-pair distance is **29** (lt75 33). Both scenes exceed their
  seed-pair comparison; ONE seed pair is NOT a general noise bound. The
  rerun (fidelity-sliced.log, Slice E) reproduces the cited numbers.

### 5. Record pointers (review 4 §5)

- Supersede pointers added AT Outcome 6's heading and in the old status
  blocks (§2 transaction, §4 strict idle, §5 probe, §6 pricing, §11
  does-not-claim). Outcome 7's own text carries the corrections inline
  (the timing sum, the drift scene, the ownership inference, the scan's
  authority, the brackets' window labels, the 94.5% parenthesis).
- **The displacement row, recorded once** (it was missing):

  | Window | Bench records | Displacement to hold the increment |
  |---|---|---|
  | B (Slice B) | — | **252%** (15.28 → 53.73) |
  | C (review 2's window) | 053638/053841 | **326.6%** |
  | D (Slice D) | 063641/063842 | **384.8%** |

  252% is kept ONLY for B; 053638/053841 is C. 97.7/2.3 retired as
  representative (kept as historical sample counts).
- Marked superseded: **"Transaction clears"** (a counted write is still a
  write — the bar required fail-closed replay, §6), **"zero lava
  opportunities"** (a census-window fact, not a world fact — and the
  pricing built on it retracted), **"mixes via vertical exchange"** (all
  1,525 moves go into air; L→W accepted swaps = 0), **causal settling**
  (the sensitivity replay settles too), **"no batch closes"** (the
  full-box stop is measured; the replacement hypothesis is UNPRICED),
  **P6.8 as the Replace gate** (a separate question; the reopen trigger's
  first number is removable liquid-job time), and **items 5-6's old "live"
  probe + pre-call write test** (the live guest experiment is owed; the
  write-enabled play-test defers until ownership and fail-closed replay are
  proven).

### 6. The owed list (gates reopening/promotion, NOT the default)

Outcome 7 §7's debts stand, with review 4's additions:

- **Fail-closed replay** (explicit, review 4 §5): wide-key validation
  (DONE — `gsim_ev_validate`), first-touch coordinates (phase B only — the
  expectation depends on earlier setters), binding (unbound counts lookups,
  not distinct ids), the callback/removal policy (the post-store gate
  catches divergence; the prediction cannot represent it), the
  partial-failure stop (midFails=0 — never exercised live), and A FAILING
  STRICT TRIAL WITH REAL COVERAGE.
- **The control and denominator gaps**: the disjoint density-neutral
  control (DONE), the candidate/roll/executed stratification (DONE), and
  the live-world denominators the probe cannot supply.
- **Real job ownership**: the actual `this`/world at `0072a150`/`0070cc00`,
  keyed by tick/job/source, through submission/join and reuse; reject
  unassigned batches; retire the scan's commit authority (it still selects).
- **Consumer delivery**: a known nonzero ACC contribution traced through the
  actual read and reset; the fold/read sites sampled.
- **The controlled idle pair**: an independently witnessed no-update
  interval — the swap hook has no update token.
- **The live guest experiment**: directed opportunities, rolls, identity
  swaps, stream consumption and matched-tick flux — the promotion
  prerequisite.
- **Exactly-once Replace + in-world f600 coverage**; **the gas row**
  (unexercised); **guest RNG parity** (semantics validated, not the RNG).

### 7. Gates (Slice E, final binaries)

- `build/engine build` clean; checkdump rc=0 — the disjoint density-neutral
  control (44, 51) fails as required, all three controls fail, sparse==dense
  EXACT 180,357; the wide-key feed returns rc=2 (the hole closed).
- Harness 19/19 + 24/24 `--bl`; `check.swift 12345` off and gpu+wb+strict
  rc=0.
- Probe rc=0 on 128×128×{2, 3, 1200}; 512² EXACT (102,220 events); cascade
  EXACT (43,454).
- Fidelity: 13 gate tests pass; the three mutations each fail exactly their
  own test (the branches are reached); full rerun rc=0, drift quoted.
- Proof run final8 (trace-save, STRICTWB=1): runs=1866,
  produced=committed=verified=2,065,098, every reject counter zero,
  `attrStale=0`, `strictFail=1863` (counts and continues — active play).
- No new benches (the pricing data is 063641/063842's).

### 8. Numbers and repro

```sh
# CLI proofs (all rc=0)
build/native/gsim checkdump build/gpu-sim/live-scene.bin   # 3 controls fail as required
build/native/gsim probe 128 128 2                          # the regression config
build/native/gsim probe 128 128 1200                       # the fixture (Astra's replay)
build/native/gsim 512 512 60                               # EXACT, 102220 events
build/native/gsim dump 512 512 60 out.ppm cascade          # EXACT, 43454 events

# gates
swift tools/noitaforge.swift gsim          # 19/19
swift tools/noitaforge.swift gsim --bl    # 24/24
NOITAFORGE_SIM=off swift tools/check.swift 12345
NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on NOITAFORGE_SIM_STRICTWB=1 \
    swift tools/check.swift 12345

# fidelity (the 13 gate tests run first; a failure exits 1)
build/native/gsim-fidelity --no-build

# the proof run (final8)
NOITAFORGE_GAME_DIR=<depot_881101> NOITAFORGE_SIM=gpu NOITAFORGE_SIM_WRITEBACK=on \
NOITAFORGE_SIM_STRICTWB=1 NOITAFORGE_ROOT=$PWD \
NOITAFORGE_SAVE=$PWD/build/gpu-sim/trace-save/Nolla_Games_Noita \
NOITAFORGE_CLICKS=115:quit build/noitaforge -no_logo_splashes -gamemode 0
```

Evidence: `build/gpu-sim/{inframe-live-wb-final8.log, probe-interface.txt,
checkdump-final.txt, fidelity-sliced.log}`, `build/benchbatch/
20261218-{063641,063842}/` (unchanged — no new benches).
