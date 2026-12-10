# Engine native upgrades: the HLE surface survey (2026-12-11)

Queue item 6. A read-only pass over the hand-lifted (HLE) surface in runtime/, asking of every
module: what does the game actually call, is what stands there a stub or a real implementation,
what would a native replacement look like, and is it worth doing. This is the survey the item
asks for; nothing here is implemented. The two parked ideas (host-memory offload, symbolicated
crash diagnostics) have no written spec anywhere in the repo (they appear only in QUEUE.md item
6), so they are reconstructed below from the architecture and flagged for the owner to confirm.

## Method and evidence

Three sources, in decreasing order of trust:

1. **The game's PE import tables** (read from the install, no game run): noita.exe imports 52
   KERNEL32 names, 1 USER32, 3 SHELL32, 1 COMDLG32, 1 ole32, 1 SHLWAPI, 1 WINMM, 6 WININET,
   171 lua51, 66 SDL2, 9 steam_api, 7 fmod, 35 fmodstudio, 141 MSVCP120 and 131 MSVCR120. One
   twist: noita.exe imports **all 12 WS2_32 functions by ordinal** (19, 3, 23, 16, 116, 21, 9,
   111, 115, 4, 10, 52 = send, closesocket, socket, recv, WSACleanup, setsockopt, htons,
   WSAGetLastError, WSAStartup, connect, ioctlsocket, gethostbyname). It is the only
   ordinal-importing module; msvcp120.dll imports nothing by ordinal.
2. **Runtime call counts from real sessions**: `NOITAFORGE_COUNT_IMPORTS` output at
   build/glmeasure/deep/import_counts.tsv (1,471 thunks, a scripted play session plus the bench
   scenes). A thunk with count 0 was bound at load and never called; thunks are created for every
   import at bind time (runtime/rt.c:184-205), so the file is the full bound surface, called or
   not. Caveat: this is one session family, so "0 calls" means "never on the measured paths", not
   "never in the game".
3. **The thunk tables themselves**: every HOST/HOST_STDCALL/HOST_CDECL registration in runtime/
   (registered by constructor via runtime/host.h:11-13, matched by exact name in
   runtime/rt.c:126-130), plus the generated tables (build/gen_all/sdl2_gen.c from tools/gen_sdl.py,
   build/gen_all/gl_gen.c from tools/gen_gl.py).

How dispatch works, because two findings below depend on it: the game's IAT slots hold thunk
addresses (0xF0000000+, rt.h), every call lands in call_thunk (runtime/rt.c:310-331), which looks
the thunk's host function up by exact name (case-insensitive dll, case-sensitive function name)
and, when there is none, prints "unimplemented import <dll>!<name> (called from <addr>)" and
exit(4)s (runtime/rt.c:322-326). Ordinal imports are thunked as "#N" (runtime/rt.c:196), and
GetProcAddress handles ordinals the same way (runtime/kernel32.c:274). A name-keyed HOST table is
unreachable from an ordinal import, and a near-miss name (a W suffix) is unreachable from the
exact import name.

## Module inventory

The HLE module list is runtime/kernel32.c:251-255 (HLE_DLLS, the names LoadLibraryA accepts);
what the launcher links is tools/build_all.py:43 (LAUNCHER). The runtime/ directory holds 64
files; runtime/README.md:44-74 is the canonical per-file inventory. Grouped by status:

| Status | Modules |
|---|---|
| Lifted (recompiled from PE) | noita.exe, msvcp120.dll (runtime/main.c:36-38, 128-129) |
| Bridged to a host library | lua51 (host LuaJIT), SDL2 (Homebrew SDL2), fmod/fmodstudio (FMOD Engine), steam_api (libsteam_api.dylib), opengl32 (host GL, plus the Metal shim) |
| HLE over host primitives | kernel32 (+kernel32_file, thread), msvcr120 (+stdio/string/math/concrt), shell32, shlwapi, ole32, comdlg32, user32, winmm |
| Offline stubs | ws2_32, wininet |
| NULL stubs | Galaxy (GOG only; the Steam install has no Galaxy.dll) |

## Per-module audit

Counts are from build/glmeasure/deep/import_counts.tsv unless noted. "Miss" = imported but no
HOST registration (a call would exit(4)).

### kernel32 (kernel32.c, kernel32_file.c, thread.c, msvcr120.c; 72 registrations)

The workhorse. Called surface in the measured session: QueryPerformanceCounter 260.0M,
GetCurrentThreadId 22.5M, GetCurrentProcess 947K, CloseHandle 474K, GetCurrentThread/DuplicateHandle
474K each, WaitForMultipleObjects 7.6K, GetLocalTime/GetSystemTime ~6.6K each, GetProcAddress 2.1K,
VirtualProtect 489, FindNextFileW 565, FindFirstFileW 66, MoveFileExW 45, plus the file, time,
heap, critical-section and event families at small counts. Status: real implementations over host
primitives (heap over the guest heap allocator, handles over a table at kernel32.c:171-204,
events/dir-watches over condvars at thread.c:116-309, files over POSIX at kernel32_file.c).

Gaps, all count 0 in the measured session:

| Import | From | Note |
|---|---|---|
| FindNextChangeNotification | noita.exe | **Name mismatch**: registered as FindNextChangeNotificationW (thread.c:266), the game imports the legacy no-suffix alias. FindFirstChangeNotificationW was called once; if the watch loop resumes the way the API pairs them, that resume call would exit(4). |
| VirtualQuery, GetThreadContext, SetThreadContext, SuspendThread, OpenProcess, K32GetProcessMemoryInfo | noita.exe | One call site each, "probably a watchdog or crash handler" (docs/PLAN.md:124-125). Never exercised. |
| CreateFileW, CreateHardLinkW, GetDiskFreeSpaceExW, GetFileAttributesExW, GetFileInformationByHandle, GetStringTypeW, WideCharToMultiByte, AreFileApisANSI | msvcp120.dll | CRT internals the lifted module would reach on paths the game does not take (wide-char file opens, locale conversions beyond the "C" locale). |

Native replacement candidate: none needed and none possible; macOS has no Windows API to lift to,
and the HLE-over-host-primitives shape is the native answer. The upgrades worth considering are
completeness (the alias fix, the watchdog cluster) and dispatch cost, below.

Value of the gap fixes: the alias is a one-line correctness fix for a reachable crash. The
watchdog cluster matters only if the game's own crash handler ever runs, and see the crash
diagnostics item: an engine-side reporter is the better answer to the same need. Risk: low for
the alias; the cluster is medium (thread context across guest threads has no clean host
equivalent; a fake would be worse than nothing).

### msvcr120 (msvcr120.c, msvcr120_stdio.c, msvcr120_string.c, msvcr120_math.c, msvcr120_concrt.c; 165 registrations)

The hottest HLE surface by call volume: fgetc 47.1M, memset 46.7M, operator new/delete 24.2M/23.3M,
_libm_sse2_sin/cos/sqrt 22.1M/17.1M/16.6M, memcpy 21.6M, floor 10.5M, critical_section
lock/unlock 10.2M each, tolower 7.8M, _CIatan2 6.8M, __RTDynamicCast 5.6M, memmove 3.8M, free
3.3M, _calloc_crt 3.3M, plus the FILE, printf, locale, math and ConcRT families. All called
functions are real implementations over host libc/libm/pthreads (the printf engine is
crt_vformat, runtime/msvcr120_stdio.c; ConcRT locks/events/cvars over the sync pool,
runtime/msvcr120_concrt.c, including the CV-concatenated condition-variable family at
msvcr120_concrt.c:80-96).

70 imports have no registration. They cluster cleanly:

| Cluster | Members | Trigger |
|---|---|---|
| C++ EH and termination (~30) | _CxxThrowException, __CxxFrameHandler3, _except1, _except_handler4_common, _XcptFilter, __CppXcptFilter, __crtUnhandledException, _invoke_watson, _crt_debugger_hook, terminate, _purecall, abort, __crtTerminateProcess, exception/bad_cast ctor+dtor, __ExceptionPtrCopyException/Rethrow, _set_new_handler, what | Any C++ throw, any SEH dispatch, any pure-virtual or assert path. Including std::bad_alloc on guest heap exhaustion. |
| ConcRT scheduler internals (~10) | ScheduleTask/_ScheduleTask, Log2, _SpinOnce, _Trace_agents, IsCurrentTaskCollectionCanceling, the five ConcRT exception ctors | The lifted msvcp120's task-graph paths the game's job system does not take |
| CRT locale/time (~10) | _Getdays/_Getmonths/_Gettnames/_Strftime and wide variants | strftime with a non-"C" locale |
| Wide fs and strings (~16) | _chdir, _wchdir, _mkdir, _wmkdir, _rmdir, _wrmdir, _wgetcwd, _wremove, _wrename, remove, rename, _pclose, _popen, __crtCompareStringA/W, __crtLCMapStringA/W, __crtGetLocaleInfoEx, __crtIsPackagedApp | Wide-char CRT paths; the game uses the narrow ones (all registered) |
| CRT internals (~6) | __crtGetFileInformationByHandleEx, __crtSetFileInformationByHandle, __crtCreateSymbolicLinkW, __crtFlsAlloc/Free/GetValue/SetValue | FLS and handle-info paths |

Native replacement candidate: HLE over host libc is the right shape for the 175 that have
registrations (host libc
is faster than lifted x86 would be, per-call). The 70 misses are not a replacement problem, they
are a termination-fidelity problem: the recompiler has no SEH/EH support (the lifter knows these
imports only as never-returning hints, tools/lift.py:26-32), so the honest current behavior is
the exit(4), and the upgrade is to make those exits say what happened. Full EH/SEH lifting is a
lifter-level project in the same family as guest setjmp/longjmp resume, which was tried and
measured worse than the honest exit (docs/DEVELOPMENT.md:142-144; docs/RELEASE.md:127-129). Park.

Value: high for diagnosability (this cluster is where a future crash is most likely to surface
as a bare "unimplemented import"), low for behavior. Risk: low for honest-exit stubs; the full
EH route is high risk and out of scope.

### user32, comdlg32 (user32.c; 2 registrations)

GetActiveWindow is the game's only USER32 import: 0 calls in the session (GetDC/ReleaseDC were
looked up via GetProcAddress, also 0). GetOpenFileNameA (COMDLG32): 0 calls. Status: stubs,
GetActiveWindow returns NULL (user32.c:3), GetOpenFileNameA returns cancel (user32.c:4). Both
are honest negatives the game checks for. Native replacement candidate: a real windowing layer
is out of scope by design (the product's window is SDL's); keep the stubs as insurance. Reject
any upgrade. Value of keeping: the day the game asks for a window or a file dialog, the stub
turns it into a wrong answer instead of a crash, which is the right trade for a product that
never wants either. Risk of keeping: none measured.

### ws2_32 (ws2_32.c; 12 registrations)

All 12 ordinal thunks: 0 calls; WSAStartup is never called in the measured session. Status:
offline stubs (WSAStartup fails WSASYSNOTREADY, the rest WSANOTINITIALISED, ws2_32.c:10-21), and
**the stubs are unreachable from the game's imports**: the table is name-keyed, the game imports
by ordinal, so any real call would exit(4) with "unimplemented import ws2_32.dll!#115" instead of
the documented graceful failure. runtime/README.md:63 and the tests (runtime/env_test.c:877-881,
which call by name) both describe behavior the game's own import path cannot reach. Whatever
online code the game has (the wininet startup probe is one of them; the winsock imports suggest a
chat or integration feature) is where this would bite; vanilla play never touches it, and the mod
sandbox blocks the Lua-side route (lua51.c:91-96 disables ffi/io/os/package/debug).

Native replacement candidate: a real socket stack: reject (vanilla never calls it, no product
feature needs it, and going "online" would change game behavior for no user value). The ordinal
alias fix (register the same fail handlers under "#3".."#116", or map ordinals to names in
rt_bind_imports): implement, it is a handful of lines that makes the documented offline behavior
actually true. Value: turns a latent crash into the designed failure. Risk: near zero.

### wininet (wininet.c; 6 registrations)

InternetOpenA: 1 call at startup; InternetCloseHandle: 3; the other four: 0. Status: offline
stubs, InternetOpenA fails ERROR_INTERNET_NAME_NOT_RESOLVED (wininet.c:10), and they are reachable
(name-keyed, matching the import table). The game tries one HTTP thing at startup, fails, and
carries on. Native replacement candidate: real HTTP via NSURLSession: reject. The product is
offline-first, the game degrades gracefully without it, and making it believe it is online would
change behavior (update/news paths) with no user value. Keep the stub. Risk of keeping: none.

### shell32, shlwapi, ole32, winmm (shell32.c, shlwapi.c, kernel32.c:108; 6 registrations)

SHCreateDirectoryExW 61, PathAppendW 2.4K, SHGetKnownFolderPath 1, CoTaskMemFree 1,
timeBeginPeriod 1; ShellExecuteA and GetOpenFileNameA 0. Status: all real (known folders under
~/Library/Application Support/noitaforge/AppData with the noitamac migration, shell32.c:38-69;
PathAppendW with full component normalization, shlwapi.c:5-36; ShellExecuteA to macOS `open`,
shell32.c:79-92). timeBeginPeriod returns success and does nothing (kernel32.c:108): the game
asked for 1 ms timer resolution, the engine ignores it. Harmless here (QueryPerformanceCounter is
nanosecond-resolution and the game's pacing is vsync-driven), but it is a stub returning success;
listed for honesty. Native replacement candidates: none; this surface is already minimal native
code. No action.

### lua51 (lua51.c; 57 registrations of 171 imports)

Called surface: the core C API (lua_pushcclosure 71.6K, lua_setfield 63.3K, lua_type 42.6K, ...)
and the ten luaopen_* openers (161 each). The other 116 imports (io_*, ffi_*, lj_cf_*,
ll_*, package internals) are 0 calls: inert thunks. Status: fully bridged to host LuaJIT 2.1
(runtime/lua51.c), states in the guest heap, guest C functions through a trampoline
(lua51.c:82-89), the mod sandbox patching the io/os/package/debug/ffi openers (lua51.c:91-132,
216-221). Native replacement: already done; the bridge **is** the native replacement. The 116
dormant thunks need nothing: the game's loader never calls them, and the sandbox aborts loudly
(lua51.c:98-101) if a patched-out path is ever reached. No action.

### SDL2, fmod, fmodstudio, steam_api, opengl32

All already native replacements, all proven in real sessions:

- SDL2: 66/66 imports bridged, generated from the import list (tools/gen_sdl.py writes
  build/gen_all/sdl2_gen.c) plus the hand-written event/swap/fullscreen paths (runtime/sdl2.c)
  and the C helpers (runtime/sdl2_stdlib.c). Called: SDL_GetWindowSize 29.3K, SDL_PollEvent 8.0K,
  SDL_GL_SwapWindow 7.9K, plus the window/cursor/joystick setup at small counts. No action; this
  is the model the rest of the survey measures against.
- fmod/fmodstudio: 42/42 imports bridged (runtime/fmod.c:209+) to the host FMOD Engine, with the
  silent fallback backend (runtime/fmod_stub.c: every call FM_OK, no events, documented default
  when the dylibs are absent). Called surface is heavy (setParameterByName 296K in the session).
  The native FMOD-compatible event engine is queued item 1 (hard audio); nothing for this survey.
- steam_api: 9/9 imports bridged plus the interface vtables (runtime/steam.c:175 thunks the
  M()-registered methods, steam.c:267+). Offline behavior is honest: SteamAPI_Init returns 0 and
  the game sees no Steam (steam.c:106-124). Called: SteamAPI_RunCallbacks 7.6K, the UGC workshop
  queries. Live validation is queued item 2. No action.
- opengl32: the generated bridge covers every GL name the game's loader resolves that the macOS
  headers declare (tools/gen_gl.py, build/gen_all/gl_gen.c), with the Metal-mode guard; the
  Metal shim itself (runtime/gltrans.c, runtime/glmetal.m) is the running queue item, not this
  survey's. No action from here.

### Galaxy (galaxy.c)

GOG-only; the Steam install has no Galaxy.dll, and on GOG the interface accessors return NULL,
which the game checks (runtime/galaxy.c:3-8, runtime/README.md:60). Correct as-is. No action.

### msvcp120 (lifted)

Recompiled, its 141 imports resolved to its own exports at load (runtime/rt.c:198). The nine
known stubs are dead data inside the bundled DLL, none is ever entered; ROADMAP item 4 settled
leaving them. No action.

## The parked ideas

Neither idea has a written spec in the repo (verified: the strings appear only in QUEUE.md
item 6, in every commit of every branch). What follows is the reconstruction from the
architecture; the owner should confirm the intent before any of it is built.

### Symbolicated crash diagnostics

The need is concrete. Today the engine dies four ways and each tells a different, partial story:

- exit(4), an unimplemented import: one line with the caller's guest address (rt.c:322-326).
- exit(6), a bad guest pointer in the heap allocator: "heap: bad pointer <addr>" (heap.c:32-35).
- The honest exits (setjmp/longjmp resume, sandbox aborts): logged messages, by design
  (docs/DEVELOPMENT.md:142-144; lua51.c:98-101).
- A host signal from lifted code (SIGSEGV/SIGBUS/SIGILL): nothing installed (the only signal
  handlers are the SIGTERM profile writers, runtime/main.c:58, 100). The macOS crash report shows
  host frames, which do carry the F_<guestaddr> symbols (the engine binary holds 100,216 of
  them, one per lifted guest function, tools/lift.py:1040), so the guest function is recoverable
  by hand, but there is no guest register state, no faulting guest address attribution, no
  current-module or thread context, and nothing written to a log the app keeps.

Worse, the game's own crash reporting is discarded silently: __crtSetUnhandledExceptionFilter is
a no-op (runtime/msvcr120.c:101) and the thread-context APIs its handler would use are unlisted
(kernel32 misses above; PLAN.md:124-125). So a guest crash that Windows would have turned into
the game's own report becomes a bare host signal.

The candidate, scoped small: a signal handler (async-signal-safe) that writes the guest CPU
state, the faulting address attributed to guest space (MEM + a, runtime/cpu.h:27-28), the thread
slot, and a backtrace resolved through the F_ symbols, to ~/Library/Logs/noitaforge/ next to the
existing game log; plus routing the exit(4)/exit(6)/honest-exit messages through the same
reporter so every death leaves one artifact. The F_ symbol map already exists at build time;
tools/fninfo.py is the offline precedent for naming a guest function. Value: high, every fix
pass (the Metal ledger is mostly crash forensics) starts by asking "where did it die". Risk:
low, no game behavior changes; the handler must stay signal-safe and never touch the guest heap.

### Host-memory offload

The phrase has no spec, and the architecture already realizes most of what it could mean:

- The guest address space is one 4 GB host mapping at a fixed host address (runtime/cpu.h:27-28,
  runtime/rt.c:10-14); guest data is host memory by construction, zero-copy, nothing to offload.
- Every host object the game touches is already offloaded behind generated handles: FMOD objects
  (runtime/fmod.c), Steam interfaces (runtime/steam.c), SDL objects and surface mirrors
  (runtime/sdl2.c:63-120), GL syncs and buffer maps (runtime/opengl32.c:42-57, 124-188).
- The Metal backend keeps framebuffers entirely host-side (runtime/glmetal.m); the guest never
  sees render-target pixels.

What remains guest-side is exactly what must be: the game's own data and the guest heap (guest
pointers are 32-bit, so heap blocks cannot live outside the map). The one live sub-item the
phrase could point at is the heap allocator's single global lock (runtime/heap.c:23) against
24M+ new/delete calls per session from 17+ threads; that is a measured perf experiment
(per-thread arenas or a sharded free list), not an architectural upgrade, and bench.c plus the
perfbench scenes exist to measure it. Recommendation: park until a bench run shows heap-lock
contention in the top costs, and have the owner confirm what the original idea meant before
anything is built. If it meant "move more data host-side", the survey finds nothing left to move.

## Ranked recommendations

Ordered by value per unit of risk. "Implement" items are what the survey justifies building.

| # | Item | Verdict | Reason |
|---|---|---|---|
| 1 | Symbolicated crash diagnostics: signal handler + guest state + F_ resolution + one reporter for every exit path | Implement | Every fix pass needs crash forensics; today each death mode tells a partial story and a guest SIGSEGV leaves no guest context; small, self-contained C, zero game-behavior change |
| 2 | FindNextChangeNotification alias (register the no-suffix name beside the W at thread.c:266) | Implement | One line; the game imports the alias, the watch loop can reach it, and today it is a latent exit(4) |
| 3 | ws2_32 ordinal aliases (bind "#3".."#116" to the existing fail handlers) | Implement | A handful of lines; makes the documented offline behavior reachable from the game's actual imports instead of exit(4) |
| 4 | msvcr120 terminal-path stubs: abort, terminate, _purecall, __crtTerminateProcess, _crt_debugger_hook, _invoke_watson, __crtUnhandledException, _CxxThrowException, __CxxFrameHandler3, _except_handler4_common as honest "unwinding not supported" exits feeding item 1's reporter | Implement (after 1) | The largest latent exit(4) cluster (70 misses, mostly this); an honest terminal message turns every future occurrence into data instead of a mystery |
| 5 | Import-call dispatch cost: 260M QPC calls/session go through rt_lookup-miss + call_thunk every time because the inline cache drops thunk targets (tools/build_all.py:105-106) | Measure first | If a bench run puts import dispatch in the top costs, a thunk fast path is worth it; the gate (difftest, check.sh) makes the change safe, but building it unmeasured is guesswork |
| 6 | kernel32 watchdog cluster (SuspendThread, Get/SetThreadContext, OpenProcess, VirtualQuery, K32GetProcessMemoryInfo) as HLE | Park | Item 1 answers the same need engine-side; a fake thread context across guest threads would be worse than the honest miss |
| 7 | Host-memory offload | Park (confirm intent) | No written spec; the architecture already offloads everything offloadable; the only live sub-item (heap lock contention) is a perf experiment, measure before building |
| 8 | msvcr120 C++ EH/SEH proper (unwinding in the recompiler) | Park | Lifter-level project; the setjmp/longjmp resume precedent says the measured-honest route wins; revisit only if item 4's exits start firing in real sessions |
| 9 | wininet real HTTP | Reject | The game's one startup call degrades gracefully offline; going online changes behavior with no product value |
| 10 | ws2_32 real socket stack | Reject | Vanilla never calls it; the sandbox blocks the mod route; revisit only if Twitch/chat becomes a product goal |
| 11 | user32/comdlg32 real surface (windows, file dialogs) | Reject | The product's window is SDL's by design; the stubs' honest negatives are the right behavior |
| 12 | The eight dormant msvcp120-side kernel32 imports (CreateFileW, WideCharToMultiByte, ...) | Reject | CRT internals for paths the game does not take; 0 calls; implementing them would be surface for its own sake |

The three to build first, with justification:

1. **Symbolicated crash diagnostics (item 1).** It is the only item that makes every other
   item's failure mode diagnosable, it is small, and it changes nothing about game behavior.
   The pieces all exist: the F_ symbols are in the binary, the fault address is one subtraction
   from a guest address, the log directory is established, and fninfo.py proves the naming story.
2. **The two thunk-name landmines (items 2 and 3, separately per the one-logical-change rule).**
   They are the survey's only confirmed wrongness: two places where the code, the README and the
   tests promise behavior the game's real import path cannot reach, and where a reachable call
   exits the engine. Both fixes are tiny and testable through the existing env_test harness
   (which should grow an ordinal/near-miss case so this class of bug cannot come back silently).
3. **The msvcr120 terminal-path cluster (item 4), right after item 1.** It is the largest block
   of latent exit(4)s, and after item 1 lands, turning each into an honest, reported terminal
   reason converts the engine's worst failure class into its best data.

## Silently wrong (stub or mismatch where the game could misbehave)

Ranked by how real the trigger is:

1. **ws2_32 name/ordinal mismatch.** runtime/ws2_32.c:10-21 registers the offline handlers by
   name; noita.exe imports all 12 functions by ordinal (verified in the import table; the
   thunks appear as "#N" in build/glmeasure/deep/import_counts.tsv). runtime/README.md:63 and
   runtime/env_test.c:877-881 describe graceful offline behavior that the game's own calls can
   never reach; any real call (the game's online-facing code, if ever exercised) is exit(4). Not
   silent in the moment, wrong in the promise.
2. **FindNextChangeNotification name mismatch.** The game imports the no-suffix name; the
   registration is FindNextChangeNotificationW (runtime/thread.c:266). FindFirstChangeNotificationW
   is called once per session (import_counts.tsv), so the watch is live; its resume call would
   exit(4). Same class as 1, one line to fix.
3. **__crtSetUnhandledExceptionFilter is a silent no-op** (runtime/msvcr120.c:101). The game's
   crash-filter registration is accepted and dropped without a word; combined with the unlisted
   thread-context APIs (docs/PLAN.md:124-125) and the absence of any signal handler, a guest
   crash loses the game's own report entirely. This is the stub-that-hides-a-failure case.
4. **timeBeginPeriod returns success and does nothing** (runtime/kernel32.c:108). Harmless today
   (QPC is nanosecond-resolution, pacing is vsync-driven), but it is a success return for work
   not done; listed so the ledger has no unexplained successes.
5. **fmod_stub's all-succeed backend** (runtime/fmod_stub.c:44-54, the default when the FMOD
   dylibs are absent) is by design and documented (runtime/README.md:65-66): the game runs mute
   believing audio works. The mitigation exists (docs/RELEASE.md:121-124: the native backend logs
   "audio: native FMOD backend active", so a silent report is diagnosable from the log). Kept
   here as the largest intentional success-stub, not a defect.
6. **EncodePointer/DecodePointer are identity** (runtime/kernel32.c:49-50). Correct within one
   process; would only misbehave if encoded pointers crossed runs or processes, and no save or
   IPC path does that. Noted for completeness.

## What needs no action

The bridged modules (lua51, SDL2, fmod/fmodstudio, steam_api, opengl32) are the native
replacement story already realized and proven in live sessions; kernel32/msvcr120 HLE over host
libc is the right shape for their called surface; the Galaxy NULL stubs are correct for the
Steam build; msvcp120's nine dead stubs stay per ROADMAP item 4. The survey's whole value is in
the gaps above: two name landmines, one discarded crash filter, one cluster of silent terminations,
and two parked ideas that need a spec before they need code.