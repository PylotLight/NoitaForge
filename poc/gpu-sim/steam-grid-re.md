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
| `0070cc00` | Liquid object move/swap, called by all three update bodies. Reads destination slot, writes mover there and displaced object to source, calls each object's virtual coordinate setter at byte offset `4c`, and calls world vtable byte offset `14` for wake. If the displaced object's setter fails it clears the source slot and calls world vtable `48`; thus a raw pointer permutation is not equivalent. Additional per-world accumulators are updated after the swap. |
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
