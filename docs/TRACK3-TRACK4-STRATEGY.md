# Mod-Support DX and Combined Setup/Config App

> **Historical planning document.** Some of the tools named here were never built, or were
> removed later as broken. The toolset that actually exists is the one `tools/noitaforge.sh`
> lists when run with no arguments; each script's header describes its real interface.

This document outlines the strategy for improving mod developer experience (Track 3) and creating a unified setup/config app (Track 4).

## Track 3: Mod-Support DX

### Goals

Enable rapid iteration on mods without restarting the game, and expose the host API to mod authors.

### Current Infrastructure

**Host Lua Bridge** (`runtime/lua51.c`, 474 lines):
- Injects globals into every Lua state (established pattern: `noitaforge_telemetry` via `add_telemetry()`)
- Mod sandbox enforces security (disables io/os/package/debug/ffi libraries)
- All guest `lua_*` calls cross into host LuaJIT 2.1 (ARM64, JIT on)

**Existing Hooks**:
- `NOITAFORGE_FPS=1` → per-second stderr `[fps]` output with work/cpu metrics
- `NOITAFORGE_FRAMELOG=<file>` → per-frame CSV log with work_ms, cpu_ms, swap_ms
- `tools/telemetry/init.lua` → once-per-second Lua mod reporting biome, position, entity counts

### Proposed Solutions

#### 1. Live Lua REPL Socket

Expose a localhost socket that lets you connect, send Lua commands, and see results:

```lua
-- In mod:
local sock = socket.connect("127.0.0.1", 5555)
sock:send('return EntityCountInRadius(1280, 720, 1024)')
local result = sock:receive('*a')
```

**Implementation Path**:
1. Add a host thread in `runtime/lua51.c` that listens on a Unix socket
2. Route incoming Lua through the guest interpreter
3. Capture stdout/stderr and send back over the socket

**Trade-offs**:
- **Pros**: Enables live debugging, inspection, and experimentation
- **Cons**: Security risk (socket = arbitrary code execution), complexity to maintain

#### 2. Hot Reload for init.lua

Detect changes to the mod's Lua file and reload without restarting:

```lua
-- In mod's init.lua:
local function on_config_change()
    -- Called when config changes
end

dofile('/path/to/mod/config.lua')
```

**Implementation Path**:
1. Watch the mod directory for changes using `inotify` (Linux) or `FSEvents` (macOS)
2. When a change is detected, flush caches and re-run the mod's initialization
3. Call any registered callbacks (e.g., `on_config_change`)

**Trade-offs**:
- **Pros**: Faster iteration cycle, less mental overhead
- **Cons**: Race conditions (what if the mod is mid-execution?), state leakage between reloads

#### 3. Host API Exposure

Expose host functions as Lua globals that mods can call:

```lua
noitaforge_telemetry("my mod: " .. message)  -- Send to [fps] log
noitaforge_log("debug message")              -- Print to stderr
noitaforge_screenshot()                      -- Trigger a screenshot
```

**Already Available**:
- `noitaforge_telemetry(message)` → appends to `[fps]` lines in `~/Library/Logs/noitaforge.log`

**Missing**:
- No way to trigger screenshots programmatically
- No way to read/write game state except through the game's own Lua API
- No way to inject code into the running game

### Recommended First Steps

**Priority 1**: Document the existing API thoroughly. Create `docs/MOD-API.md` that explains:
- What Lua functions are available
- What host globals exist
- How to use the telemetry pattern to emit data

**Priority 2**: Add a minimal REPL for debugging. Not a full socket, but a simple `NOITAFORGE_REPL=1` mode that:
- Pauses the game
- Enters a Lua REPL
- Lets you type commands
- Type `:quit` to resume

**Priority 3**: Create a mod template generator. `tools/new-mod.sh <name>` that scaffolds a new mod with boilerplate.

## Track 4: Combined Setup/Config App

### Goal

One entry point for all noitaforge operations, replacing scattered tools with a unified experience.

### Current State

**Separated Tools**:
- `tools/perfbench.sh` — benchmark harness
- `tools/determinism.sh` — determinism tests
- `tools/telemetry/` — telemetry mod
- `tools/perfbench/` — benchmark scenes
- `tools/setup_steam.sh` — copy Steam API dylib
- `tools/setup_fmod.sh` — copy FMOD libs
- `tools/package_app.sh` — build the app

**Fragmented Config**:
- Game directory: `$NOITAFORGE_GAME_DIR` from env or `.noitaforgerc`
- Save directory: `$NOITAFORGE_SAVE` from env or default
- Mods: enabled/disabled via direct XML editing
- Config: edited via sed by multiple scripts

### Proposed Structure

```
tools/
├── noitaforge.sh              # Main entry point (unified launcher)
├── noitaforge_env.sh          # Shared environment resolution
├── noitaforge_profile.sh      # Test profile loader
├── mod-cli.sh               # Mod management (install/enable/disable)
├── save-snapshot.sh         # Save state snapshots
├── environment.sh            # Named config+mod presets
├── test-profiles/           # Declarative benchmark profiles
│   ├── base
│   ├── windowed
│   ├── borderless
│   ├── lowres
│   └── uncapped
└── setup.sh                 # Dependency checker
```

### Unified Launcher Design

`tools/noitaforge.sh` becomes the single entry point:

```bash
tools/noitaforge.sh build          # Build the project
tools/noitaforge.sh run            # Run the game
tools/noitaforge.sh test           # Run tests
tools/noitaforge.sh mod list      # Manage mods
tools/noitaforge.sh bench [scene] # Run benchmarks
```

Each subcommand delegates to the underlying tool, but hides the complexity.

### Environment Presets

Combine config + mods into named presets:

```bash
tools/noitaforge.sh env create benchmarking
tools/noitaforge.sh env activate benchmarking
tools/noitaforge.sh run
```

An environment stores:
- Config profile (resolution, vsync, framerate, etc.)
- Enabled/disabled mods
- Game directory override

### Benefits

**For End Users**:
- One command to remember
- Consistent experience across all operations
- Easy to share configs (share the environment file)

**For Developers**:
- Less duplication (each tool doesn't need its own arg parser)
- Easier to add new features (extend the launcher)
- Better discoverability (users see `--help` once, not multiple times)

## Implementation Plan

### Phase 1: Foundation (Current)

✅ **Config System**: Declarative test profiles in `tools/test-profiles/`  
✅ **Mod Management**: Basic CLI in `tools/mod-cli.sh`  
✅ **Save Snapshots**: Full save state backup/restore in `tools/save-snapshot.sh`  
✅ **Unified Launcher**: Entry point in `tools/noitaforge.sh`  

### Phase 2: Enhancement

- [ ] **Environment Presets**: Combine config + mods into named presets
- [ ] **Mod API Documentation**: Write `docs/MOD-API.md`
- [ ] **Minimal REPL**: Add `NOITAFORGE_REPL=1` for debugging
- [ ] **Mod Template Generator**: `tools/new-mod.sh` scaffolding

### Phase 3: Advanced Features

- [ ] **Hot Reload**: Watch mod directory and reload on changes
- [ ] **Live Profiling**: Sample a running game without stopping it
- [ ] **Remote Control**: Socket API for external tools to drive the game
- [ ] **Multi-Instance Manager**: Run multiple instances with different configs

## Migration Path

To avoid breaking existing workflows:

1. Keep all existing scripts working (they're sourced internally)
2. Make the new launcher optional (users can keep using individual scripts)
3. Add deprecation warnings when old patterns are detected
4. Gradually phase out duplicates (e.g., consolidate `tools/perfbench/install`)

## Example Workflows

### Workflow 1: Benchmark a Scene

```bash
# Old way (fragmented):
tools/perfbench.sh install noitaforge
sed -i '' 's/vsync="2"/vsync="0"/' ~/Library/Application\ Support/.../config.xml
tools/perfbench.sh run noitaforge

# New way (unified):
tools/noitaforge.sh env create uncapped
tools/noitaforge.sh env activate uncapped
tools/noitaforge.sh bench flood 1800
```

### Workflow 2: Develop a Mod

```bash
# Scaffold a new mod
tools/mod-cli.sh install ~/my-new-mod

# Test it
tools/noitaforge.sh env create mymod-test
tools/noitaforge.sh env activate mymod-test
tools/noitaforge.sh run

# Iterate on the mod (hot reload when available)
vim ~/my-new-mod/init.lua
tools/noitaforge.sh run
```

### Workflow 3: Compare Two Mods

```bash
# Snapshot first setup
tools/noitaforge.sh env create mod-v1
tools/save-snapshot.sh before-update

# Try second setup
tools/noitaforge.sh env create mod-v2
tools/save-snapshot.sh after-update

# Compare results
tools/perfbench.sh run noitaforge  # First
tools/perfbench.sh run noitaforge  # Second
diff build/perfbench_*.txt
```

## Open Questions

1. **Should the environment preset include game directory?**
   - Pro: Allows testing different installations
   - Con: Confusing if the mod expects a specific path

2. **Should mod config live in the save directory or the mod directory?**
   - Current: Save directory (`~/.config/noitaforge/environments/`)
   - Alternative: Mod directory (`~/games/noita/mods/my-mod/config.json`)

3. **How granular should environment presets be?**
   - Level 1: Global (one preset for the whole game)
   - Level 2: Per-scene (different presets for flood vs. jungle)
   - Level 3: Per-run (ephemeral, not saved)

## Recommendations

**Start with Level 1** (global environment presets). It's the lowest-friction upgrade from the current system, and doesn't require users to learn a new hierarchy.

**Defer Level 2 and 3** until there's demonstrated demand. Most users probably want "one config for all my benchmarking" rather than "one config per scene."

**Focus on the REPL and API docs first**. The mod developer experience is more urgent than the environment system. Engineers building mods need to iterate faster, not spend time learning the launcher structure.