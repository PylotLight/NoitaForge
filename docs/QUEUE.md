# Work queue

The running order for autonomous work. One agent at a time; the next fires when the current one
reports. Statuses here update as work lands. Deeper scope lives in docs/ROADMAP.md; this file is
what to pick up next. If a session is lost, start from this file.

Updated 2026-12-11.

Standing directive: no new sh scripts. All new tooling is native: Swift for user-facing tools and
harnesses, C for runtime pieces. Legacy scripts are retired by queued item 7, and any item below
that introduces tooling builds it natively from the start. Commit style: short subjects under 72
chars, one logical change per commit, from this commit onward; the full standard lands with queued
item 8.

## Running

### Metal rendering backend
Measure the game's real GL surface first, then choose: a targeted GL-to-Metal shim (preferred if
the surface is small) or ANGLE. Host GL stays as a tested fallback behind an env switch. Verified
by screenshots against the real game plus the gate.

Status 2026-12-11: measurement done (docs/GL-SURFACE.md); the targeted shim is implemented and in
active fix passes. The fix passes (H1/H2/H3/scissor/generator-guard, addenda 10-12 for post-chain
white, clears and the RT flip, addendum 14 for FF texture-unit binding, the 377-frame star
flicker and per-texture sampler params) are committed on branch poc/metal; the blend-on menu
matches the GL reference full-res and in-world captures are recognisable, upright and seam-free.
Current frontier: the flicker's environmental verdict was retracted by the owner (Finder
irrelevant; per-present round live); perf items 2-3 landed (addendum 17) with item 4 deferred on
measurement; carryovers closed on census; fbo290/293 retired; remaining translator work is the
SubQ latents and the tex_upload subimage latent. Full ledger: docs/METAL-POC.md. Branch plan (executed): main is rolled back to the pre-WIP parent 595df68 with
only the generic commits cherry-picked; all Metal-only work stays on poc/metal. Done this week
(Qwen tooling/doc items): commit style guide (docs/COMMIT_STYLE.md), tooling inventory
(docs/TOOLING-INVENTORY.md), Windows transfer note (docs/DEVELOPMENT.md), gen_gl.py guard parity,
gate envtest/sdltest compile+link (tools/gl_metal_stubs.c), GL-SURFACE corrections, capture
hardening (tools/screenshot.sh, build/glmeasure/drive.sh).

## Queued, in order

### 1. Hard audio phase, hardest bits first
EVIS / parameter-sheet resolution, music-beat sync, a trace corpus from live sessions, and reading
fmodstudio.dll's chunk deserializers for exact field offsets. The playbook and the review #2
corrections are in ROADMAP's hard-audio section. Live game tests as needed: audio has to sound in
the real game, not just in nfplay. Multi-session by nature (the POC scoped the full engine at
3-6+ months); each run reports what it achieved. Inputs: poc/fmod-engine/FINDINGS.md,
docs/ROADMAP.md.
Status 2026-12-11: pass 1 done (7 commits on poc/audio, pushed): DLL deserializers read, exact
layouts byte-exact across all 25 banks, EVIS resolved for all 76, beat sync verified live (menu
122 BPM, oracle 110 BPM), oracle dumps 987 events, env-gated session tracing live. Blocker:
scripted clicks do not leave the menu on the host-GL build; click delivery goes to the engine lane
(feat/engine-fixes). Pass 2 done (8 commits, pushed): TRNB 541 and CTRL/CURV 2,418 byte-exact,
BEFB type 27 = FMOD DSP PAN, bus handles cached (99.7% of FMOD traffic absorbed, fmodtest 50/50),
resolver 100% params/snapshots and 99.19% lengths vs oracle, beat engine exact at 90-122 BPM.
Pass 3 done (6 commits, pushed): resolver 100% on params, lengths, snapshots and min/max
(987/987; min/max from the slot-4 MBUS PAN last-wins rule), MODB 956/956 byte-exact, beat engine
C prototype exact against 84 callbacks, setter discipline at the FmodApi boundary (fmodtest 50/50).
Pass 4 done (6 commits, pushed): parameter hash solved (SpookyHash short path via 0x100b7c40; 48/48
params and all oracle IDs match), EVTB slot 3 = IBSB (998/998), SEFF/SNAP/MAP/SCEF byte-exact, TLNB
split pinned (a1 recreate vs a2 reschedule), native backend skeleton live (NOITAFORGE_AUDIO=native;
fmodtest 50/50, host smoke 23/23, coalmine beats byte-identical to the C engine).
Pass 5 done (6 commits, pushed): C FSB5+Vorbis decoder verified vs oracle (<=1-2 LSB; click
bit-exact; 29/29 ui.bank sweep), sample playback in the native backend with an AUHAL device run
and audible menu beats; MODB vtables pinned (slot 6 eval = AHDSR phase machines); directional
seek and automatic Distance implemented; no global parameters exist in Noita; nested beats via
slot-2 GUID; native C FEV walk landed (engine link fix). Pass 6 done (8 commits, pushed): C
bank-parser ported record-for-record (0 mismatches vs the Python generator, 5,818 records; native
load without TSV), MODB factory + slot 7 pinned, per-event bus gains 956/956 with mixer gain,
voice cap + backward-seek resync (two real bugs caught and fixed), EVIB/SNAP keys accepted as
bank-stored triples permanently. Pass 7 done (4 commits, pushed): modulator attachment, float copy
and dispatcher pinned and implemented (AHDSR, bus + clip CTRL/CURV controllers, snapshot sends);
live menu diff beats identical 92/92; fx_underwater anomaly closed as first-update clock catch-up.
Pass 8: merge origin/main (click fix) then scenarios 2-5, the missing callbacks, pitch/rate,
effect-chain sends, GBUS AHDSR and the music_duck oracle check.

### 2. Steam save sync: live end-to-end validation, then docs
Snapshot the saves first. Then the live test: start a game session, save and exit, push with
`tools/noitaforge.sh cloud sync`, confirm the cloud holds the save, simulate a fresh machine by
pulling into an empty dir, confirm a byte-identical restore. Update the docs to confirm the
validated flow. Also write the Windows save transfer note: Mac and Windows AutoCloud storage are
separate and platform-gated, so pre-existing Windows saves need a one-time transfer (log into the
same account on a Windows machine, let AutoCloud download, copy the save dir over, then NoitaForge
sync carries them from there). Inputs: ROADMAP item 5, docs/DEVELOPMENT.md.
Status 2026-12-11: the Windows save transfer note has landed (docs/DEVELOPMENT.md, "Windows save
transfer (one-time)" subsection under Steam integration). Live end-to-end validation done with a
logged-in client: test passed, 65 files (1.1 MB) uploaded, pulled into an empty dir, byte-identical
by diff -rq; snapshot kept as pre-cloud-live-validation. Item complete.

### 3. Mod / dev kit
Fold the roadmap's dev-mode ideas into one kit: a live Lua bridge (console, REPL/hot-reload,
telemetry into the running lua_State), a .wak asset workbench with a sprite/animation previewer,
and whatever the mod CLI story still needs. Scope against ROADMAP before building.
Status 2026-12-11: scoped (docs/MOD-KIT.md): bridge-first build order (slice 1a registry +
telemetry ring + dev preload + read-only console verbs, then inspect-over-hook, then .wak
list/extract, verification pass, previewer, eval/reload last); the mod CLI stays a frozen verb
contract for item 7's parity migration; owner adopted the recommended defaults for the seven
open questions (socket transport, read-only before eval, out-of-process reload first,
container-only .wak until verified, existing build targets, PNG/GIF before GUI, host API growth
waits). Slice 1a landed (registry, ring, dev preload, socket server, Swift client; 73 luatest
checks; live-run evidence in build/glmeasure/review-team/modkit-1a/); slice 1b (read-only inspect
over the VM hook) next.

### 4. GUI app expansion
Grow the setup/management app around the new tools as they land: cloud sync controls, save
manager, audio backend switch, later a bench view. Native SwiftUI, matching the existing app.
Status 2026-12-11: backend switch landed (Backends card in the setup window, settings file,
launcher export; graphics toggle verified end-to-end metal vs gl; audio native option gated
until the merge). Known defect: the setup window pins 380pt wide (SetupApp.swift targetW) and
the card 340, so the "Metal (experimental)" / "Native (experimental)" segment labels clip;
widen the window or the card with the next GUI pass. Cloud sync controls, save manager and
bench view still queued.

### 5. Perf bench runner with stored evals
Build on runtime/bench.c: run benchmarks, store every run (version, date, machine), and diff
across runs so regressions are visible and reviewable. Results stay outside the repo.

### 6. Engine native upgrades: survey
Audit the remaining HLE surface in runtime/ (kernel32, user32, ws2_32, wininet and friends) for
native replacement candidates, plus the parked ideas (host-memory offload, symbolicated crash
diagnostics). Rank by value and risk; report with a recommendation per item; implement only what
the survey justifies.
Status 2026-12-11: survey done (docs/ENGINE-SURVEY.md): ranked implement list plus four confirmed
silent bugs (ws2_32 ordinal imports unreachable by the name-registered stubs, FindNextChangeNotification
name mismatch, __crtSetUnhandledExceptionFilter accepted-and-dropped, timeBeginPeriod no-op). A
fix lane in worktree noitaforge-engine (branch feat/engine-fixes) implemented the top items:
symbolicated crash diagnostics, the thunk-name landmines with env-test ordinal cases, the msvcr120
terminal cluster, plus the difftest x87 seed-10125 timeout at 0xda6610. Status: all four landed
on feat/engine-fixes (7 commits, pushed): the x87 timeout diagnosed as a transient host stall
(constant-time guest fn, clean same-seed replay, 13.6 ms median vs the 10 s cap); crash.c
reporters for guest faults and honest exits (LAUNCHER-only; two real bugs caught and fixed en
route); FindNextChangeNotification alias plus ws2_32 ordinals with a full import-table scan and
KNOWN_MISS ledger in envtest (288 checks); msvcr120 terminal cluster exits 14 with named reports.
Full gate green in the worktree; feat/engine-fixes fast-forward merged to main (2a1469b) plus the
runtime README line (4fc9cb9), pushed. The parked ideas have no written spec and host-memory
offload looks mostly realized; confirm intent before building those.

### 7. Native tooling migration: retire the sh scripts
The standing directive (no new sh scripts) applies to everything above; this item retires what
already exists. Inventory tools/*.sh, migrate user-facing entry points first (the noitaforge.sh
CLI and its verbs, mod-cli.sh, save-snapshot.sh, screenshot.sh, steam-sync.sh), then the build
and dev harnesses (check.sh, perfbench.sh, perfprof.sh, pgo.sh, build_*.sh, package_app.sh,
make_dmg.sh and the rest). Swift precedent exists (launcher.swift, wizard.swift, setup_gui).
Rules: each migration keeps behavior identical, proven by running both and diffing outputs; the
script is deleted only when its replacement is proven; the user-facing entry point stays equally
ergonomic (one native command, same verbs); docs and README references update as scripts go away.
Status 2026-12-11: the inventory deliverable exists (docs/TOOLING-INVENTORY.md: all 26 scripts,
categories, references, proposed migration order). Interim fix landed: tools/screenshot.sh
window-capture selection hardened to pid + largest area (title filtering breaks under Screen
Recording redaction; build/glmeasure/drive.sh likewise). Migrations themselves not started.

### 8. Commit style guide, then history cleanup (unblocked)
The current history is the problem: 252 commits, 185 subjects over 72 chars, 126 over 100, worst
1,023 chars. Deliverables, in order:
1. docs/COMMIT_STYLE.md, modeled on the LibreChat history the user pointed at
   (github.com/LibreChat-AI/LibreChat): emoji + type prefix (feat, fix, test, docs, chore,
   refactor, perf, build), one title-case sentence as the subject, hard cap around 72 chars, no
   paragraph subjects; optional body wrapped at 72 chars, bullets for lists; one logical change
   per commit. No PR numbers; we have no PR workflow.
2. Enforcement: every commit from here on follows it, including every dispatched agent (add it to
   the brief template).
3. History cleanup, unblocked 2026-12-10: the user relaxed the never-re-tag rule (re-tagging is
   fine when cleanup or a bug fix needs it), and the unused tags are already gone (v0.1, v0.1.2,
   v0.1.3 were local-only and never pushed; deleted). v0.1.0 and v0.1.1 stay: they carry the
   published releases, and the cask pins the v0.1.1 DMG sha, which a git rewrite cannot change.
   Protocol: back up first (push a history-backup branch), dry-run the rewrite on a mirror clone,
   default to a message-only rewrite (same commits, same order, subjects per the guide; squashes
   only if clearly safe and reported), re-point the two release tags, force-push, then verify the
   release pages, DMG assets, and cask still resolve.
   Status 2026-12-11: deliverable 1 is drafted, uncommitted (docs/COMMIT_STYLE.md exists);
   deliverable 2's enforcement line is live in agent briefs. History cleanup (deliverable 3)
   stays later, after the Metal branch settles.

## Done recently
- Scripted click delivery fixed and merged to main (411d235): the sscanf action class lacked
  digits so coordinate clicks never parsed on main builds; the gate's launcher step now asserts
  delivery; runbook carries the pristine-save dialog caveat.
- Steam save sync implemented and committed (12fd249); live validation is queued item 2.
- FMOD replacement POC complete and committed (dbe1df2).
- v0.1.1 released (tag at d19d460).