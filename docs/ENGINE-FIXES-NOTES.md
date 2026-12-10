# Engine Fix Pass Notes (feat/engine-fixes)

2026-12-11, fresh-agent fix pass over the ENGINE-SURVEY.md items (survey lives in the main
tree, read-only). Branch `feat/engine-fixes`, based on main 1cd09f2. This note is the pass's
own record: the item-1 diagnosis with its evidence, what items 2-4 changed, and what the
owner should know. Nothing here is a gate change.

## Item 1: the difftest x87 timeout at 0xda6610 — transient host stall, not lifting

Gate: `uv run tools/difftest.py --all --funcs 1500 --trials 3 --seed 10125 --x87`
reproduced exactly on a clean worktree build:

    83 functions have self-contained call trees; testing 83
    {'pass_': 150, 'fail': 0, 'ref_skip': 98, 'native_err': 1}
      0xda6610 trial 0: timeout after 10 s

The guest function at 0xda6610 is two instructions, and has no loop to be long:

    00da6610   2  fldz
    00da6612   1  ret

Our lifted code for it (build/noita/gen/chunk089.c) is equally bounded:

    void F_00da6610(CPU *restrict c) {
      ...
      st_push(c, 0.0);   // fldz
      esp += 4;          // ret
      c->esp = esp;
      return;
    }

No memory access, no call, no branch: provably constant-time, so "inherent long loop for
those inputs" is ruled out at the disassembly level, and so is a lifting bug that hangs.

Three more pieces of evidence that the 10 s timeout was the machine, not the engine:

- Replaying the identical seed (same binary, same deterministic RNG, same inputs) comes
  back clean: `{'pass_': 151, 'fail': 0, 'ref_skip': 98, 'native_err': 0}`. The trial that
  timed out passed on replay — a deterministic input cannot do that.
- Timing the harness directly on 0xda6610 snapshots: 20 runs, median 13.6 ms, max 20.2 ms.
  The 10 s timeout is ~700x the normal cost of the whole process (startup, image load,
  run, write).
- The reference side completed the same trial inside Unicorn's 5M-instruction cap (a cap
  hit would have been recorded as ref_skip, not run natively at all), so the guest program
  itself terminates quickly on x86 semantics.

Verdict: the harness process lost more than 10 s of wall-clock time to host contention
(other lanes build and run the game on this machine). Nothing to fix in the engine; the
gate, the timeout and the seed all stay as they are. If seed 10125 ever times out again,
check machine load first — and note the failure is not reproducible from the inputs.

After the pass (runtime changes for items 2-4 rebuilt into harness_all), the gate is clean:

    seed 10125: {'pass_': 151, 'fail': 0, 'ref_skip': 98, 'native_err': 0}
    seed 22222: {'pass_': 154, 'fail': 0, 'ref_skip': 95, 'native_err': 0}

## Items 2-4: what landed (commits, oldest first)

- b0a9775 ✨ feat: Add Crash Reports for Guest Faults and Honest Exits
- 7d994b0 🐛 fix: Bind the FindNextChangeNotification Alias the Game Imports
- ed7d117 🐛 fix: Bind ws2_32 Ordinal Imports to the Offline Handlers
- f8e8e85 🐛 fix: Unblock the Caught Signal Before Re-Raising It
- c324c4a 🐛 fix: Turn the msvcr120 Terminal Cluster into Reported Exits
- 3c306c8 🐛 fix: Keep Full Frame Offsets in Crash Report Symbol Lines

### The crash reporter (runtime/crash.c, crash.h)

- Reports go to `~/Library/Logs/noitaforge/crash-<pid>-<epoch>.txt` (override:
  NOITAFORGE_CRASH_DIR), next to setup.log; the game log itself (noitaforge.log) is the
  launcher wrapper's, untouched.
- Fatal host signals (SIGSEGV/SIGBUS/SIGILL/SIGFPE) on a sigaltstack: signal, si_code,
  fault address attributed to guest space (guest heap / thread stack / TEB / thunk /
  module image), host rip symbolicated through dladdr to the F_ symbol (= the guest
  function), thread slot + tid, and the full guest CPU state (GPRs, fs_base, xmm0-7,
  x87 st0-7 as raw bits, st_top, fpu cw/sw). The report then restores SIG_DFL, unblocks
  the signal and re-raises, so the process still dies by signal and macOS still writes
  its own report — the artifact is added, nothing replaced.
- The writer is async-signal-safe: open/write/close and manual formatting only, no stdio,
  no malloc, no guest-heap reads. It writes the raw report first and rewrites it with
  dladdr symbolication second, so a pathological symbolication can never take the file.
- Honest exits feed the same reporter through `rt_crash_hook`, a function pointer rt.c
  owns: crash.c installs it in a constructor, and the harness/bench/test builds keep it
  NULL (crash.c is LAUNCHER-only), so tool behavior is unchanged. The first attempt used
  weak function declarations — macOS ld64 does not resolve undefined weak references to
  NULL the way ELF does, so the pointer-in-rt.c design replaced it.
- Wired exits: rt.c exit(4) unimplemented import, rt.c exit(3) guest_unimpl, heap.c
  exit(6) heap fatal, msvcr120 op_new OOM exit(6), longjmp exit(11), __RTDynamicCast /
  __RTtypeid exit(7), and the terminal cluster below.
- The handler was caught in development by envtest's stack-guard fork test: the kernel
  blocks the caught signal during handler execution, so a plain raise() after SIG_DFL
  stays pending forever (f8e8e85 fixes it with pthread_sigmask before the re-raise).

### Thunk-name landmines

- FindNextChangeNotification: the game imports the no-suffix alias (verified in the raw
  PE import directory; pefile misreports these as named — the raw INT/IAT carry the
  ordinals for ws2_32, nothing for kernel32). thread.c now registers the alias beside
  the W name; envtest exercises both names (dead handle + a real change through a fresh
  directory entry — note the watch stats the directory mtime, which truncating an
  existing file does not move).
- ws2_32 ordinals: all twelve imports are ordinals in the game's PE (raw INT/IAT: 19, 3,
  23, 16, 116, 21, 9, 111, 115, 4, 10, 52). ws2_32.c registers the same offline handlers
  under "#N" (mapping = the standard table, same one engine/ordlookup.swift carries).
  envtest calls all twelve by ordinal.
- Class guard: envtest now scans noita.exe's whole import table and asserts every import
  of the HLE dlls the test binary answers (KERNEL32, MSVCR120, WS2_32, WININET, SHELL32,
  SHLWAPI, USER32, COMDLG32, WINMM, OLE32, FMOD, FMODSTUDIO, STEAM_API, GALAXY — 260
  imports) resolves by exact name or "#ordinal". A near-miss name fails the gate instead
  of waiting to exit(4) in a session.

### msvcr120 terminal cluster

- 24 registrations for the names noita.exe and the lifted msvcp120 actually import
  (abort, terminate, _purecall, __crtTerminateProcess, _invoke_watson,
  __crtUnhandledException, _CxxThrowException, __CxxFrameHandler3,
  _except_handler4_common, _except1, _XcptFilter, __CppXcptFilter, _crt_debugger_hook,
  the exception/bad_cast ctors/dtors, __ExceptionPtrCopyException/Rethrow, what): each
  prints what ran, feeds the reporter, exits 14. All measured 0 calls in the session
  family, so nothing regresses; any future firing is data, not a mystery.
- The task text said "__crtFrameHandler3/_CxxFrameHandler3": __crtFrameHandler3 appears
  in neither import table — the real import is __CxxFrameHandler3, which is covered.
- std::set_new_handler is deliberately non-terminal: it remembers the handler and
  returns the previous one (Windows semantics), logging once that the engine never calls
  it — guest OOM dies in operator new (exit 6, now reported). A terminal setter could
  kill a game that registers a handler during init.
- __crtSetUnhandledExceptionFilter is no longer a silent no-op: it remembers the guest's
  filter in crt_ue_filter, logs once, and every crash report names the filter. It is
  called once per session (import_counts.tsv), so the registration itself must not write
  a report file — the reporter carries the filter as report data instead.

## Verification summary

| Check | Before the pass | After |
|---|---|---|
| difftest x87 seed 10125 (gate) | native_err 1 (0xda6610 timeout) | pass_ 151, fail 0, native_err 0 |
| difftest x87 seed 22222 | clean | pass_ 154, fail 0, native_err 0 |
| difftest non---all link path | — | pass_ 5, fail 0 (build_native links) |
| envtest | 275 checks | 288 checks, 0 FAIL (+alias, +ordinals, +scan, +terminal fork) |
| hosttest | pass | pass (16 checks) |
| engine build | 100,216 functions, 6 stubbed | same — no lift regression |
| launcher smoke (18 s scheduled quit) | — | exit 0, no crash artifacts, no errors |

The fork test also proved the reporter end to end: _purecall in a child exits 14 (not
exit(4)) and leaves a report naming the path, the caller and the guest registers. The
stack-guard fork test proves the signal path: the child dies by SIGBUS with the fault
attributed to "a guest thread stack".

## Owner notes

- runtime/README.md's per-file inventory needs a crash.c line (docs are the owner's; this
  pass did not touch them).
- The envtest scan's KNOWN_MISS list is the honest gap ledger: 11 msvcr120 names
  (_acmdln/_fmode/_commode data slots, _pclose/_popen, the six _libm_sse2_*_precise)
  and the six kernel32 watchdog imports (OpenProcess, Get/SetThreadContext, VirtualQuery,
  SuspendThread, K32GetProcessMemoryInfo — 0 calls measured, survey recommendation 6
  parks them; the crash reporter is the engine-side answer). Shrink the list as gaps get
  implemented; a new near-miss name fails the gate instead.
- crash-*.txt files accumulate in ~/Library/Logs/noitaforge/ by design (evidence); no
  rotation yet — the launcher wrapper owns noitaforge.log rotation, crash files are new.
- build.swift and tools/build_all.py carry the LAUNCHER list in two places; both now
  include crash.c. A poc/metal rebase should keep them in sync.
- This pass ran the x87 gate, envtest, hosttest and a launcher smoke — not the full
  check.sh suite (its launcher step and other modes want a quiet machine; the x87 gate
  plus these cover the changed surface).

## Ranked next steps

1. Run the full tools/check.sh gate on a quiet machine before merging feat/engine-fixes
   (this pass covered the x87 difftest mode, envtest, hosttest, launcher smoke).
2. After any real session with the reporter armed, look in ~/Library/Logs/noitaforge/
   once: if terminal-cluster or watchdog exits fire, they are now named data — decide
   from there whether the parked watchdog cluster (survey item 6) earns an implementation.
3. Import dispatch cost (survey item 5): 260M QPC calls/session go through rt_lookup-miss
   + call_thunk; measure with a bench run before building a thunk fast path.
4. Consider a cap/rotation for crash-*.txt if real sessions produce them faster than
   they are read.
5. The msvcr120 KNOWN_MISS gaps (libm precise family, _popen/_pclose) stay parked until
   a report says otherwise; implementing them is a separate lane's worth of work.