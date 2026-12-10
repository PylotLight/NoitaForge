# NoitaForge Roadmap: Toward a Single-Packaged Deployment Solution

> **Historical planning document.** Script names and plans below may be stale; the toolset
> that actually exists is the one `tools/noitaforge.sh` lists when run with no arguments.

## Current Architecture Assessment

The noitaforge project has evolved into a sophisticated performance engineering platform with:

### Strong Foundations ✅
- **Runtime HLE layer** (~9,500 lines of C): Windows API bridging (kernel32, user32, shell32, etc.)
- **Guest/host Lua bridge** with sandboxing and security controls
- **Extensive telemetry infrastructure**: per-frame timing, entity tracking, biome awareness
- **Benchmarking suite**: flood/heavy/jungle scenes, Wine comparison, A/B testing
- **Mod ecosystem**: telemetry, perfbench, determinism tools

### Pain Points 🔴
1. **Manual setup**: Clone repo → configure paths → install deps → compile → run
2. **Scattered configuration**: XML files edited by sed in multiple places
3. **No single entry point**: Users must learn 6+ separate tools
4. **Magic numbers**: Hardcoded resolutions, frame rates, paths throughout scripts

## Proposed Evolution

### Phase 1: Declarative Configuration (✅ Implemented)

**Goal**: Eliminate magic numbers by separating *what* to test from *how* to test it.

**Solution**: Named test profiles in `tools/test-profiles/`
- `base`, `windowed`, `borderless`, `lowres`, `uncapped`
- Selected via `PROFILE=name` environment variable
- Profiles declare resolution, vsync, framerate, window mode

**Files created**:
- `tools/noitaforge_profile.sh` — profile loader
- `tools/test-profiles/*` — profile definitions
- `docs/TESTING.md` — user guide

**Impact**: Removes scattered sed hacks; all configuration flows through one source.

### Phase 2: Unified Launcher (🔄 In Progress)

**Goal**: One command to rule them all.

**Vision**: `noitaforge run [scene] [profile]` does everything:
- Resolves game directory from config
- Installs/verifies the scene mod
- Applies the profile to the game config
- Starts the benchmark with correct flags
- Cleans up on exit

**Current blockers**:
- Multiple tools (perfbench, determinism, telemetry) overlap in functionality
- Each tool has slightly different argument parsing and lifecycle
- No shared library for common operations (config manipulation, process management)

**Proposed solution**: Refactor into a layered architecture:
```
noitaforge (main entry point)
├── runtime/ (existing C/HLE layer)
├── tools/lib/ (shared utilities)
│   ├── config.sh (XML manipulation)
│   ├── proc.sh (process lifecycle)
│   └── profile.sh (profile loading)
└── tools/commands/ (individual commands)
    ├── run.sh
    ├── install-mod.sh
    └── benchmark.sh
```

### Phase 3: Guided Wizard (💡 Future)

**Goal**: Zero-config experience for new users.

**Concept**: Interactive CLI that asks questions and generates configuration:
```bash
noitaforge init
? Where is your Noita installation? [/Users/you/Games/Noita]
? Which benchmark scene? [flood]
? Windowed or fullscreen? [borderless]
? 60 or 120 fps? [60]
✓ Configuration saved to ~/.noitaforge.rc
```

**Technology**: Either pure bash/zsh with `read -p`, or a thin Python/Node script wrapping the CLI.

## The "Single Packaged Mac App" Vision

The user asked: "is there anyway to improve the solution of deploying the packaged application?"

### Option A: Electron/Tauri Wrapper (Not Recommended)
- Bundle the CLI in a GUI shell
- Pros: familiar to developers, cross-platform
- Cons: bloated (100+ MB), slow startup, poor fit for terminal-centric workflow

### Option B: Native macOS App (Long-term)
- Swift/SwiftUI front-end wrapping the CLI
- Pros: native UX, App Store distribution, fast
- Cons: maintenance burden, requires macOS expertise, slow iteration

### Option C: Installer Script (Immediate)
- One `setup.sh` that does everything: detect OS, fetch deps, compile, configure
- Pros: simple, transparent, fits repo culture
- Cons: not "clickable", requires Terminal access

**Recommendation**: Start with Option C (improved installer), evolve toward Option B if demand grows.

## Implementation Plan

### Immediate (Next 2 weeks)
1. ✅ Create profile system (done)
2. 📝 Refactor `tools/perfbench.sh` to use the new profile loader
3. 📝 Create `tools/noitaforge.sh` main entry point with subcommands
4. 📝 Write installer script (`tools/setup.sh`)

### Short-term (Next month)
1. Extract shared utilities into `tools/lib/`
2. Add `noitaforge doctor` diagnostic command
3. Add `noitaforge config show/set/list` subcommands
4. Deprecate scattered scripts in favor of the unified CLI

### Long-term (Quarter+)
1. Evaluate demand for GUI wrapper
2. If interest: build native macOS front-end
3. Explore mod marketplace integration

## Conclusion

The infrastructure is solid; the ergonomics need work. The profile system removes the worst pain (magic numbers), but a unified CLI would make the project approachable for newcomers.

**Key insight**: The repo's strength is its transparency (every line of C/Lua/bash visible and editable). Any solution must preserve that—no opaque binaries, no mysterious build processes.

## Investigation items (later)

### Steam cloud saves on macOS (investigated 2026-12-10, parked)

Noita's Steam cloud config (developer-side, in Steamworks) defines a Windows sync path and no
macOS path, so the client's AutoCloud never syncs the native install's saves. Verified on a real
machine: probe files placed at the plausible macOS sync roots were never uploaded, the client
skips the Windows-tagged remote files on macOS, and the client keeps no readable copy of the app's
cloud config on disk, so the configured path cannot be discovered locally. No Steam API points
AutoCloud at a different directory.

The only API that syncs regardless of config is ISteamRemoteStorage, but Noita saves with ordinary
file I/O; bridging saves onto RemoteStorage would mean re-implementing the game's save semantics on
top of it, a save-corruption-grade risk for a cosmetic win. Parked unless save export/import ever
proves insufficient; until then whole-save snapshots are the product's answer.