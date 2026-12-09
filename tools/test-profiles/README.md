# Test Configuration Profiles

Named presets for benchmark and testing scenarios. Each profile defines window mode, resolution, vsync behavior, and frame limiting for reproducible measurements.

## Available Profiles

### `base`
Standard benchmark configuration. 60fps cap, vsync on, fullscreen.

```bash
PROFILE=base tools/perfbench.sh run noitaforge
```

### `windowed`
Windowed mode at native resolution, 60fps cap. Useful for debugging.

```bash
PROFILE=windowed tools/perfbench.sh run noitaforge
```

### `borderless` *(recommended for bench recordings)*
Borderless windowed mode: native resolution, vsync on, 60fps cap. Looks nicer in recordings and avoids fullscreen switching delays.

```bash
PROFILE=borderless tools/perfbench.sh run noitaforge
```

### `lowres`
Internal resolution 640×360, upscaled. Tests lower-resolution performance.

```bash
PROFILE=lowres tools/perfbench.sh run noitaforge
```

### `uncapped`
Disables vsync, raises framerate limit to 1000. Reveals true frame-production capacity above the panel ceiling. Essential for measuring optimizations that push past 120 Hz.

```bash
PROFILE=uncapped tools/perfbench.sh run noitaforge
```

**Important**: When testing uncapped, the `work_ms` column in the frame log is vsync-independent and shows the actual CPU-side frame cost. The `fps` output (frames ÷ span) will reflect the presented rate, which saturates at the panel refresh when vsync is on.

## Using Custom Profiles

Create a new file in `tools/test-profiles/myprofile.conf`:

```ini
# Display mode: windowed, fullscreen, or borderless
MODE=borderless

# Window dimensions (0 = use desktop resolution)
WIDTH=0
HEIGHT=0

# Internal render resolution (0 = match output)
INTERNAL_W=0
INTERNAL_H=0

# Vsync: 0=off, 1=on, 2=adaptive (may not be supported everywhere)
VSYNC=1

# Frame limiter: 0=max, 30/60/120/144/240/1000=specific cap
FRAMERATE=60

# Additional flags to pass to the game
EXTRA_ARGS=""
```

Then run:
```bash
PROFILE=myprofile tools/perfbench.sh run noitaforge
```

## Migration from Magic Numbers

Old (scattered hardcoding):
```bash
# Hardcoded in multiple scripts
sed -i '' 's/window_w=.*/window_w="1728"/' config.xml
sed -i '' 's/window_h=.*/window_h="1117"/' config.xml
```

New (declarative):
```bash
PROFILE=base tools/perfbench.sh run noitaforge
```

All profile-aware scripts now load from the shared game-dir resolution (env or `~/Library/Application Support/noitaforge/noita`) or the profile file, eliminating duplication and magic numbers.