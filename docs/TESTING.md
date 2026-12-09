# Mina4mac Testing Guide

Quick reference for setting up benchmarks, configuring the game, and measuring performance.

## Test Profiles

Profiles declare the game settings for a benchmark run (window mode, resolution, vsync, framerate limit). They live in `tools/test-profiles/` and are selected via the `PROFILE` environment variable.

### Available profiles

**`base`** — standard 60 fps benchmark
```bash
PROFILE=base tools/perfbench.sh run mina4mac
```

**`borderless`** *(recommended for recordings)* — native resolution, vsync on, 60 fps cap
```bash
PROFILE=borderless tools/perfbench.sh run mina4mac
```
Looks nicer in screen recordings and avoids fullscreen-switch delays.

**`windowed`** — windowed mode at native resolution
```bash
PROFILE=windowed tools/perfbench.sh run mina4mac
```

**`lowres`** — 640×360 internal resolution, upscaled
```bash
PROFILE=lowres tools/perfbench.sh run mina4mac
```

**`uncapped`** — vsync off, framerate limit 1000 (measures CPU headroom)
```bash
PROFILE=uncapped tools/perfbench.sh run mina4mac
```

### Creating custom profiles

Create a new file in `tools/test-profiles/yourprofile`:

```bash
export MINA4MAC_TEST_MODE=windowed        # windowed, fullscreen, or borderless
export MINA4MAC_TEST_WIDTH=0            # 0 = use native
export MINA4MAC_TEST_HEIGHT=0
export MINA4MAC_TEST_INTERNAL_W=0     # 0 = match output resolution
export MINA4MAC_TEST_INTERNAL_H=0
export MINA4MAC_TEST_FRAMERATE=60     # frame rate limit (0 or omit for unlimited)
export MINA4MAC_TEST_VSYNC=1          # 0=off, 1=on
```

Then run:
```bash
PROFILE=yourprofile tools/perfbench.sh run mina4mac
```

## Measuring Above 120 Hz

When your optimizations push past the panel's refresh rate (typically 120 Hz on modern displays), you need to measure the **actual frame-production rate** to see the gain.

### Method: uncapped benchmarking

1. Disable vsync and raise the framerate limit:
   ```bash
   PROFILE=uncapped tools/perfbench.sh run mina4mac
   ```

2. The frame log now shows the true CPU-side cost:
   - **`work_ms`**: wall time from one swap's return to the next (includes waits for job workers)
   - **`cpu_ms`**: thread CPU time over the same span
   - **`fps`**: frames per second (the presented rate; saturates at the panel refresh when vsync is on)

3. Compare against the capped baseline:
   ```bash
   # Baseline at 120 Hz
   PROFILE=base tools/perfbench.sh run mina4mac
   
   # Uncapped: shows how much headroom you have
   PROFILE=uncapped tools/perfbench.sh run mina4mac
   ```

### Interpreting the results

If an uncapped run produces **significantly more frames per second** than the capped run, your bottleneck was the framerate limit, not the hardware. This usually means:

- Your optimizations reduced per-frame CPU cost
- You're hitting the panel's refresh ceiling, not the GPU/CPU ceiling

If an uncapped run produces **similar or fewer frames**, you're still hardware-limited. Focus on further optimizations.

## Frame-Time Counters

### Stderr output (for logs and CI)

Once-per-second frame statistics:
```bash
MINA4MAC_FPS=1 tools/perfbench.sh run mina4mac
```

Output format:
```
[fps] 59.8 fps, frame avg 16.72 ms, worst 18.34 ms, main work 12.11 ms, cpu 5.05 ms, f 12345, ...
```

Per-frame log (machine-readable):
```bash
MINA4MAC_FRAMELOG=/tmp/frames.txt tools/perfbench.sh run mina4mac
```

Format:
```
f 12.11 5.05 16.72
```
Where the columns are: `work_ms`, `cpu_ms`, `swap_ms`.

### On-screen HUD (coming soon)

A Lua mod that draws frame timing on-screen during testing. Status: under consideration.

## Configuration Backup

Before experimenting with profiles, back up your current config:
```bash
cp ~/Library/Application\ Support/mina4mac/AppData/LocalLow/Nolla_Games_Noita/save_shared/config.xml \
   ~/.mina4mac.config.backup
```

Restore if needed:
```bash
cp ~/.mina4mac.config.backup \
   ~/Library/Application\ Support/mina4mac/AppData/LocalLow/Nolla_Games_Noita/save_shared/config.xml
```
## Why CI only lints

The verification gate (`tools/check.sh`) lifts from the user's licensed `noita.exe`: every
serious test maps the game image, and the assets cannot be redistributed, so no public CI can
run it. The lint workflow (`.github/workflows/lint.yml`) checks what does not need the game:
`bash -n` over `tools/*.sh`, `py_compile` over `tools/*.py`, and that every script
`tools/mina4mac.sh` names actually exists. The full gate runs locally:

```bash
tools/mina4mac.sh test        # tools/check.sh with a printed, repeatable seed
tools/mina4mac.sh doctor      # deps, game install + pinned sha, saves, app, build freshness
```
