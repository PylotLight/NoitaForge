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
| CGasCell | `0070ab80` (`mov [ecx+20],eax; mov [ecx+24],edx`) | +20/+24 | true | — | `00709fc0` |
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
