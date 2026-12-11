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

Status 2026-12-11: the targeted shim lives on poc/metal (gate green, pushed); the visual smoke
test PASSed (menu and world textures, seams, geometry clean on the hardcoded binary).
Supersampling via internal_size is a recorded dead end; the frame is CPU-bound, not GPU-bound.
Six bench-verified CPU optimizations are hardcoded (e37ec47), and GLECTX plus MTL_STGSPEC sit
behind default-off flags with a live A/B in progress. Host GL stays as the tested fallback behind
NOITAFORGE_GL=gl; backend choice persists in settings and the launcher exports it. Full ledger:
docs/METAL-POC.md.

## Queued, in order

### 1. Hard audio phase, hardest bits first
EVIS / parameter-sheet resolution, music-beat sync, a trace corpus from live sessions, and reading
fmodstudio.dll's chunk deserializers for exact field offsets. The playbook and the review #2
corrections are in ROADMAP's hard-audio section. Live game tests as needed: audio has to sound in
the real game, not just in nfplay. Multi-session by nature (the POC scoped the full engine at
3-6+ months); each run reports what it achieved. Inputs: poc/fmod-engine/FINDINGS.md,
docs/ROADMAP.md.
Status 2026-12-11: done through pass 11 and merged into main (poc/audio2 fast-forward at 83413c2).
The native backend is the shipped default (NOITAFORGE_AUDIO unset = native, =fmod opt-in fallback)
and was live-verified against the FMOD oracle (menu beats 92/92 identical, scatterer children,
key22-gated ambience, cast pair). Remaining gaps are documented in docs/AUDIO-POC.md: static bus
chains, per-voice send routing, per-bus summing stage, SPIB u_a/gate39 semantics.

### 2. Steam save sync: live end-to-end validation, then docs
Snapshot the saves first. Then the live test: start a game session, save and exit, push with
`tools/noitaforge.sh cloud sync`, confirm the cloud holds the save, simulate a fresh machine by
pulling into an empty dir, confirm a byte-identical restore. Update the docs to confirm the
validated flow. Also write the Windows save transfer note: Mac and Windows AutoCloud storage are
separate and platform-gated, so pre-existing Windows saves need a one-time transfer (log into the
same account on a Windows machine, let AutoCloud download, copy the save dir over, then NoitaForge
sync carries them from there). Inputs: ROADMAP item 5, docs/DEVELOPMENT.md.
Status 2026-12-11: the Windows save transfer note has landed (docs/DEVELOPMENT.md, "Windows save
transfer (one-time)" subsection under Steam integration); live end-to-end validation is still
queued and remains this item's core.

### 3. Mod / dev kit
Fold the roadmap's dev-mode ideas into one kit: a live Lua bridge (console, REPL/hot-reload,
telemetry into the running lua_State), a .wak asset workbench with a sprite/animation previewer,
and whatever the mod CLI story still needs. Scope against ROADMAP before building.
Status 2026-12-11: scope done (build/modkit-scope.md in the main worktree, untracked). Ranking:
the native mod-cli port first (parity-oracled, unblocks the kit), then the live Lua bridge MVP
(guest-driven poll, file queue, behind NOITAFORGE_LUA_BRIDGE), then the .wak workbench (census
gate first, read-only). M1 (mod CLI) landed on poc/modkit and merged into main: parity 63/63
against the sh oracle (it caught a real CRLF grapheme bug in the port), sh tool retired,
selftest 12/12 native-driven. M2/M3 (Lua bridge host tests, then the runtime behind
NOITAFORGE_LUA_BRIDGE) start on poc/lua.

### 4. GUI app expansion
Grow the setup/management app around the new tools as they land: cloud sync controls, save
manager, audio backend switch, later a bench view. Native SwiftUI, matching the existing app.
Status 2026-12-11: the audio backend switch landed (Backends card in the setup window; the native
option unlocked with the audio merge, FMOD made an optional setup step). Cloud sync controls,
save manager and the bench view remain.

### 5. Perf bench runner with stored evals
Build on runtime/bench.c: run benchmarks, store every run (version, date, machine), and diff
across runs so regressions are visible and reviewable. Results stay outside the repo.

### 6. Engine native upgrades: survey
Audit the remaining HLE surface in runtime/ (kernel32, user32, ws2_32, wininet and friends) for
native replacement candidates, plus the parked ideas (host-memory offload, symbolicated crash
diagnostics). Rank by value and risk; report with a recommendation per item; implement only what
the survey justifies.
Status 2026-12-11: survey done (build/hle-survey.md, untracked). Nothing structural to implement:
every import the measured sessions call is answered by a real implementation, and symbolicated
crash diagnostics already merged. The one implement-now item landed (the six stale libm entries
dropped from the envtest gap ledger). The 62 zero-call unregistered imports stay deferred until
the crash reporter names one; host-memory offload and the kernel32 watchdog cluster stay parked.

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
- Steam save sync implemented and committed (12fd249); live validation is queued item 2.
- FMOD replacement POC complete and committed (dbe1df2).
- v0.1.1 released (tag at d19d460).