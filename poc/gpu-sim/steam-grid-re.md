# Steam cell-grid integration recon

Scope: Steam `noita.exe` SHA-256
`808d2a0ab51ea0b46e9ad2aeb3327a4b0ce3feae04f32ba26326bf585b5779bd`.
These are guest virtual addresses, not host pointers. PROFILE's GOG addresses
must not be used for this build. Reproduce with `NOITAFORGE_GAME_DIR` set to
the Steam depot and `uv run tools/fninfo.py ADDRESS -d`.

| Steam address | Evidence and interpretation |
| --- | --- |
| `0089c0d0` | Checked grid slot lookup, called by `0070cc00`. `ecx` is the grid, stack arguments are x and y, `ret 8`. Returns the **address of a 32-bit cell-pointer slot**, not the cell. Missing chunk returns address `01223d20` after storing zero there. |
| `0089c070` | Unchecked slot lookup, same x/y indexing; caller must establish the chunk exists. |
| `0089c2d0` | Checked slot lookup used by liquid updates; missing chunk returns address `01224644`. Unlike `0089c0d0`, the shown code does not clear that sentinel. |
| `0070c6e0` | `CLiquidCell@grid` vtable slot 21; calls the three update bodies `0070b2d0`, `0070b7c0`, `0070bdc0`. |
| `0070b200` | Liquid movement eligibility; called repeatedly by all three update bodies. Tests null and virtual flags, consumes world RNG at `world+4`, and compares material densities from vtable byte offset `30` and material offset `15c`. |
| `0070cc00` | Liquid object move/swap, called by all three update bodies. Reads destination slot, writes mover there and displaced object to source, calls each object's virtual coordinate setter at byte offset `4c`, and calls world vtable byte offset `14` for dirty-region notification. If the displaced object's setter fails it clears the source slot and hands the object to world vtable `48`; the latter's ultimate effect is not identified. Additional per-world accumulators are updated after the swap. |
| `0070a5a0` | Gas movement eligibility, not the liquid predicate. Its caller `0070a670` is `CGasCell@grid` vtable slot 21. |

Indexing in the checked lookup: grid `+8` is a guest pointer to a
512-by-512 table of guest chunk pointers; chunk index is
`((((y >> 9) - 256) & 511) << 9) + (((x >> 9) - 256) & 511)`.
For a present chunk, dereference its first guest pointer to get the cell-slot
array; the slot index is `((y & 511) << 9) | (x & 511)`. Each slot is four
bytes. The 512-by-512 **chunk table** must not be confused with one
512-by-512 chunk's cell-slot array. All addresses are 32-bit guest addresses.

For liquid objects, x and y are at `cell+18` and `cell+1c` respectively;
gas's layout differs (`+20`, `+24`). A material is obtained via virtual byte
offset `30`, not a proven universal direct field. `0070b200` allows a
density-based liquid-to-liquid move after other virtual-flag and RNG checks;
gsim's sideways gas-only rule is therefore not equivalent. This is static
evidence, not a live lava/water test.

An identity-safe GPU path needs to emit a source-index permutation alongside
densities, with distinct indices even for equal densities. Density values alone
cannot reconstruct that permutation. Applying a final permutation also cannot
blindly replay `0070cc00`: cascades can be multi-cell cycles, its virtual setter
can fail, it has additional side effects, and concurrent guest jobs and chunk
boundaries need a proven synchronization point. None of those properties is
validated by the existing offline density round-trip.

## Read-only shadow-simulation constraints

`runtime/sdl2.c` presents at `SDL_GL_SwapWindow`, but that call by itself does
not expose a grid pointer or prove that all writers and chunk lifetime changes
are quiescent. A read-only host thread can still race with guest workers or
dereference a chunk as it is freed. A frame-boundary assertion therefore needs
an identified world/grid root and a verified barrier, not just the rendering
callback. Material access through guest virtual calls also needs a valid
guest `CPU`/stack context; invoking it speculatively outside the owning update
context is not established safe.

`rt_hook` is not a general interception point for these functions. For example,
`build/noita/gen/chunk015.c` at guest call site `0072a5eb` checks the vtable
target and calls `F_0070c6e0` or `F_0070a670` directly for the inline-cache
hits. `runtime/rt.c` explicitly warns that those paths bypass `rt_hook`;
ordinary direct lifted calls also bypass it. A capture mechanism must either
use a proven uncached outer call, instrument the lifter/call site, or obtain
the world root another way. Until then, `NOITAFORGE_SIM=gpu` cannot honestly
mean in-frame live-grid compute.

## Liquid move contract, Steam build

`0070cc00` is a `thiscall` on mover `M`: `ecx=M`, stack arguments
`(world, dst_x, dst_y)`, `ret 0xc`. Its observed `GridWorldThreaded` world
slot 3 target `007222b0` returns `world+45c` as the grid pointer. Disassembly
establishes this sequence, including ordering:

1. Read displaced pointer `D` from destination via `0089c0d0`; write `M` to
   that slot. Read `M`'s **current** source coordinates at `M+18/+1c`, and
   write `D` to the corresponding source slot.
2. If `D != 0`, call `D` vtable slot 19 (`+4c`) as
   `D.set_position(source_x, source_y)`. If its returned `al` is zero,
   look up the source again, set that slot to null, and call world slot 18
   (`+48`) with `D`. Thus the displaced object is removed **from the grid**
   precisely on a non-null displaced cell whose setter returns false. Whether
   slot 18 destroys, queues, or otherwise retains it is not established;
   don't label it a destructor. There is no such call for a null destination.
3. Call `M.set_position(dst_x, dst_y)` through slot 19. Its return value is
   ignored. The observed liquid setter `0070cd80` stores integer x/y at
   `+18/+1c`, and if `M+3c` is non-null calls its object's slot `+4c` with a
   pointer to a temporary float pair `(float(x), float(y))`; it returns true.
   The observed gas setter `0070ab80` stores x/y at `+20/+24` and returns
   true. Other cell types' setters and possible false returns remain unclassified.
4. Call mover slot 25 (`+64`), then call world slot 5 (`+14`) with
   `(M.current_x, M.current_y, !result_of_slot25)`. The observed liquid slot
   25, `0070b110`, returns material byte `+160` via material virtual slot 12
   (`+30`). Observed `GridWorldThreaded` slot 5 `0072b080` updates the
   inclusive min/max x/y rectangle at world `+480/+484/+488/+48c`; it ignores
   the third argument. This is a dirty-region notification, not proof of an
   immediate per-neighbour wake. Other world implementations may interpret the
   third argument differently.
5. If byte `M+21` is nonzero, decrement it once. If float `M+24` compares
   greater than the float constant at `01053780`,
   call slot 25 **again** and update one of two world accumulator groups.
   For nonzero result: increment `world+134`, add `M+24` to `world+130`,
   add `dst_x*(M+24)` to `world+128`, and add `dst_y*(M+24)` to `world+12c`.
   For zero: increment `world+14`, add `M+24` to `world+10`, add
   `dst_x*(M+24)` to `world+8`, and add `dst_y*(M+24)` to `world+c`.
   These are count/weight/weighted-position aggregates; their downstream
   consumer and gameplay effect have **not** been identified. Do not assume
   they are merely telemetry.

These statements describe the observed Steam code and profiled virtual
targets, not all possible polymorphic targets. In particular the source and
destination must be validated as present slots: `0089c0d0`'s missing-chunk
sentinel is shared mutable storage, not a writable cell slot.

### Cascades and scheduling

One `0070cc00` invocation moves one cell and optionally displaces one object;
it is not a whole-column cascade. Liquid update `0070bdc0` calls it at
`0070be60`, then may repeatedly test a new destination with `0070b200` and
call it at `0070bfbf`, looping back at `0070bfe4` while its remaining movement
value is positive. `0070b7c0` similarly calls at `0070bae4` and loops at
`0070bb01`. Each call completes its side effects before the next, and later
checks use the mover's updated coordinates and current grid. This establishes
sequential order **within that invocation**, not a global deterministic
ordering across chunk workers. No recursive cascade or cross-worker
re-entrancy guarantee is proven by this evidence; the GPU's simultaneous
column permutation is not demonstrated equivalent.

## Writeback synchronization and data contract

Writeback requires exclusive access to every touched cell, slot, chunk and
world-side accumulator, plus all neighbouring state read by virtual methods,
for the entire replay. At minimum, the relevant guest update jobs must have
finished and no new job, chunk unload, renderer or other mutator may access
those structures until replay completes. The documented checkerboard pass
barrier is a candidate, but its Steam call site, coverage and lifetime
guarantees have not been proven. Present is not a substitute for that proof.
Running after the guest update in addition to it double-simulates; replacing
the guest update requires a verified interception before the corresponding
work is submitted, and a safe commit before its consumers resume.

For an identity-safe experimental interface emit at least an unambiguous
source-cell index for each destination, initial slot pointers and coordinates,
material identity/density, and a validated mapping of the actual affected
chunks. The existing density-only result cannot tell two equal-density
objects apart. For faithful semantics a final permutation and a wake bitmap
are **insufficient**: the implementation needs an ordered per-move event log
with mover, source, destination and displaced identity, the guest world
context, and the original event ordering and RNG/eligibility decisions.
Actual setter return values determine the removed-from-grid set during replay;
it cannot be safely precomputed from density alone. Invoke the guest path or
reproduce every side effect, including dirty-region notification and
accumulators, with the correct CPU/stack context. Ensure the snapshot is still
valid before any mutation; on mismatch or inability to preserve semantics,
fall back **before** altering the world. A replay already partly committed
cannot safely fall back without rollback. Sequential cascades, keep-on-failed
relocation, and skipped accumulators are approximations, not a faithful
drop-in.

## Live lava/water rule-gap experiment (plan, not run)

At a verified barrier, identify adjacent horizontal lava/water pairs using
the real material identities and densities, record coordinates, object IDs,
material flags, cell state and world RNG state, and select pairs whose
neighbouring chunks remain resident. Include water/water and air/liquid
controls. Instrument the guest liquid eligibility calls and subsequent swap
calls for those pairs without changing their execution; record candidate
direction, both densities, virtual flag results, RNG roll, predicate result,
and actual source/destination object IDs. For matched initial snapshots,
run the GPU shadow path with the same pass count and record its proposed and
executed moves and final object-index mapping.

Report, over repeated seeded scenarios, (1) eligible lava-to-water attempts
and actual swaps per eligible interface opportunity, (2) the fraction for
which GPU proposes/executes a corresponding move, and (3) object-identity
and density-grid differences over time. Stratify by the guest RNG/flags so
absence of a move is not misattributed to the gas-only rule; if necessary,
construct a controlled interface with supporting solids so other motion is
excluded. Do not claim exact parity by feeding position-seeded GPU rolls into
an order-dependent guest RNG. Separately validate the instrumentation against
pre/post live cell slots and include counts and uncertainty across runs.
