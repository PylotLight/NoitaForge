# NoitaForge Testing Guide

Quick reference for setting up benchmarks, configuring the game, and measuring performance.

## Test Profiles

Profiles declare the game settings for a benchmark run (window mode, resolution, vsync, framerate limit). They live in `tools/test-profiles/` and are selected via the `PROFILE` environment variable.

### Available profiles

**`base`** — standard 60 fps benchmark
```bash
PROFILE=base swift tools/noitaforge.swift bench run noitaforge
```

**`borderless`** *(recommended for recordings)* — native resolution, vsync on, 60 fps cap
```bash
PROFILE=borderless swift tools/noitaforge.swift bench run noitaforge
```
Looks nicer in screen recordings and avoids fullscreen-switch delays.

**`windowed`** — windowed mode at native resolution
```bash
PROFILE=windowed swift tools/noitaforge.swift bench run noitaforge
```

**`lowres`** — 640×360 internal resolution, upscaled
```bash
PROFILE=lowres swift tools/noitaforge.swift bench run noitaforge
```

**`uncapped`** — vsync off, framerate limit 1000 (measures CPU headroom)
```bash
PROFILE=uncapped swift tools/noitaforge.swift bench run noitaforge
```

### Creating custom profiles

Create a new file in `tools/test-profiles/yourprofile`:

```bash
export NOITAFORGE_TEST_MODE=windowed        # windowed, fullscreen, or borderless
export NOITAFORGE_TEST_WIDTH=0            # 0 = use native
export NOITAFORGE_TEST_HEIGHT=0
export NOITAFORGE_TEST_INTERNAL_W=0     # 0 = match output resolution
export NOITAFORGE_TEST_INTERNAL_H=0
export NOITAFORGE_TEST_FRAMERATE=60     # frame rate limit (0 or omit for unlimited)
export NOITAFORGE_TEST_VSYNC=1          # 0=off, 1=on
```

Then run:
```bash
PROFILE=yourprofile swift tools/noitaforge.swift bench run noitaforge
```

## Measuring Above 120 Hz

When your optimizations push past the panel's refresh rate (typically 120 Hz on modern displays), you need to measure the **actual frame-production rate** to see the gain.

### Method: uncapped benchmarking

1. Disable vsync and raise the framerate limit:
   ```bash
   PROFILE=uncapped swift tools/noitaforge.swift bench run noitaforge
   ```

2. The frame log now shows the true CPU-side cost:
   - **`work_ms`**: wall time from one swap's return to the next (includes waits for job workers)
   - **`cpu_ms`**: thread CPU time over the same span
   - **`fps`**: frames per second (the presented rate; saturates at the panel refresh when vsync is on)

3. Compare against the capped baseline:
   ```bash
   # Baseline at 120 Hz
   PROFILE=base swift tools/noitaforge.swift bench run noitaforge
   
   # Uncapped: shows how much headroom you have
   PROFILE=uncapped swift tools/noitaforge.swift bench run noitaforge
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
NOITAFORGE_FPS=1 swift tools/noitaforge.swift bench run noitaforge
```

Output format:
```
[fps] 59.8 fps, frame avg 16.72 ms, worst 18.34 ms, main work 12.11 ms, cpu 5.05 ms, f 12345, ...
```

Per-frame log (machine-readable):
```bash
NOITAFORGE_FRAMELOG=/tmp/frames.txt swift tools/noitaforge.swift bench run noitaforge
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
cp ~/Library/Application\ Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita/save_shared/config.xml \
   ~/.noitaforge.config.backup
```

Restore if needed:
```bash
cp ~/.noitaforge.config.backup \
   ~/Library/Application\ Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita/save_shared/config.xml
```
## Why CI only lints

The verification gate (`tools/check.swift`) lifts from the user's licensed `noita.exe`: every
serious test maps the game image, and the assets cannot be redistributed, so no public CI can
run it. The lint workflow (`.github/workflows/lint.yml`) checks what does not need the game:
`swiftc -parse` over every `tools/*.swift`, `py_compile` over `tools/*.py`, that every Swift
file `tools/noitaforge.swift` names actually exists, and the game-free save-side selftest
(`swift tools/selftest.swift`, on a macOS runner). The full gate runs locally through the
native dispatcher:

```bash
swift tools/noitaforge.swift test     # tools/check.swift with a printed, repeatable seed
swift tools/noitaforge.swift doctor   # deps, game install + pinned sha, saves, app, build freshness
swift tools/selftest.swift            # save-side fixture round-trips, no game needed (CI runs this)
xcrun swiftc -parse-as-library -DSAVETEST tools/save_core.swift tools/save.swift tools/save_test.swift -o build/native/save_test
build/native/save_test                # save-manager harness: 90 checks, no game/network/display (see the file header)
```

Tooling is fully native now — there are no shell scripts left in `tools/` (the Swift
dispatcher `tools/noitaforge.swift` routes `test` to `check.swift` and `doctor` to the
native dev verbs in `tools/dev.swift`).
