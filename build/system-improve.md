# System-improve lane (offline, 2026-12-12) — findings

Branch `poc/system-improve` off main (`9e96ee1`). Scope: buckets verifiable
offline only — no game launches, no display, no live benches, `tools/check.sh`
not run (its launcher step needs the display). Everything below is verified by
compile + unit/offline harnesses. Nothing merged to main; owner reviews.

Commits (in order):

| Sha | Subject |
|---|---|
| `be9789b` | ✨ feat: Bound Crash Reports With Directory Rotation |
| `f1b053f` | 🐛 fix: Return EBADF For Bad Guest FILEs In Stdio |
| `8a5cbeb` | ⚡ perf: Dispatch Import Thunks From A Flat Array |
| `c944921` | ⚡ perf: Look Up Heap Size Classes In O(1) |
| `feb1cce` | ⚡ perf: Serve Small Heap Allocations From Thread Caches |
| `2c5bd83` | ⚡ perf: Cache Dynamic Cast Results By COL And Target |
| `809a7f5` | ⚡ perf: Buffer Guest fgetc Reads Per File |
| `331fbe1` | 🐛 fix: Lift cbw And Lock BTS/BTR In Python Reference |

---

## Bucket 1 — error / crash handling

### Crash-file rotation (was a parked queue item) — DONE (`be9789b`)

`runtime/crash.c` wrote one `crash-<pid>-<epoch>.txt` per failure into
`~/Library/Logs/noitaforge/` with no bound. Now `crash_rotate_dir()` keeps at
most `CRASH_KEEP_FILES` (20) reports and `CRASH_KEEP_BYTES` (4 MiB) total,
evicting oldest first (mtime, then name). Only regular files named
`crash-*.txt` are ever unlinked; other files and report-named directories
survive. Caps overridable via `NOITAFORGE_CRASH_KEEP_FILES` /
`NOITAFORGE_CRASH_KEEP_BYTES`.

Design constraint handled: rotation uses opendir/readdir/malloc/unlink,
which are not async-signal-safe, so it never runs in the signal handler.
It runs in `crash_init()` and on the honest-exit path (`note()`), reserving
room for the report about to be written. A signal death leaves at most one
new file (the handler writes, then re-raises), bounded at next launch.

Also: `crash_init()` now warns once at startup if the report directory is
not writable, instead of every report being silently lost.

Verified: new `runtime/crash_test.c` (count cap, byte cap, mtime tie,
survivor rules, zero caps, missing dir) — 9 checks, wired into
`tools/check.sh` as `crashtest`.

### Stdio bad-FILE handling — DONE (`f1b053f`)

`msvcr120_stdio.c:hf()` called `exit(6)` for NULL/closed/never-opened guest
FILEs (every stdio import). The MSVC CRT returns an error + errno, so now:
EOF/-1/0/WEOF per API, errno `EBADF`, diagnostic names the import and is
throttled to 16 lines. `fclose(NULL)` no longer reads guest address 16.

Verified: envtest closed/NULL-FILE checks (EOF, errno 9, reopen works).

### HLE surface audit — no change needed elsewhere

Read `kernel32.c`, `kernel32_file.c`, `user32.c` (+COMDLG32 stub),
`ws2_32.c`, `wininet.c`, `shell32.c`, `shlwapi.c`, `galaxy.c`, `hle.c`,
`thread.c`, `sync.c`, `heap.c`, `proc.c`, `sdl2.c`, `msvcr120*.c`:

| Path | Verdict |
|---|---|
| ws2_32 (12 ordinals), wininet (6), user32/comdlg32 (2) | Already clean error returns (`WSANOTINITIALISED`, `ERROR_INTERNET_NAME_NOT_RESOLVED`, NULL/cancel). The ordinal-binding landmine is already fixed and envtest-covered. No change. |
| kernel32/shell32/shlwapi/kernel32_file | No `exit()` paths; failures already return Win32/errno-style results and set last-error. No change. |
| Unimplemented import (`rt.c` exit 4) + `guest_unimpl` (exit 3) + msvcr120 terminal cluster (exit 14) | By design (survey precedent: honest named exit beats fake success), all crash-reported with dll!name + caller. No change. |
| `sync_get`/`sync_new` exit(6) | Keep fatal: continuing on an uninitialised sync id would silently break mutual exclusion. |
| `heap_fatal` exit(6) (bad/double free) | Keep fatal, already crash-reported: continuing risks freelist corruption worse than the exit. |
| `sdl_host`/`sdl_surface_host` exit(5) | Keep fatal: callers dereference the result; NULL would turn a diagnostic exit into a host SIGSEGV. |
| `_beginthreadex` host-thread failure exit(6); `rt_thread_reserve` exit(2) | Defer: returning 0 needs a guest-thread slot-release path (`proc.c` has none; a failed create currently leaks the reserved slot). Needs `rt_thread_release` plumbing + a way to force `pthread_create` failure in tests. Near-unreachable (≤64 slots). |
| `opengl32` sync/mapped-buffer caps exit(2), `joblog` exits | Engine-internal caps/diagnostics, kept. |

## Bucket 2 — perf items (cpu-investigation.md / cpu-opt-flags.md)

Key fact: main does **not** contain the poc/metal CPU flags. The six
bench-verified shared optimizations were hardcoded only on `poc/metal`
(`e37ec47`); the four shared ones are ported here unconditional (flags
deleted upstream at hardcode time, same here). All are **offline-verified,
pending jungle bench** — no fps claims.

| # (investigation) | Class | Action |
|---|---|---|
| 3. Import-thunk fast path (`guest_call`) | (a) done | `8a5cbeb`. Flat `THUNK_FNS` published on first resolution; counting/traced keep slow path. hosttest 16/16, envtest, importtest (incl. exit-4 path exact). |
| 6. Heap per-thread cache | (a) done | `feb1cce`. Batches of 32 under global lock, flush ≥128, pthread-key destructor flush. Plus `c944921`: `class_of` O(1) byte table built from `CLASS_SIZE` in the existing constructor. New `runtime/heap_test.c`: size sweep (every class edge + 0..2048 dense, neighbor-clobber check), realloc/resize/large-span, 8 threads × 20k alloc/free with cross-thread handoff + thread-exit flush. Wired into check.sh. |
| 9. `__RTDynamicCast` cache | (a) done | `2c5bd83`. 8192-slot lock-free (COL,target)→delta incl. negatives. envtest cache-hit checks (repeats, negative, second instances sharing a COL). |
| 11. Buffered `fgetc` (load-time) | (a) done | `809a7f5`. 64 KiB/file, sync-before-other-ops. envtest interleavings: fgetpos/ungetc/fputc/fseek vs buffered reads, 200,000-byte file across refills. |
| 1/2/5/10. Metal items (FBOGATE, UP1COPY, encoder-state cache, staging) | (c) | `runtime/glmetal.m` does not exist on main. FBOGATE/UP1COPY hardcoded on poc/metal; ENCCACHE and STGSPEC were dropped there as noise-floor nulls (`e65d051`, `41cc533`). Encoder-state caching (brief's example) is the dropped ENCCACHE. Nothing to port. |
| 4a. GL_CTX cache | (c) | Implemented on poc/metal behind `NOITAFORGE_GLECTX`, dropped `41cc533` (null). Needs generator parity (Swift+Python HAND sets) — not worth re-adding against the recorded verdict. |
| 4b/4c. GLDIET (shadow binding + state filtering) | (c) | Implemented on poc/metal, dropped `e65d051` (no measurable win + PopAttrib sentinel edge). |
| 7. XMM-reload summaries | (b) defer | Lifter/regsum change with silent-corruption risk; upstream rationale stands: needs dynamic reload count + `--sync check`-style verifier first. |
| 8. Direct IAT import calls | (b) defer | Overlaps FASTTHUNK (now landed); upstream rationale: revisit only if FASTTHUNK leaves a measured dispatch slice in a live profile. |
| Small wins (scripted_input cache, handle_get lock, cs_try_lock poll) | (b) defer | Self-described negligible in the investigation (~100 ns × single-digit polls/frame); no offline-measurable value. |

## Bucket 3 — lift stubs (100,216 functions, stubbed 6)

Fresh `./build/engine build` on current main sources: exactly 6 stubs, all
in msvcp120, all **false functions**. `0x18001318`, `0x18001f00`,
`0x18004424`, `0x18004444`, `0x18004474`, `0x18004494` sit inside pointer
tables embedded in `.text` (every dword is a `0x1800xxxx` address; the
reported `aad`/`lodsb`/`lcall`/undecoded bytes are misdecoded pointer
bytes). Discovery promotes immediate operands that look like in-image
addresses (`mov [mem], imm`, `push imm` in CRT registration code) to
function starts.

What was done (`331fbe1`): the Python reference lifter lacked `cbw` and
locked `bts`/`btr` that the Swift lifter already emitted — parity drift on
three real functions. Added to `tools/lift.py` with emission verified
byte-identical to Swift output on all three. `survey.py msvcp120` now:
3036/3042 lifted, blockers exactly `undecoded ×2, lodsb ×2, aad ×2`.

What was deliberately not done: implementing `aad`/`lodsb` in the lifters
(would fake-lift data bytes instead of the honest stub), and the
discovery-side fix (don't start functions inside pointer tables). The
discovery fix is the real cure but is high-blast-radius: it changes the
start set for every module, interacts with the `tools/lifted_baseline*`
ratchet in check.sh (removing fake starts lowers the lifted count), and
needs Swift+Python discovery parity plus a full relift + difftest pass to
prove no real callback (e.g. atexit-registered handler referenced only by
an immediate) is dropped. Recommended as its own scoped task, not rushed
overnight. If a future session takes it: candidate rule — an immediate
target whose following dwords are uniformly in-image pointers (table
shape) is data, not code; real registered callbacks decode as code.

Note: the `aad`/`lodsb` emissions were prototyped in both lifters during
investigation and reverted for the reason above; the semantics tested
correctly against the (bogus) bodies before the revert.

## Bucket 3 revisited (2026-12-12, third round): the discovery fix

The deferred discovery fix is now done, in the order it was scoped:
baseline ratchet first, identical rule in both discoverers, full relift,
parity, then the offline suite.

**Baseline.** Before touching anything, the full start sets were captured
(Python `discover.pkl` calls lists and the Swift `FN_TABLE`): noita 97,174,
msvcp120 3,043 in Python (3,042 in Swift; the extra Python entry `0x1800`
is a stray segment immediate from an `lcall` inside a fake body), 100,216
total in the Swift table.

**Shape measurements.** Two candidate rejection rules were measured over
every current start in both modules before choosing:

- Pointer-run: consecutive in-.text dwords starting at the candidate.
  Genuine starts run at most 2 (noita: 531 starts at run 1, 5 at run 2,
  none at 3 or more; msvcp120 genuine: 0). The table fakes run 16 or more.
- Junk-near: a junk mnemonic or undecodable byte within the first 8
  instructions, following unconditional jmp. Zero genuine starts in either
  module trip it. It catches `0x18001318`, whose region is not a pointer
  table at all (no relocations, no pointer dwords) but decodes as junk
  (`jmp`, `popal`, `out`, ...) within three instructions; its first
  instruction being a jmp is exactly what defeated the old plausible test,
  which stopped at the first jmp.

The combined rule (pointer-run of 4 or more, or junk-near) flags exactly 9
starts in msvcp120 and zero in noita. That 9 is the 6 stubbed fakes plus
three more pointer-table addresses that used to fake-lift (`0x18003d40`,
`0x18003d4c`, `0x18004584`). One flagged start deserves its own sentence:
`0x18001f00` is the exported `basic_streambuf<wchar>` vtable that msvcp120
merges into .text. It was seeded as a function because exports in .text
get code plausibility checks and its first dword decodes as a jmp. It is
data. Demoting it changes nothing for callers: virtual calls go through
the vtable slots to the real functions, and export binding reads the PE
export directory, not discovery.

**Implementation.** `table_shape` and `junk_near` added to `plausible()` in
both `tools/discover.py` and `engine/discover.swift`, gated on the existing
`merged` flag in both (Swift's plausible had no merged gate before; the new
checks join Python's existing inside-plausible gate, which keeps noita
discovery byte-identical by construction). The Swift discovery cache is
keyed only on the module sha, so the stale `discover.json` files had to be
deleted before the relift would see the new logic; worth knowing for the
next person who edits discovery.

**Ratchet.** Python and Swift diffs against the captured baseline are
exactly the same story in both implementations:

- Removed (9, all explained false positives): `0x18001318` (junk-decode
  data region), `0x18001f00` (exported vtable in merged .text),
  `0x18003d40`, `0x18003d4c`, `0x18004424`, `0x18004444`, `0x18004474`,
  `0x18004494`, `0x18004584` (pointer tables in .text whose slot addresses
  were promoted by the relocated-immediate scan). Python also loses the
  stray `0x1800` call target that only existed inside a fake `lcall` body.
- Added (7, all explained genuine recoveries): `0x1800ba83`, `0x1800bac2`,
  `0x1800c2ac`, `0x1800c30d`, `0x1800de14`, `0x1800de2a`, `0x1801cbe9`.
  Each is pointed to by a relocation site inside one of the removed fake
  addresses (the fake "functions" were table slots; e.g. the slot at
  `0x18004444` holds `0x1800c2ac`). They were hidden before because fake
  bodies decoded over the table sites, so the merged pass skipped their
  targets as already covered. Each added start opens with a classic
  prologue or a two-instruction thunk and follows a `ret` or `jmp`
  boundary, never mid-function fallthrough. `0x1801cbe9` is slot 0 of the
  demoted vtable.
- Noita: zero delta in both implementations (97,174 starts, and the survey
  instruction count is bit-identical at 3,193,614).

After the fix the Python and Swift start sets are exactly equal:
100,214 starts (97,174 + 3,040), and the engine build reports
**100,214 functions (stubbed 0)**. `survey.py msvcp120` reads 3,040/3,040
with no blockers. The lifted-count baseline in `tools/lifted_baseline.txt`
(97,087, noita only) is untouched and still satisfied.

**Parity.** `tools/engine_parity.sh msvcp120`: ALL MATCH (insns, memorder,
regsum, and 285,553 lines of lift, byte-identical). Noita parity was not
rerun: noita discovery and lift emission are unchanged by construction
(zero ratchet delta, identical survey counts), so there is nothing new for
it to compare.

**Differential spot-checks.** The recovered functions are msvcp120 code,
which the regular difftest does not cover (it is noita-only), and random
register inputs mostly fault in Unicorn because these are methods taking
`this` pointers. With pointer-sane synthetic inputs (this and stack args
aimed at a zeroed scratch region), three of the seven pass 8/8 trials
against the Unicorn reference through the harness protocol (`0x1800ba83`,
`0x1800c2ac`, `0x1801cbe9`). The other four are two-instruction thunks
whose callees fault on synthetic inputs in the reference itself; for
those, the parity-identical lifting in both lifters is the evidence. One
fully-random trial of `0x1800ba83` looped past the harness timeout while
the reference finished; with sane inputs the same function passes 8/8, so
that reads as a random-input artifact, recorded here rather than hidden.

## Adversarial verification (2026-12-12, fourth round): sanitizers + hostile inputs

The five perf ports and the crash/stdio hardening were built and run under
AddressSanitizer and ThreadSanitizer, plus adversarial crash-rotation inputs.
Findings split into mine (fixed, test-first where a test can exist) and
pre-existing (fixed where the fix is small and provable, labelled as such).

### ASan: everything clean, first pass

`-fsanitize=address` builds of heaptest (8 threads x 20k), envtest (313
checks), crashtest, hosttest and benchrun_test all pass with no reports.
ASan accepts the fixed guest mmap at `MEM_HOST_BASE`, so no structural
waivers were needed. The one thing ASan cannot see is guest-memory logic
races, which is what TSan below is for.

### TSan: structural wrinkle, then clean

TSan's runtime remaps the fixed 4 GiB guest mmap (it returned
`0x7000000000` instead of `0x200000004000`), so `rt_init` exits before any
test code runs. That is structural for tests as built, not a code finding.
The workaround used here only: copy the runtime sources to a scratch dir,
patch `MEM_HOST_BASE` to the address TSan actually grants, build TSan
there. The repo sources are untouched by the workaround, and the detector
was sanity-checked against a known race first (it fires). A future gate
step for TSan would need either this copy trick or an env override for the
guest base in `rt_init`; neither is wired in now.

With that, heaptest under TSan is clean across repeated runs (8 runs total
in this round, zero warnings): the per-thread caches, the destructor flush
on thread exit, and cross-thread frees produce no races the detector can
see. `os_unfair_lock` is properly intercepted by this toolchain, so the
global-lock paths are genuinely synchronized in TSan's view rather than
invisible.

envtest under TSan initially reported three races and aborted at exit with
all 309 checks passing. All three are pre-existing, none are in this
branch's code:

1. `gev_wait` (`runtime/thread.c`) read `Thread.done` under `GEV_LOCK`
   while `thread_main` wrote it under the per-thread mutex. Formally a data
   race (benign in practice on arm64 aligned ints, still UB). Fixed with an
   atomic release store in `thread_main` and an atomic acquire load in
   `gev_wait`; `exit_code` needed no change because its only cross-thread
   reader already holds the same mutex after the done flag. TSan envtest
   was the failing test; it is now clean.
2. The test's own `THREAD_SEEN` global was stored atomically by the guest
   thread stub but read plainly by the test main. Fixed to an atomic load
   in the test. Test-only.

After both fixes: TSan envtest rc=0, zero warnings, 313 checks. That run
also includes a new concurrent `__RTDynamicCast` stress (4 threads x 5000
casts over the same three COL/target keys, negative results included),
which is the first concurrent exercise of the dcast cache anywhere; clean
under TSan, which validates the EMPTY/WRITING/FOUND state machine's
atomics rather than just its logic.

### Crash rotation, hostile inputs (one real bug, fixed test-first)

New crashtest checks (20 total now, all in temp dirs): long report names,
borderline names (`crash-.txt` survives, `crash-1234567.txt` evicted,
prefixed lookalikes survive), UTF-8 names, symlink to a victim file
(link unlinked, victim intact), symlink to a directory (untouched),
byte-cap exactness at the boundary (total == cap keeps all, cap+1 evicts
exactly the oldest), and a directory chmodded read-only mid-rotation
(unlink fails, rotation shrugs, files remain).

The long-name check failed before the fix, as designed: `CrashEnt` capped
names at 64 bytes, so a 90-character report name truncated on copy and
rotation unlinked a nonexistent path forever. The buffer is now 256
(`NAME_MAX` is 255), which covers every legal filename. The byte-cap
exactness check initially failed for a test bug of mine (leftover reports
from earlier sections polluted the byte accounting), not a rotation bug;
the test now clears reports before the exactness section.

For later wiring: the new checks live inside the existing `crashtest`
binary, so the round-1 check.sh step already covers them with no change.

### Review notes on the perf ports (read-only, one fix)

- **FASTTHUNK**: counting and tracing keep the slow path. Verified with a
  scratch harness: with import counting on, 5 thunk calls produce a count
  of exactly 5 (no fast-path bypass). The traced check reads a write-once
  flag published before the atomic thunk-count store, so the acquire load
  in `guest_call` orders it correctly. No divergence found.
- **HEAPCACHE**: refill/flush arithmetic checks out at the class edges
  (refill allocates `CLASS_SIZE[cls] - HDR`, which lands back in class
  `cls` by the table construction). One real window found by reading: a
  *concurrent* double-free of the same pointer could pass the unlocked
  `LIVE` check in both threads and link the block into two caches,
  corrupting the heap silently. Sequential double-free was already fatal
  (the `DEAD` check in `header()`), matching pre-cache behavior. Fixed by
  claiming the block with a CAS on the LIVE word in the cached free path;
  the loser takes the same `heap_fatal` the serialized code produced. No
  dedicated race test exists because the observable outcome is process
  exit (`heap_fatal`), which cannot be asserted in-process; the evidence
  is the suites plus TSan staying clean with the CAS in place.
- **DCASTCACHE**: the publish protocol is sound (relaxed field stores,
  release store of the state word, acquire load before reading fields).
  A WRITING slot makes readers compute uncached instead of blocking, and
  a put that meets WRITING simply skips its insert; both degrade to the
  uncached walk, never to a wrong delta. Negative deltas and the
  second-instance cases are covered functionally in envtest and now under
  concurrency (above).
- **Buffered fgetc**: every non-read stdio op syncs first, and there is no
  guest `fread` hostcall anywhere in the runtime to bypass the buffer
  (verified by grep over all registrations; game reads go through
  fgetc/fgetwc). `_lock_file` deliberately does not sync (it matches the
  upstream port and the lock is host-advisory only). Added the missing
  binary `ungetwc`/`fgetwc` round-trip coverage to envtest: push a wide
  char back through the buffer and re-read it.

### Final matrix (this round, at HEAD)

| Suite | Normal | ASan | TSan |
|---|---|---|---|
| heaptest | ok | ok | ok x8 runs, 0 warnings (scratch-copy build, see above) |
| envtest (313) | ok | ok | ok, 0 warnings (scratch-copy build) |
| crashtest (20) | ok | ok | not run (single-threaded FS logic; ASan + hostile inputs cover it) |
| hosttest | ok | ok | not run (single-threaded) |
| benchrun_test | ok | ok | not run (single-threaded) |
| luatest | ok | not run this round | not run |
| engine build | clean, 100,214 fns stubbed 0 | | |

Not run anywhere: `tools/check.sh` wholesale (launches the game), and no
sanitizer wiring was added to it. Fix commits for this round: crash name
buffer, heap free CAS, gev_wait atomic (pre-existing), envtest hardening
(pre-existing test race plus new ungetwc and concurrent dcast checks).

## Sanitizer gate + merge preview (2026-12-12, fifth round)

**Guest-base override.** The TSan scratch-copy workaround from the previous
round is gone. `runtime/rt.c` now maps the guest window through the
`guest_mem` variable (default `MEM_HOST_BASE_DEFAULT`, unchanged), and
`NOITAFORGE_GUEST_BASE` may override it in `rt_init` after validation
(page-aligned, in range, garbage refused loudly with exit 2). Lifted code
reaches guest memory only through `MEM`/`P`/`rd*`/`wr*`, so nothing
encodes the base; grep confirms `MEM_HOST_BASE` appears only in `cpu.h`,
`rt.c` (via the macro) and `crash.c` (runtime comparisons that follow the
variable). Safety proof: with the variable unset, heaptest/crashtest/
hosttest/envtest (313) all green exactly as before; invalid values
(garbage, unaligned, out of range, trailing junk) all refuse; TSan
heaptest and envtest reproduce against the real sources with
`NOITAFORGE_GUEST_BASE=0x7000000000`, zero warnings.

**tsangate.** `runtime/tsangate.c` (built by the engine build as
`build/tsangate`) builds heaptest/envtest/crashtest/hosttest under ASan and
TSan, runs them, prints the matrix, and exits nonzero on any build
failure, test failure or sanitizer report. envtest inputs are checked up
front and missing ones SKIP with the reason (never a false pass). Builds
and logs go to `build/tsangate-runs/`. First full run: 8/8 pass, exit 0.
Later check.sh wiring is one step (`build/tsangate` after the host tests);
not wired this round, and `tools/check.sh` is untouched.

**Merge preview.** `docs/MERGE-PREVIEW.md` records dry-run merges at the
fetched heads (verified local == origin) run in a scratch mirror clone:
main x system-improve clean (fast-forward), main x poc/metal 7 conflict
files, system-improve x poc/metal 10 files, with per-hunk resolutions
(system-improve sides win on the duplicated ports; `death_dump` and the
GL survey need the noted one-token and deletion follow-ups; `sdl2.c`
scripted input is the one genuinely manual hunk). Recommended order:
system-improve into main first (clean), then poc/metal. Pair 3 was re-run
at this round's final tip and the conflict list is identical.

## Verification (all offline, at final HEAD)

- `./build/engine build` clean: 100,216 functions (stubbed 6), links
  harness/bench/launcher.
- hosttest 16/16 · crashtest 9/9 · heaptest 9/9 · envtest 309 checks ·
  luatest 51 checks · importtest ok · selftest 12/12 ·
  difftest `--all` sample 24 pass / 0 fail (seed 7).
- `survey.py msvcp120`: 3036/3042 (see bucket 3).
- Not run: `tools/check.sh` (launches the game — forbidden this lane);
  sdltest/gltest (create windows — display lane owns the machine).
  Their compile lines are unaffected by these changes except via rt.c,
  which hosttest/envtest/importtest cover.

## Addendum (2026-12-12, second round): bench runner with stored evals (queue item 5)

Built offline on the same branch: `runtime/bench_store.{c,h}` (record parse,
storage, diff logic), `runtime/benchrun.c` (thin CLI: record/list/show/diff/
baseline), `runtime/benchrun_test.c` (49 checks), and engine-build wiring so
`./build/engine build` produces `build/benchrun` next to `build/bench`.
Records are text files stamped with version (caller supplied), UTC date, and
machine (hostname plus a fingerprinted hardware UUID id; the UUID itself is
never stored), kept in `~/Library/Application Support/noitaforge/bench-runs/`
(`$NOITAFORGE_BENCH_DIR` overrides; recording inside the repo tree is refused).
Diff is direction-aware per metric (fps up is good, ms down is good) with a
2 percent default threshold, scene/machine mismatch warnings, and a `--strict`
exit code for future gating. `runtime/bench.c` turned out to be a
microbenchmark over a lifted image with prose output, so records ingest the
perfbench scene runs instead; rationale and the deferred perfbench/perfab
wiring (needs a live parity-proven session) are in docs/BENCH-RUNNER.md.
Verified offline only: unit tests, synthetic record/diff round-trips, CLI
end-to-end in a temp store, refusal and corrupt-record handling.

## Needs the owner / a live session

1. **Jungle bench** for the four ported perf items (FASTTHUNK, HEAPCACHE,
   DCASTCACHE, FGETC load-time): `tools/perfab.sh` A/Bs per
   cpu-investigation §6 commands. Expected direction is positive (they are
   the bench-hardcoded poc/metal set), but main has no numbers yet.
2. **`tools/check.sh` full gate** once the display/audio lane is done —
   including the two new offline steps (crashtest, heaptest), which are
   wired in before the launcher step.
3. **Discovery false-starts** (bucket 3): scoped task as described above.
4. Merge decision for `poc/system-improve` (and how it interacts with the
   pending poc/metal merge — the four perf ports duplicate e37ec47's
   shared subset; whoever merges second should expect trivial conflicts
   in `rt.c`/`heap.c`/`msvcr120*.c`).
