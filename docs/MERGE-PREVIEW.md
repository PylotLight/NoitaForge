# Merge preview: main, poc/system-improve, poc/metal

Dry-run results so the owner can merge with a map instead of surprises.
Produced 2026-12-12 in a scratch mirror clone under the approved temp dir;
no real worktree was touched (all trial merges ran in the scratch clone and
were aborted). Heads verified against origin at fetch time:

| Branch | Sha | Subject |
|---|---|---|
| `main` | `9e96ee1209a18a99a0a62ea6c85cd80aee023092` | docs: Record The Audio Bench And Defect Catalogue In The Queue |
| `poc/system-improve` | `148364125df0eccb270f2e15637557dbc34e178f` | docs: Record Adversarial Verification Findings |
| `poc/metal` | `41cc5334710bd7f08c04f254b0e67f6692a15afd` | docs: Record STGSPEC and GLECTX Live A/B Results |

Local and origin shas matched for all three at fetch time. Merge bases:
main x system-improve is `9e96ee1` (main itself), main x poc/metal and
system-improve x poc/metal both base at `595df680ca4a6231d727d5123be45d45d1d13d13`
(2026-12-10, "drop unused tags"). Method per pair: `git merge-tree
--write-tree --name-only`, then a real trial merge in the scratch clone to
capture the conflicted hunks.

## Pair 1: main x poc/system-improve: clean

`merge-tree` exits 0 with no conflicts. system-improve branched at the
current main tip and main has not moved since, so this is a fast-forward.
Nothing to resolve.

## Pair 2: main x poc/metal: 7 conflict files

`docs/DEVELOPMENT.md`, `docs/QUEUE.md`, `docs/TOOLING-INVENTORY.md`
(add/add), `engine/build.swift`, `runtime/rt.c`, `runtime/sdl2.c`,
`tools/setup_gui/SetupApp.swift`. Notable auto-merges: `runtime/heap.c` and
`runtime/msvcr120.c` take metal's side cleanly because main never touched
them after the base; `tools/check.sh` also auto-merges.

The interesting hunk in this pair is `runtime/rt.c`: metal's
unimplemented-import path calls its own `death_dump(c)`, while main (after
the base) replaced that mechanism with the crash reporter
(`rt_crash_hook` plus `runtime/crash.c`). Resolution: keep main's crash
reporter side, delete `death_dump` and its two call sites. `engine/build.swift`
needs the union of main's native-audio launcher files and metal's
`glmetal.m`/`gltrans.c` (see pair 3). `runtime/sdl2.c` is a manual union
(see pair 3). Docs are content unions except `TOOLING-INVENTORY.md`, which
both sides created; take main's file and fold in any metal-only sections.

## Pair 3: poc/system-improve x poc/metal: 10 conflict files

The seven above, plus `runtime/heap.c`, `runtime/msvcr120.c` and
`runtime/msvcr120_stdio.c`. Those three are exactly the duplicated perf
ports: both branches carry FASTTHUNK, HEAPCACHE, DCASTCACHE and buffered
fgetc, because the system-improve ports were taken from the bench-hardcoded
poc/metal commits and then hardened on main's newer base. The code is
functionally the same algorithms; the conflicts are textual plus the
hardening deltas. Per file, with system-improve as HEAD (the direction if
system-improve lands on main first, which is the order recommended below):

- `runtime/rt.c` (3 hunks):
  1. `THUNK_FNS` declaration comment. Cosmetic. Take system-improve's (it
     documents why counting stays exact).
  2. Unimplemented-import path: system-improve/main crash-reporter block vs
     metal's `death_dump(c)`. Take system-improve's. `death_dump` is defined
     once on metal and called at two sites; after taking this side, delete
     the definition and the remaining call site so no orphan remains.
  3. `guest_call` fast path: near-identical bodies. Metal additionally
     checks `!SURVEY` (its GL state survey globals, which auto-merge in
     since main never had them) and uses `__builtin_expect` on the bounds
     check where system-improve uses an acquire load of `NTHUNKS`. Take
     system-improve's body and add the single `!SURVEY` token to its
     condition if the GL survey is to be kept, preserving the acquire load.
- `runtime/heap.c` (3 hunks): system-improve's tcache is metal's algorithm
  plus three deltas: the O(1) `class_of` table (auto-merges, metal never
  touched `class_of`), the split `heap_alloc_cached`/`heap_free_cached`
  naming, and the CAS claim on the LIVE word in the cached free path
  (adversarial round). Take system-improve's heap.c wholesale for the
  conflicted regions; the only metal-only content in them is the inline
  `heap_alloc`/`heap_free` shape of the same cache logic, which the split
  naming supersedes. Verify no duplicate `heap_free` definition remains
  (metal defines it once inside its cache section, system-improve once as
  a wrapper; the merge must end with exactly the wrapper).
- `runtime/msvcr120.c` (1 hunk): comment text above the dynamic-cast cache
  only. The cache code itself is identical and auto-merges. Take
  system-improve's comment (it records the negative-caching and degrade
  semantics).
- `runtime/msvcr120_stdio.c` (7 hunks): system-improve's stdio is a superset
  of metal's: same 64 KiB buffered fgetc, plus the EBADF hardening (bad
  guest FILE returns errors instead of exiting) which metal's version
  lacks (its `file_idx` still exits). Take system-improve's side at every
  hunk. One deliberate non-change to preserve: system-improve's
  `file_ungetc` guards `ch != EOF` before the fast path.
- `engine/build.swift` (1 hunk at the LAUNCHER list): union. Main (and
  system-improve) added the native audio files (`fmod_native.c`,
  `fmodbank.c`, `fsb5.c`, `stb_vorbis.c`) after the shared base; metal
  added `glmetal.m` and `gltrans.c`. The merged list needs both sets.
  Everything else in build.swift auto-merges or conflicts only there.
- `runtime/sdl2.c` (4 hunks): the one hunk that needs actual reading at
  merge time rather than a side choice. Both sides extended scripted input
  independently after the base: main added scripted-input logging
  (`scripted_logged`, and the gate's launcher step greps for its
  "[input] guest polled press" line, so that logging must survive in some
  form) while metal added a `KEYS[]` name table. Recommended resolution:
  start from system-improve/main's `scripted_input` and logging, port any
  metal `KEYS` entries main lacks, then run the gate's input-delivery check
  (or sdltest) before trusting it.
- `docs/DEVELOPMENT.md` (1 hunk): metal-only live cloud validation
  paragraph at a spot where main added different text nearby. Take metal's
  paragraph (pure addition, no content loss).
- `docs/QUEUE.md` (6 hunks): both sides rewrote the Running section.
  Manual union: keep the Metal backend entry, the system-improvements
  entry, and metal's later status appends (STGSPEC/GLECTX verdicts). This
  file will need a human pass regardless of merge order.
- `docs/TOOLING-INVENTORY.md` (add/add, 3 hunks): both branches created
  this file on diverged bases. Take main's version as the base text and
  fold in metal-only rows if any.
- `tools/setup_gui/SetupApp.swift` (2 hunks): main's setup-window work vs
  metal's backend switch. Manual union; small and UI-local.

## Recommended order and post-merge checks

1. Merge `poc/system-improve` into main first. It is a clean fast-forward
   today, and it lands the tested ports, the discovery fix, the sanitizer
   gate and the bench runner with no conflict work.
2. Then merge `poc/metal`. Expected conflict surface is pair 3's ten files;
   the five code files resolve mostly by taking the system-improve side per
   the notes above (the ports were already reconciled there), with
   `sdl2.c` scripted input and the docs as the genuine manual unions.
   Metal-only files (`runtime/glmetal.m`, `runtime/gltrans.c`,
   `runtime/opengl32.*` metal paths, GL survey globals) come across
   untouched by the auto-merge except where noted in `rt.c`.
3. Post-merge verification, in order: `./build/engine build` (expect
   100,214 functions, stubbed 0, plus metal's glmetal objects),
   `build/tsangate` (all suites, both sanitizers), `tools/check.sh` in a
   live session, and the jungle A/B the Metal branch was parked for.
   Note the tsangate step is not wired into check.sh yet; run it by hand
   until someone lands that one-line step.

Caveat: this preview is a snapshot at the shas in the table above.
system-improve gained the guest-base override and tsangate after the
snapshot (both touch `runtime/rt.c`, `runtime/cpu.h` and
`engine/build.swift`); pair 3 was re-run at the new tip (`ff4d1e8`) before
this doc was committed and the conflict file list is identical (the same
ten files; `runtime/cpu.h` auto-merges since metal never touched it, and
the `rt.c`/`engine/build.swift` hunks stay in their existing files).
Pair 1 at the new tip is also still clean.
