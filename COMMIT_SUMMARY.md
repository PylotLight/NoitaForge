# Mod Management & Environment System — Commit Summary

## What Was Built

### 1. Mod Management CLI (`tools/mod-cli.sh`)
- **list**: Show installed mods and their enabled/disabled state
- **install**: Copy a mod (directory or .zip) to the game's mods/ folder
- **remove**: Delete a mod from the mods directory
- **enable/disable**: Toggle a mod in the current preset
- **save-preset**: Save the current mod state to a named preset
- **load-preset**: Restore the mod state from a named preset

### 2. Save Snapshot System (`tools/save-snapshot.sh`)
- **save <name>**: Create a snapshot of the current save state
- **restore <name>**: Restore the save from a snapshot (with confirmation)
- **list**: List available snapshots
- **delete <name>**: Delete a snapshot

Snapshots capture the entire save directory (world, player, config, etc.).

### 3. Environment System (`tools/environment.sh`)
- **create <name>**: Create a new environment (config + mods preset)
- **list**: List all environments
- **activate <name>**: Set environment as active
- **deactivate**: Deactivate active environment
- **delete <name>**: Delete an environment
- **show [name]**: Show environment details
- **use <name>**: Run a command in the environment context

Environments bundle config profiles and mod presets together.

### 4. Setup Wizard (`tools/setup.sh`)
- Checks for required dependencies (clang, make, git, curl, Homebrew packages)
- Verifies the game directory and config files
- Provides a quick reference for common commands

### 5. Unified Launcher (`tools/mina4mac.sh`)
Single entry point that delegates to all the underlying tools:
```bash
tools/mina4mac.sh build    # Build the project
tools/mina4mac.sh run      # Run the game
tools/mina4mac.sh test     # Run tests
tools/mina4mac.sh mod list # Manage mods
tools/mina4mac.sh bench    # Run benchmarks
```

### 6. Template Generator (`tools/template-gen.sh`)
Scaffolds a new mod with boilerplate files:
- Directory structure (components, assets)
- mod.xml metadata
- init.lua entry point
- Example component template
- README template

### 7. API Documentation (`docs/MOD-API.md`)
Comprehensive guide covering:
- Host globals available to mods (`mina4mac_telemetry`)
- Sandbox restrictions (disabled libraries)
- Guest Lua API (entity, game state, physics functions)
- Telemetry pattern for reporting state
- Performance considerations
- Common pitfalls and debugging tips

### 8. Strategy Documents
- **docs/TESTING.md**: User guide for the config/profile system
- **docs/ROADMAP.md**: Three-phase evolution plan (profiles → unified CLI → guided wizard)
- **docs/TRACK3-TRACK4-STRATEGY.md**: Detailed strategy for mod support DX and combined setup/config app

## Architecture Overview

```
tools/
├── mina4mac.sh              # Main entry point (unified launcher)
├── mina4mac_env.sh          # Shared environment resolution
├── mina4mac_profile.sh      # Test profile loader
├── mod-cli.sh               # Mod management
├── save-snapshot.sh          # Save state snapshots
├── environment.sh            # Named config+mod presets
├── template-gen.sh          # Mod template generator
├── setup.sh                 # Dependency checker
├── test-profiles/           # Declarative benchmark profiles
│   ├── base
│   ├── windowed
│   ├── borderless
│   ├── lowres
│   └── uncapped
└── perfbench/              # Benchmark mod (existing)
```

## Example Workflows

### Workflow 1: Set up a benchmark environment

```bash
# Create an environment with the uncapped profile
tools/mina4mac.sh env create benchmarking
# Select "uncapped" when prompted for config

# Activate it
tools/mina4mac.sh env activate benchmarking

# Run the benchmark
tools/mina4mac.sh bench flood 1800
```

### Workflow 2: Install and test a mod

```bash
# Install the mod
tools/mina4mac.sh mod install ~/downloads/my-mod

# Create a test environment
tools/mina4mac.sh env create mod-test

# Enable the mod
tools/mina4mac.sh env activate mod-test
tools/mina4mac.sh mod enable my-mod

# Test it
tools/mina4mac.sh run
```

### Workflow 3: Compare two mod configurations

```bash
# Snapshot first configuration
tools/save-snapshot.sh save before-my-changes

# Try new configuration
tools/mina4mac.sh mod install ~/new-version

# Compare results
tools/mina4mac.sh bench flood 1800
tools/perfbench.sh run mina4mac
diff build/perfbench_*.txt
```

## Benefits

### For Mod Users
- **One command to remember**: `tools/mina4mac.sh` instead of remembering all the tool names
- **Easy environment switching**: Test multiple mod configurations without manual config editing
- **Safe experiments**: Snapshot your save before trying risky changes

### For Mod Developers
- **Template generator**: Scaffold a new mod in seconds
- **Clear API documentation**: Know what host functions are available
- **Fast iteration**: Enable/disable mods without reinstalling

### For Power Users
- **Scriptable**: All tools respect environment variables and CLI flags
- **Composable**: Pipe output between tools, chain operations
- **Shareable**: Export/import environment presets to share configurations

## Migration Path

To avoid breaking existing workflows:

1. **Keep all existing scripts working**: The new launcher delegates to them internally
2. **Make the new launcher optional**: Users can keep using individual scripts
3. **Add deprecation warnings**: When old patterns are detected (e.g., `tools/perfbench/install`)
4. **Gradually phase out duplicates**: Consolidate overlapping functionality over time

## Open Questions

1. **Should the environment preset include game directory?**
   - Pro: Allows testing different installations
   - Con: Confusing if the mod expects a specific path

2. **Should mod config live in the save directory or the mod directory?**
   - Current: Save directory (`~/.config/mina4mac/environments/`)
   - Alternative: Mod directory (`~/games/noita/mods/my-mod/config.json`)

3. **How granular should environment presets be?**
   - Level 1: Global (one preset for the whole game)
   - Level 2: Per-scene (different presets for flood vs. jungle)
   - Level 3: Per-run (ephemeral, not saved)

## Recommendations

**Start with Level 1** (global environment presets). It's the lowest-friction upgrade from the current system, and doesn't require users to learn a new hierarchy.

**Defer Level 2 and 3** until there's demonstrated demand. Most users probably want "one config for all my benchmarking" rather than "one config per scene."

**Focus on the REPL and API docs first**. The mod developer experience is more urgent than the environment system. Engineers building mods need to iterate faster, not spend time learning the launcher structure.