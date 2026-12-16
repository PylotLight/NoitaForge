# Mod / dev kit

> Scoping pass for queue item 3 (docs/QUEUE.md), 2026-12-11, on branch poc/metal.
> Nothing in this document is built yet; it is the build plan. Scoping was read-only:
> every claim below is grounded in a file in the tree or a doc that was checked against
> code. No game was run for this pass.

Queue item 3 asks for one kit with three pieces: a live Lua bridge (console, REPL/hot-reload,
telemetry into the running lua_State), a .wak asset workbench with a sprite/animation
previewer, and whatever the mod CLI story still needs. This document scopes all three
against ROADMAP items 2 ("Dev mode") and 3 ("Modding workbench"), applies the standing
directive (no new sh; Swift for user-facing tools, C for runtime pieces), and ranks the
build order. Findings about ROADMAP drift are collected in the appendix.

## 1. What exists today

### Mod CLI

`tools/mod-cli.sh` (342 lines of bash, exposed as `noitaforge.sh mod <command>`) has seven
verbs: `install`, `remove`, `enable`, `disable`, `save-preset`, `load-preset`, `list`.
Mechanics, all verified in the script:

- Install copies a mod directory into `$NOITAFORGE_GAME_DIR/mods/<name>` (rsync-style copy,
  destination must not exist).
- Enable/disable flip the `enabled` flag in every `$NOITAFORGE_SAVE/save*/mod_config.xml`,
  via sed with the game's attribute order preserved (`enabled` first, then `name`). Enabling
  a never-listed mod adds the element; disabling one is a no-op. `remove` deletes the
  directory and strips the element from every slot config with awk.
- Presets are plain `name: 0|1` lines under
  `~/Library/Application Support/noitaforge/mod-presets` (override: `NOITAFORGE_PRESET_DIR`).
  `save-preset` records the union of installed directories and config-listed names;
  `load-preset` replays them.
- `list` shows installed mods with per-slot flags and the preset list.

Mod installation is also scattered across three harnesses, each doing its own copy and flag
fiddling: the `bench` verb rsyncs `tools/perfbench/` into the game's mods dir and forces
`mods_sandbox_enabled="0"` for the run and restores it after; the `determinism` verb
installs/removes `tools/seedprint`; `package.swift --telemetry` installs
`tools/telemetry`. The four in-tree mods (`tools/telemetry`, `tools/perfbench`,
`tools/fps_counter`, `tools/seedprint`) are the reference pattern: `init.lua` plus a bare
`<Mod>` manifest, no child elements (docs/MOD-API.md).

`tools/selftest.swift` is the parity oracle: fixture save trees, round-trips of install/enable/
disable/presets, game-independent, runs in CI. The replacement (`noitaforge-mod`) was proven
against it before the shell original was deleted (queue item 7's rule).

### Lua bridge state

The bridge is `runtime/lua51.c` (440 lines, 57 `HOST_CDECL` handlers): the guest's
`lua51.dll` imports are served by host LuaJIT 2.1 (vendored submodule, built by
`engine/build.swift` into `build/luajit/src/libluajit.a`, linked into the launcher only via
`LUA_FILES`). Key properties, all in code:

- States allocate from the guest heap (`guest_alloc` -> `heap_realloc`); guest C functions
  run through a trampoline on `rt_thread_cpu`; Lua errors unwind through recompiled frames
  with the guest registers, FPU word and SEH chain restored from a `Saved` snapshot.
- The sandbox is enforced from the host side: the game nulls the guest thunks of
  `luaopen_io/os/package/debug/ffi` (patch signature `mov [0], 0`), the bridge verifies the
  patch table and wraps the host counterparts with guards, aborting on a tampered table.
- Every state gets two injected host globals, via `add_telemetry()` on both the
  `luaopen_base` and `luaL_openlibs` paths: `noitaforge_telemetry(s)` and
  `noitaforge_exit([code])`.
- Telemetry is one 256-byte string buffer under an unfair lock (`TELEMETRY` in lua51.c).
  With `NOITAFORGE_FPS=1`, `count_frame` in `runtime/sdl2.c` appends the latest message to
  the once-a-second `[fps]` line on stderr and in the window title. That is the whole
  observation channel: no log sink, no ring, no per-frame counters exported.
- `NOITAFORGE_TRACE_LUA=1` prints every chunk load and every `lua_pcall` error to stderr.
  This is the only live-visibility knob that exists.
- There is no console, no REPL, no hot-reload, no state registry and no IPC anywhere in the
  runtime (the only socket code is the ws2_32 stub, which always fails).

States are plural and dynamic. PLAN2.md's Lua surface survey (171 `lua51` imports, ~60
public API calls) found one `luaL_newstate` site called from 15 places, states created and
closed dynamically (likely per `LuaComponent`), on job-system worker threads; `check.swift`
itself stops at a `luaL_newstate` from a worker thread. `runtime/lua_test.c` proves
per-thread states work (it creates a second state on a second thread). Both creation
(`luaL_newstate`) and teardown (`lua_close`) are intercepted, so the host can track every
live state if it wants to.

Test wiring: there is no `tools/luatest` file; `tools/check.swift` compiles
`runtime/lua_test.c` + `lua51.c` + the rt/proc/heap/hle cores against `libluajit.a` into
`build/luatest` and runs it (checks upvalues, nested pcall unwinding, userdata, jit, the
sandbox patch behavior). This is the regression harness any bridge change must extend.

Build wiring: `engine/build.swift` compiles `LUA_FILES` (currently just `lua51.c`) with the
LuaJIT include path and links it only into `build/noitaforge` (launcher); harness and bench
do not link the Lua bridge. `luatest` is compiled separately by check.swift with an explicit
file list. Any new runtime piece has to be added to both places deliberately.

### .wak tooling

One parser exists in the whole repo, and it is a survey script: `tools/glsurvey.py`
(`wak_files()`) extracts shaders from `data/data.wak` as input for the GL bridge survey.
The container format it documents (and the only .wak knowledge in the tree):

```
16-byte header: u32 0, u32 file count, u32 table end (= offset of first file's data), u32 0
per file:       u32 data offset (from start of file), u32 size, u32 name length, name bytes
                ('/'-separated path, no terminator)
then:           file data, uncompressed
```

The runtime itself never parses .wak: the guest reads `data.wak` through ordinary file I/O
(msvcp `basic_filebuf` into the kernel32 file HLE; PLAN2.md records the open pattern). So
the game consumes .wak, and no host code does beyond that one Python survey.

The legal line matters for the workbench (docs/APP-VISION.md): game assets (`noita.exe`,
`data.wak`) and anything derived from them are not redistributable. The app uses the user's
licensed install in place. The workbench therefore reads `$NOITAFORGE_GAME_DIR/data/*.wak`
at the user's own path and writes any extracted output outside the repo (`build/` is
gitignored; a user-chosen dir also works). No asset ever enters the tree.

### What the mod story still needs

Gaps found while scoping, all of them ROADMAP item 3 material:

- No code anywhere parses `mod.xml`. ROADMAP's mod manager layer 1 wants "list installed
  mods from their mod.xml metadata"; today `mod-cli list` only knows directory names and
  config-listed names.
- No snapshot-rollback around mod changes (ROADMAP layer 1 ties this to the save manager,
  queue item scope 1).
- No host API growth yet (ROADMAP layer 2): the log sink, frame-time counters, scoped file
  helpers. The log sink is the one that falls out of the bridge work below for free.
- No injector dev hook (ROADMAP layer 3): nothing injects into every Lua state without a
  mod in the game dir. The injection mechanism already exists (`add_telemetry` runs on
  every state-init path); what is missing is a dev-mode payload riding it.

## 2. Design, native-first

Standing directive (docs/QUEUE.md): no new sh scripts. Swift for user-facing tools and
harnesses, C for runtime pieces. Precedent: `tools/steam_sync.c` (C helper behind a thin
wrapper), `tools/launcher.swift` / `wizard.swift` / `setup_gui/` (Swift user-facing), all
linked by `engine/build.swift`.

### Piece A: live Lua bridge

All runtime pieces are C in `runtime/`, env-gated and default-off, additive only. The
sandbox default is never weakened: nothing un-patches the guest thunk table, and every dev
behavior requires an explicit env var. Recommended new file `runtime/devkit.c` (kept out of
`lua51.c` so the bridge's contract stays reviewable), plus small hooks into lua51.c where
the existing intercept points are.

**A1. State registry (C, small).** `luaL_newstate` and `lua_close` are already intercepted.
Add a lock-protected table of live host `lua_State *` with an id, the creating thread id,
and a creation sequence number. Expose `devkit_states()` for the console client. This makes
"the running lua_State" a concrete, enumerable thing instead of a vibe; the main gameplay
state is not distinguishable semantically today, so the client defaults to the oldest live
state and lets the user pick by id.

**A2. Telemetry ring (C, small).** Keep the single-buffer contract (`lua_telemetry` stays
what `sdl2.c` reads, so the `[fps]` line behavior is unchanged) and add a lock-protected
ring beside it: N entries of `{frame-ish timestamp, creating-thread id, message}`. This is
the ROADMAP layer 2 log sink, and it is what a console can actually tail. `NOITAFORGE_FPS`
behavior untouched.

**A3. Dev preload (C, small-medium).** `NOITAFORGE_DEV=1` makes `add_telemetry()` also
inject a `noitaforge_dev` table into every state (same injection point, both init paths, so
sandboxed and unsafe-mod states both get it). The payload is host C closures, never Lua
code in the game dir: experiments are throwaway, nothing touches `$NOITAFORGE_GAME_DIR/mods`
(ROADMAP layer 3's exact intent). The table starts read-only: `states()`, `telemetry()`,
`stack()`, `globals()`.

**A4. Console: server thread plus Swift client (C + Swift, medium).** Inside the launcher,
`devkit.c` starts one thread that owns a Unix domain socket at
`~/Library/Application Support/noitaforge/dev.sock` (same Application Support convention as
presets and snapshots; the socket file is removed on clean exit and stale sockets handled).
The thread serves the ring dump, the state list, and command framing; it only touches
lock-protected host memory, never a lua_State directly. The user-facing client is a new
Swift binary (`tools/devkit.swift`, linked as a new target in `engine/build.swift` beside
the other links): `devkit console`, `devkit states`, `devkit telemetry`. Line editing and
history in the client, plain request/response on the socket.

**A5. Inspect and eval (C, the delicate part).** Reading a running state from another
thread is unsafe; the only thread-correct injection point is a VM hook set from the host on
the target state (host LuaJIT's own hook API; the guest's debug library stays sandboxed and
never sees or touches it). Design in two stages:

- Stage 1, read-only inspect: the hook fires at bytecode boundaries, checks the socket for
  a pending command, and answers inspect commands (stack walk via the existing
  `lua_getstack`/`lua_getinfo` paths, globals dump, registry peek) with strict stack
  discipline. No arbitrary code runs. This is the first thing that ships.
- Stage 2, eval: arbitrary snippets run in a coroutine resumed from the hook (the standard
  inject-a-coroutine pattern; coroutines have their own stacks, so resuming one from inside
  a hook does not re-enter the running frame). This is where the real risk lives: LuaJIT
  trace compilation of resumed code, GC during mid-frame eval, and observing half-updated
  game state are all acceptable-for-dev but must be proven on the live game before they
  ship. Eval stays behind the same `NOITAFORGE_DEV` gate and is a separate console verb, so
  stage 1 users never touch it.

**A6. Hot-reload: scoped to re-run first, in-process later (decision).** ROADMAP already
settled the philosophy: "Reload lands on the next world load; in-place reload stays an
overlay-mod concern." Two facts make the honest first cut smaller than "hot-reload":
there is no host-observable world-load event today (the host sees lua traffic, not game
semantics), and in-process redefinition rides the same hook-plus-coroutine machinery as
eval, mid-frame. So: the kit's first "reload" is out-of-process, meaning the devkit verb
`devkit reload <mod-dir>` re-runs the unattended game with the fresh files (the
perfbench-style launch pattern, `NOITAFORGE_CLICKS` for scripted scenes), which is already
proven mechanics. In-process reload at a world boundary is a follow-up that needs an event
source (an owner decision; see open questions).

### Piece B: .wak workbench

User-facing, so Swift: a new binary `tools/wakbench.swift` (linked in `engine/build.swift`).
Three verbs, in the order the evidence supports:

- `wakbench list <file.wak>`: port `glsurvey.py`'s `wak_files()` parser (the format is
  verified for `data.wak`; keep the `table end == first data offset` assertion as the
  integrity check). Offline, no game run, trivial risk.
- `wakbench extract <file.wak> [patterns...]`: write members to a user dir or `build/`
  (gitignored). Same legal handling as above: the workbench reads the licensed install in
  place, derived output never enters the repo.
- `wakbench preview`: sprite/animation previewer. Image decode is native (ImageIO/CGImage
  via Swift; no vendored decoder needed, and nothing in the repo's host code decodes game
  images today). But the *contents* of .wak beyond shaders are not documented anywhere in
  the repo: animation XML schemas, texture atlas conventions, whether mod-bundled .waks are
  even loaded by the game (PLAN2 only proves the game reads its own `data/` and enumerates
  `mods\*` via FindFirstFileW). So the previewer is gated on a verification pass against a
  licensed install (list `data/animations`, `data/ui_gfx` members, read one animation file,
  decode one texture), with findings documented before the previewer is written. Output
  format recommendation: PNG strips and an animated GIF from the CLI (no GUI dependency,
  CI-friendly, usable as the README/video pipeline ROADMAP item 2 wants); a SwiftUI
  previewer belongs to queue item 4's GUI expansion, not this kit.

### Piece C: mod CLI story

Scope call: the kit does not build a second CLI. The native replacement of `mod-cli.sh`
(`noitaforge-mod`) landed through queue item 7's migration, governed by the parity rule
(run both, diff outputs, delete the script only when proven; `selftest.swift` is the
oracle). The kit's job is
to freeze the contract the native binary must keep, so the two workstreams do not collide:

- Verbs stay exactly `install|remove|enable|disable|save-preset|load-preset|list`, same
  flag semantics, same XML attribute-order fidelity, same preset file format and location.
- The kit adds nothing to the verb set now. The dev preload needs no CLI (it is env-gated
  in the runtime), and ROADMAP's manager extras (mod.xml metadata listing, snapshot-rollback
  around changes) are layer 1 of the mod manager, which ROADMAP itself says is mostly save
  manager work; those land with the native CLI or the save manager, not here.
- When item 7's dispatcher migration lands, `devkit` and `wakbench` join it as verbs the
  same way `fmod`/`steam` already exec `build/native/wizard`.

## 3. Build order

Ranked by dependency and risk. The first native slice is slice 1a.

| # | Slice | Pieces | Effort | Risk | Needs a live game run |
|---|-------|--------|--------|------|-----------------------|
| 1a | Bridge tier 1: state registry, telemetry ring, dev preload injection, `devkit states`/`telemetry` console verbs (read-only) | A1+A2+A3+A4 | small-medium | low | one live run to confirm injection into all states incl. worker-thread ones; luatest extension covers the units offline |
| 1b | Read-only inspect over the hook (stack, globals, registry) | A5 stage 1 | medium | medium (hook overhead on the main state; keep it toggleable) | yes, live session |
| 2 | `wakbench list` + `extract` | B verbs 1-2 | small | low | no, fully offline (licensed install on disk only) |
| 3 | .wak content verification pass, then `wakbench preview` (PNG strips + GIF) | B verb 3 + verification | medium | medium (schema unknown until verified) | no, offline; verification pass reads the user's install |
| 4 | Eval/REPL (coroutine from hook) and out-of-process `devkit reload` | A5 stage 2 + A6 first cut | medium-large | high (JIT/GC/mid-frame semantics; proven last) | yes, multiple live sessions |
| 5 | In-process reload at a world boundary, mod manager extras, GUI surfaces | A6 follow-up, piece C extras, item 4 | later | higher (event source does not exist) | yes |

Why this order: everything else in the kit observes through the bridge, so the bridge goes
first, and within the bridge the read-only tier ships before anything that executes guest
code. The .wak workbench is independent of the bridge and fully offline, so it slots in
anywhere after slice 1; it is ranked after the bridge only because the bridge is the queue
item's headline and the previewer is gated on the verification pass anyway. The native mod
CLI is deliberately not in this table: it is item 7's migration with a frozen contract
(above), and building it here would duplicate queued work against the parity rule.

Test wiring for every slice: `build/luatest` (check.sh) gains the registry/ring/preload
cases; each bridge slice gets one live validation run documented the way the audio passes
did (what was run, what was seen); `wakbench` gets its container tests from a synthetic .wak
built in the test itself (no asset dependency, CI-safe).

## 4. Open questions (need the owner)

1. **REPL transport.** Recommendation: Unix domain socket under
   `~/Library/Application Support/noitaforge/dev.sock`, game-side server thread, Swift
   client. Alternatives considered: stdio (the game runs under caffeinate/launchers; stdin
   is not ours) and file polling (works, but crude latency and cleanup semantics). Confirm
   the socket, and confirm the gate: `NOITAFORGE_DEV=1` at launch, off by default, socket
   removed on exit.
2. **Eval semantics and target.** Read-only inspect first (recommended, slice 1b) before
   any eval? Eval targets the oldest live state by default (the main gameplay state is not
   semantically identifiable today) with `--state <id>` to pick; mid-frame eval can observe
   half-updated game state, acceptable for dev only. Confirm both.
3. **Hot-reload scope.** Confirm the ROADMAP position: out-of-process re-run first, in-place
   reload deferred. In-process reload needs a host-observable world-load event that does not
   exist today; if the owner wants it now, the candidate event sources (a chained
   `OnWorldInitialized` injected by the preload, which risks colliding with mods defining
   the same callback; or a host-side heuristic on load bursts) need a decision before code.
4. **.wak content ownership.** Does the workbench own game-format knowledge (animation XML
   schema, atlas conventions), or does it stay container-only (list/extract) until the
   verification pass documents the contents? Recommendation: container-only until the pass
   lands, then preview the verified subset. Also unverified in-repo: whether the game loads
   mod-bundled .waks at all; if it does not, the workbench's mod support is moot.
5. **Build integration.** Recommendation: `devkit.c` joins `LUA_FILES` (launcher-only link)
   in `engine/build.swift`, `devkit.swift` and `wakbench.swift` link as new targets beside
   harness/bench/launcher, and `check.sh`'s luatest compile line gains `devkit.c`. Confirm,
   or prefer a separate build step (note: a separate step would be a new sh script, against
   the directive).
6. **Previewer output.** PNG strips plus GIF from the CLI now (recommended), SwiftUI
   previewer later under queue item 4? Or GUI first?
7. **Host API growth (ROADMAP layer 2).** The log sink falls out of slice 1a for free. The
   other candidates (frame-time counters read from the SDL bridge, explicit snapshot/restore
   calls, save-dir-scoped file helpers) wait for the first real modder's ask per ROADMAP,
   or do they ride along now? Recommendation: wait; each new host global is a MOD-API.md
   contract entry and sandbox-surface growth.

## Appendix: ROADMAP drift found while scoping

The ROADMAP header already declares itself historical; these are the specific places where
its dev-mode text is stale or ahead of the code, relevant to this kit:

1. "Extensive telemetry infrastructure" (Strong Foundations) overstates what exists. The
   only host observation channel is one 256-byte string buffer appended to the once-a-second
   `[fps]` line (`runtime/lua51.c` TELEMETRY, `runtime/sdl2.c` count_frame). ROADMAP item 3
   layer 2 admits it ("a log sink (print is dropped in release)"), so the two sections
   contradict each other; the code agrees with item 3.
2. The ROADMAP has no .wak or asset tooling at all. Its "Modding workbench" (item 3) is
   mod manager, host API growth, and injector dev hooks. The .wak workbench and sprite
   previewer in queue item 3 are ahead of the roadmap, and the only .wak knowledge in the
   repo is `tools/glsurvey.py`'s shader extraction. This kit is where that scope gets
   grounded.
3. Item 2's "Build panel: function count, stub count, lift version, build hash": the data
   already exists, `engine/build.swift` prints all four on every build. What is missing is
   the surface, not the information; the panel is a display job for queue item 4, not new
   instrumentation.
4. Item 2's "a failed run rewrites mod_config.xml" predates the current mechanism:
   `tools/perfbench.sh` forces the sandbox flag off for the run and restores it after, and
   `mod-cli.sh` owns per-slot flags. The isolated-save-dir requirement (NOITAFORGE_SAVE to
   scratch) stands and is honored by the env contract.
5. Item 3 says "Start with the manager (which is mostly save manager work)". This kit
   ranks the bridge first instead. Reconciliation: the manager is save-manager work (scope
   item 1) and needs no new bridge code to exist, while every kit piece (console, telemetry,
   reload, and later the bench view) observes through the bridge, so the bridge is the
   foundation the queue item asks for. The manager itself stays with the save manager and
   item 7's native CLI.
6. The Phase 1-3 sections at the top (profiles, unified launcher, wizard) are pre-v0.1.0
   history; `tools/noitaforge.sh` with 17 verbs and the native wizard already are the unified
   entry point. Nothing in this kit depends on them.
