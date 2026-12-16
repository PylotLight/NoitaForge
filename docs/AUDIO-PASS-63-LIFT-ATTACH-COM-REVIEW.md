# Pass 63 — Lifted FMOD: attach and COM milestone review

2026-12-15 · [Pass 62 map](AUDIO-PASS-62-LIFTED-FMOD-IMPLEMENTATION-MAP.md) · scratch lift based on `a34280e`, evidence cutoff primitive 18 / `enginebuild28.log`. Review of existing runs and read-only source, not a new boot. Paths to experimental code below refer to `noitaforge-lift`, not the shipping runtime.

**Continue the authorized S1 work.** Notification-only COM is sound **through Studio create**, with lifecycle hardening due before S2. The pre-output activation question is answered; initialization, actual output, clock progression, release and worker safety are not. Fix the clock probe before interpreting another run. Proceed directly to a bounded S2 memory-bank witness once the exit checks below pass. No AUHAL or settings integration yet.

## Evidence and limits

I checked `liftspike/S1-REPORT.md` (all three rounds), `attach18.log`, `init_final_andnps.log`, `counts_init_final.tsv`, `enginebuild28.log`, the instruction dump and the scratch source.

| Boundary | What the evidence establishes |
|---|---|
| Binding and attach | 1,186 IAT slots bound; MSVCP, Core and Studio DllMains all returned. #1–6 covered BND/XGETBV, loader, FLS, startup and console; #7–12 locale, bit ops, byte shuffles, string direction, SList and modules; #13 environment completed attach. This is process attach, not thread isolation or detach. |
| Create and select | #14: two activations, one apartment init and one notification registration. Studio create, getCore, version `0x00020105` and `SetOutput(4)` all returned zero. No endpoint method or audio-client requirement observed through this boundary. No separate class-unavailable control or custom-output result. |
| Initialize | #15–18 added masks/word moves, conversions, shifts and packed arithmetic. Final build 110,074 starts / 292 stubs versus initial 110,073 / 361. `Initialize(512,4,0,NULL)` entered a stub for `0x183f4090`, first unsupported instruction `0x183f57e8 andnps`. No Initialize return. |
| Counts | 303 HeapAlloc, 162 InitializeCriticalSectionEx, 120/120 Enter/LeaveCriticalSection, 10 LoadLibraryExW, 20 GetProcAddress, 14 FLS calls (4 alloc, 4 set, 6 get). No CreateThread, semaphore, dynamic TLS, RaiseException, RtlUnwind, unregister or CoUninitialize hits. Counts describe thunks reached before the stop, not guest-to-guest calls or proof these services are unnecessary. |

**Do not infer branch execution from a lift failure.** `engine/build.swift` replaces an entire failed function. `insns_fmod.txt` shows `0x183f4090` compares `[0x184a193c]` with 2, branches to `0x183f57d0` or jumps to `0x183f5610`. The latter contains `cvtps2dq` at `0x183f565d`; the former contains `andnps`. Both can block generation even if only one executes. Record the selected branch and conversion operands on the first successful lift. The decreasing global stub count does not bound time to init.

## Fix the S1 measuring instrument first

The primitive-18 `runtime/main.c:172–215` probe would fail **after** a successful init. I checked the pinned Core export table (`a15cdfb5…`): **`FMOD_System_GetDSPClock` does not exist**. Calling its zero address is a harness error. The two output pointers also overlap and the 32-bit halves are reversed. `ok` is set before the update, clock and release results are validated.

1. Resolve and validate every required export before calling it. After init call `FMOD_System_GetMasterChannelGroup` (`0x183a9230`) with `{core, outGroup32}`. Require success and a non-null guest group. Use `FMOD_ChannelGroup_GetDSPClock` (`0x183a6190`) with `{group, outClock64, 0}` as in `poc/fmod-engine/dualprobe.c:222–256` and `fmod.h:399`. Read `rd64(outClock64)`; optional parent needs a **second** eight-byte slot, not `+4`. Allocate in guest memory; never use a host pointer.
2. Fail on bad version, failed selection or any unchecked result. Read back `FMOD_System_GetOutput` after init (expect 4), software format and DSP buffer size. Record the return from every Studio update, clock read and Studio release. Preserve first failure even if cleanup succeeds. Report `init_return`, `clock_pass` and `shutdown_pass` separately; set process success only after all three.
3. Record initial master clock, each of 64 updates, and two reads bracketing a 100 ms no-update pause after settling. Require nondecreasing values and net positive advancement tied to updates. Check ordering **before** unsigned subtraction. Compare deltas with measured block length and rate; don't assume one block per call. A stalled silent master is inconclusive: test a known active source or metering under the same flags before declaring a scheduling failure. A free-running clock requires checking actual output and update ownership. Do not drive Core and Studio simultaneously.

## COM disposition and WP2 hardening

`0x183a2b52`: `CoCreateInstance` returned `CO_E_NOTINITIALIZED` (`0x800401f0`); the shim clears `*ppv` before failure. `0x183a2b63`: `CoInitializeEx(NULL,2)` returned `S_OK`. **2 is `COINIT_APARTMENTTHREADED` (STA); MTA is 0.** `0x183a2b80`: retry succeeded for the expected enumerator and IID, context `0x17`. Slot 6 at `0x183a2bd5` accepted a client. This is the predicted retry, not a test of class-unavailable behavior after apartment setup. Keep the no-device contract: no invented live endpoints or synthetic device changes.

**Before S2 qualification** (`runtime/ole32.c`, `kernel32.c`, `proc.c`, `thread.c`):

- Replace the unsynchronized process-global `APTS[64]` keyed by transient `CPU *` with guest-thread-owned state, reset on teardown. Test first init `S_OK`, compatible repeats `S_FALSE` with balanced uninit, incompatible mode `RPC_E_CHANGED_MODE` without increment, and isolation across two thread lifetimes. Trace caller TID and apartment through release. Don't add an unrequested `CoUninitialize` on FMOD's behalf; distinguish an outstanding apartment until thread exit from depth that grows each cycle.
- Verify slot 7 unregisters the **same** client before final Release. The current single slot silently overwrites clients and reports success on a mismatch. Record unexpected second registrations/unregisters, keep client ownership with FMOD, serialize shared state/refcounts, and reclaim object/vtable on last release and partial allocation failure. Test QI identity and balanced references. Require three create/release cycles with no stale client or growth. If only one client is observed, no general notification dispatcher is warranted.
- Keep slots 3–5 as traced negative probes, not complete Windows semantics. A missing default endpoint is different from successfully enumerating an empty collection. If exercised, record the actual HRESULT branch and supply only the required behavior. Reopen the COM gate if updates, bank load, teardown or custom output need a real endpoint, cross-apartment delivery, or `IAudioClient`. A tolerated failed query is not a kill.
- Attach used FLS, not proof of static TLS. `proc.c` still sets up only the exe template. Before running new guest workers give each image its own index and per-thread block; stop at the first null callback. **Dynamic Tls* uses `TEB_TLS_SLOTS`, not the static `TEB_TLS_POINTER` vector** suggested in the early scratch table. The current FLS map also keys on `CPU *`, ignores cleanup callbacks and never reclaims slots. Track allocated indices, guest cleanup and reuse; prove no inherited values on thread recreation. If a worker is reached, require attach/exit, wait and join traces before accepting a threaded result. No need to implement unused Windows services in advance.

## WP7 ruling: fix rounding now

Allow diagnostic bring-up while correcting the lifter, but **do not count an init pass as qualified until rerun with correct conversions**. This is not just an audible-quality issue. A one-integer difference can change range reduction, table indices or coefficients during setup. No evidence yet that the bad conversion executed. The primitive-18 `engine/lift.swift:868–891` maps both choices to truncation for packed single and double. `runtime/cpu.h:82–87` also needs a boundary check: exactly `-2147483649.0` slips through the double helper to an out-of-range C cast.

**Implementation order, driven by the next executed function:**

1. Complete `andnps/andnpd = (~old_dst) & src`, `andps/andpd` and OR siblings as bitwise operations. Snapshot operands for aliasing; test identical operands, sign masks and NaN payloads. The branch was already being edited during review; require a rebuilt witness.
2. Add guest-CPU MXCSR reset `0x1f80`, `stmxcsr/ldmxcsr` and shared conversion helpers together. Keep x87 control separate. Check reserved bits; honor DAZ for supported subnormal inputs. Never mutate process-wide rounding state. `CVTPS2DQ/CVTPD2DQ` and `CVTSS2SI/CVTSD2SI` use bits 13–14: 00 nearest ties-to-even, 01 floor, 10 ceil, 11 truncate. `CVTT*` always truncates. Round in a sufficiently wide FP type **before** checking signed range and casting. For masked invalid (NaN, infinity, rounded result outside `[-2147483648,2147483647]`) return `0x80000000` and set invalid; exact INT_MIN has the same bits without invalid. Accumulate inexact for valid changed values; preserve sticky flags across lanes. Stop explicitly on an unsupported unmasked exception. FTZ concerns tiny FP results, not integer conversion.
3. Keep four single lanes or two double lanes with upper 64 bits cleared for packed double-to-dword. Read only the specified memory width (`CVTPS2PD`/`CVTDQ2PD` consume 64 bits, not a blanket `src128` load). Respect RC for inexact int-to-single and double-to-single narrowing. Test emitted Swift-lifted code, not only helpers: `[1.5,2.5,-1.5,-2.5]` → nearest `[2,2,-2,-2]`, trunc `[1,2,-1,-2]`; also test directed modes, signed zero, halfway neighbors, both limits, NaNs, infinities, aliasing and flags.
4. Then `minss/maxss` (second operand on unordered/equal including signed zeros), `sqrtss`, `cvtsi2ss/cvtss2si`, `pshuflw/pshufhw` as decoded, `movlhps/movhlps/movlps`. Preserve scalar high lanes and memory widths. Don't conflate MMX `pshufw` with XMM `pshuflw`. Rebuild after each reached family, invalidate discovery/regsum/memory-order caches on decoder changes, bump lift cache version on emission changes. Verify the same inputs under full register sync and no inline caches once the regular build advances.

## Remaining risks and cheapest pre-audible tests

| Rank | Risk | Decisive next evidence |
|---|---|---|
| 1 | Required instruction semantics or missing generated targets | Log first stub/function, failing instruction, indirect call site/target and phase. Compare normal vs `--sync full --ic none` on the same memory-bank start/update/release. A bounded SSE family is work, not a kill. Pause for an irreducible target gap, required unsupported wide/extended math or reproducible numeric divergence after differential tests. |
| 2 | Guest worker, TLS/FLS, waits and clock ownership | Trace `CreateThread`, waits, semaphore counts, TID, FLS cleanup and shutdown with a no-progress watchdog. Compare idle NRT, an active one-shot and repeated release. Pause for reproducible deadlock, slot reuse corruption or orphan callbacks. NRT acceptance does not prove threadless mixing. |
| 3 | Required SEH/unwinding | Enable first-hit logging before lazy thunk resolution for `RaiseException`, `RtlUnwind`, filter registration/dispatch and CRT termination. Run valid memory bank → event create/start/update/stop/release and separate missing-event/invalid-bank controls. Record code, return VA, TID, `fs:[0]` and required resume point. Ordinary error returns or filter registration are fine; mandatory recovery across lifted frames stops this route. |

COM moves below these three on current evidence. Custom-null registration/selection remains a separate pre-AUHAL test; it is not necessary to diagnose this NRT stop.

## Budget and next decision

Agent-hours, cumulative from completed S0. Keep [Pass 62](AUDIO-PASS-62-LIFTED-FMOD-IMPLEMENTATION-MAP.md)'s end-to-end envelope. Separate a first API return from a usable silent engine. The ~2 h credit is a planning allowance inside S1, not measured elapsed time or a reason to reduce the untested worker budget.

| Boundary | Cumulative | Decision |
|---|---:|---|
| First `Initialize` return | 10–24 h | Plan **2–6 further hours** for the probe and next reached math families if no new worker/service dependency. A nonzero return is diagnostic only. |
| Qualified S1 | 18–44 h | Three fresh processes: init zero, NRT readback, checked clock/update behavior, clean release/worker exit and reverse detach. Include corrected conversions and COM lifetime evidence. |
| S2 silent event | 30–70 h | Memory-bank singleton, confirmed sample progression and nonzero meter against silence; no unresolved mandatory EH. |
| S3 first AUHAL audible | 46–108 h | Verified output ownership, listener-confirmed event, stable queue and restart. |
| S4 playable option | 84–200+ h | File streaming, selective binding, settings/fallback and clean-install gates still apply. |

**Successor: conditional continue, not an open-ended opcode sweep.** After the authorized tranche, if S1 is green, spend the first **4–8 h of S2** on `LoadBankMemory` copy mode, strings/master/dependencies and `event:/animals/boss_centipede/close_mouth`, with the three traces above. Prepare inputs and build the event harness now; never submit bank calls to an uninitialized system. If init returns zero but the idle master stalls, allow that one active-event diagnostic in the same probe, not S2 acceptance. If only a named, reproducible S1 blocker remains, use one **up-to-4 h** targeted correction and retest instead. Pause expansion for a structural kill, a second tranche without phase progress, or an untrustworthy clock/teardown result. Return the first failing phase and evidence to engineering; no owner-level primitive-count decision is needed.
