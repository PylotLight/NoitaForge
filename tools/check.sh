#!/usr/bin/env bash
# Full verification gate against a licensed install. Usage: tools/check.sh [seed]
set -uo pipefail
cd "$(dirname "$0")/.."
. tools/noitaforge_env.sh

SEED=${1:-$RANDOM}
# Every engine-side step builds against a real install; say so plainly instead of letting the
# engine report a missing file as an unsupported build.
if [ ! -f "$NOITAFORGE_GAME_DIR/noita.exe" ]; then
    echo "check: no game install at $NOITAFORGE_GAME_DIR"
    echo "check: run the app's setup (the e2e steam run) first; the suite builds against a real install"
    exit 1
fi
LOG=build/check
mkdir -p "$LOG"
# Per build (tools/pe.py BUILDS): tools/lifted_baseline.txt for GOG, tools/lifted_baseline.<build>.txt for others,
# started at the first run's count.
[ -x build/engine ] || bash tools/build_engine.sh
GAME_BUILD=$(./build/engine game-build) || exit 1
BASELINE_FILE=tools/lifted_baseline.txt
[ "$GAME_BUILD" = gog ] || BASELINE_FILE=tools/lifted_baseline.$GAME_BUILD.txt
status=0

step() {  # step <name> <cmd...>: run, log to $LOG/<name>.log, abort on non-zero exit
    local name=$1; shift
    "$@" >"$LOG/$name.log" 2>&1
    local rc=$?
    if [ $rc -ne 0 ]; then
        echo "$name: FAILED (exit $rc), see $LOG/$name.log"
        exit 1
    fi
}

# The game-independent half first: save-side round-trips (mod-cli, save manager) on fixtures.
step selftest bash tools/selftest.sh

# The reference lifter reads build/<module>/discover.pkl (the engine writes its own discover.json
# for itself); regenerate the pickle when it is missing so the gate fails on real failures, not
# on stale build state.
[ -f build/noita/discover.pkl ] || step discover uv run tools/discover.py noita

step survey uv run tools/survey.py
lifted=$(sed -nE 's/^functions lifted ([0-9,]+)\/([0-9,]+).*/\1/p' "$LOG/survey.log" | tr -d ,)
total=$(sed -nE 's/^functions lifted ([0-9,]+)\/([0-9,]+).*/\2/p' "$LOG/survey.log" | tr -d ,)
baseline=$(cat "$BASELINE_FILE" 2>/dev/null || echo 0)
if [ -z "$lifted" ]; then
    echo "survey: could not parse lifted count"; exit 1
elif [ "$lifted" -lt "$baseline" ]; then
    echo "survey: FAIL lifted $lifted/$total, below baseline $baseline"; status=1
else
    [ "$lifted" -gt "$baseline" ] && echo "$lifted" >"$BASELINE_FILE"
    echo "survey: ok lifted $lifted/$total (baseline $baseline)"
fi

step build_all ./build/engine build
echo "build_all: ok $(head -1 "$LOG/build_all.log")"

for mode in default x87 sse; do
    flag=""; [ "$mode" != default ] && flag=--$mode
    step "difftest_$mode" uv run tools/difftest.py --all --funcs 1500 --trials 3 --seed "$SEED" $flag
    stats=$(grep -E "^\{'pass_'" "$LOG/difftest_$mode.log")
    fail=$(sed -nE "s/.*'fail': ([0-9]+).*/\1/p" <<<"$stats")
    nerr=$(sed -nE "s/.*'native_err': ([0-9]+).*/\1/p" <<<"$stats")
    if [ -z "$stats" ] || [ "$fail" != 0 ] || [ "$nerr" != 0 ]; then
        echo "difftest $mode (seed $SEED): FAIL ${stats:-no stats}, see $LOG/difftest_$mode.log"; status=1
    else
        echo "difftest $mode (seed $SEED): ok $stats"
    fi
done

if uv run tools/insntest.py --x87reg --seed "$SEED" >"$LOG/x87regtest.log" 2>&1; then
    echo "x87regtest: ok $(tail -1 "$LOG/x87regtest.log")"
else
    echo "x87regtest: FAIL, see $LOG/x87regtest.log"; status=1
fi

if uv run tools/atomictest.py >"$LOG/atomictest.log" 2>&1; then
    echo "atomictest: ok $(tail -1 "$LOG/atomictest.log")"
else
    echo "atomictest: FAIL, see $LOG/atomictest.log"; status=1
fi

if uv run tools/importtest.py >"$LOG/importtest.log" 2>&1; then
    echo "importtest: ok $(grep -c ' ok ' "$LOG/importtest.log") checks"
else
    echo "importtest: FAIL, see $LOG/importtest.log"; status=1
fi

if clang -O2 -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror -I runtime runtime/host_test.c runtime/rt.c \
        -o build/hosttest >"$LOG/hosttest.log" 2>&1 && build/hosttest >>"$LOG/hosttest.log" 2>&1; then
    echo "hosttest: ok $(grep -c ' ok ' "$LOG/hosttest.log") checks"
else
    echo "hosttest: FAIL, see $LOG/hosttest.log"; status=1
fi

# crashtest exercises crash-report rotation (runtime/crash.c) against a temp dir; no game involved.
if clang -O2 -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror -I runtime \
        runtime/crash_test.c runtime/crash.c runtime/rt.c runtime/proc.c runtime/heap.c \
        -o build/crashtest >"$LOG/crashtest.log" 2>&1 && build/crashtest >>"$LOG/crashtest.log" 2>&1; then
    echo "crashtest: ok $(grep -c ' ok ' "$LOG/crashtest.log") checks"
else
    echo "crashtest: FAIL, see $LOG/crashtest.log"; status=1
fi

# heaptest exercises the guest heap (runtime/heap.c) single- and multi-threaded; no game involved.
if clang -O2 -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror -pthread -I runtime \
        runtime/heap_test.c runtime/rt.c runtime/heap.c runtime/proc.c \
        -o build/heaptest >"$LOG/heaptest.log" 2>&1 && build/heaptest >>"$LOG/heaptest.log" 2>&1; then
    echo "heaptest: ok $(grep -c ' ok ' "$LOG/heaptest.log") checks"
else
    echo "heaptest: FAIL, see $LOG/heaptest.log"; status=1
fi

# envtest needs build/noita/image.bin, which difftest writes, and build/gen_all/gl_gen.c (engine gen-gl via engine build).
# The launcher's runtime files (engine runtime-list, engine/build.swift's LAUNCHER) minus main.c, minus
# the Metal backend pieces: envtest exercises the import/HLE layer (rt.c thunks, heap/hle/proc, msvcp120,
# the gl_gen bridge), not rendering, and glmetal.m/gltrans.c need the Metal frameworks a host test
# does not link (and carry -Werror issues until the backend lands). The metal symbols the remaining
# objects still reference (gl_host_fn in gl_gen.c's guard, gl_metal_current in opengl32.c) resolve
# through tools/gl_metal_stubs.c, inert for this link.
HLE=$(./build/engine runtime-list | grep -v -e '^main.c$' -e '^glmetal.m$' -e '^gltrans.c$' | sed 's|^|runtime/|')
if clang -O2 -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror -I runtime runtime/env_test.c runtime/rt.c -framework OpenGL -framework AudioToolbox -framework CoreAudio -framework CoreFoundation \
        $HLE build/gen_all/gl_gen.c tools/gl_metal_stubs.c -o build/envtest >"$LOG/envtest.log" 2>&1 \
        && build/envtest build/noita/image.bin "$NOITAFORGE_GAME_DIR/msvcp120.dll" >>"$LOG/envtest.log" 2>&1; then
    echo "envtest: ok $(grep -c ' ok ' "$LOG/envtest.log") checks"
else
    echo "envtest: FAIL, see $LOG/envtest.log"; status=1
fi

if uv run tools/loadtest.py >"$LOG/loadtest.log" 2>&1; then
    echo "loadtest: ok $(grep -c ' 0 differ' "$LOG/loadtest.log") modules"
else
    echo "loadtest: FAIL, see $LOG/loadtest.log"; status=1
fi

if uv run tools/undnametest.py >"$LOG/undnametest.log" 2>&1; then
    echo "undnametest: ok $(tail -1 "$LOG/undnametest.log")"
else
    echo "undnametest: FAIL, see $LOG/undnametest.log"; status=1
fi

# sdltest needs build/gen_all/sdl2_gen.c and sdl2_layout.h, which engine build generates (engine gen-sdl).
# tools/gl_metal_stubs.c supplies inert definitions for the Metal backend entry points runtime/sdl2.c
# references: sdltest links neither opengl32.c (gl_backend_metal) nor glmetal.m (the backend), and the
# test runs with gl_backend_metal = 0, so the stubs are never called.
if clang -O2 -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror -I runtime -I build/gen_all $(sdl2-config --cflags) \
        runtime/sdl_test.c runtime/rt.c runtime/heap.c runtime/hle.c runtime/sdl2.c runtime/sdl2_stdlib.c runtime/joblog.c runtime/sched.c runtime/proc.c runtime/engine_settings.c \
        build/gen_all/sdl2_gen.c tools/gl_metal_stubs.c $(sdl2-config --libs) -framework OpenGL -framework CoreVideo -o build/sdltest >"$LOG/sdltest.log" 2>&1 \
        && build/sdltest >>"$LOG/sdltest.log" 2>&1; then
    echo "sdltest: ok $(grep -c ' ok ' "$LOG/sdltest.log") checks"
else
    echo "sdltest: FAIL, see $LOG/sdltest.log"; status=1
fi

# luatest needs build/luajit/src/libluajit.a, which engine build builds from third_party/luajit.
# devkit.c is the mod/dev kit's state registry / telemetry ring / dev preload (docs/MOD-KIT.md
# slice 1a); its registry/ring/preload cases run offline here. The console server itself needs a
# live game (NOITAFORGE_DEV=1) and is exercised by that run, not by luatest.
if clang -O2 -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror -fexceptions -I runtime -I third_party/luajit/src \
        runtime/lua_test.c runtime/lua51.c runtime/devkit.c runtime/rt.c runtime/proc.c runtime/heap.c runtime/hle.c runtime/engine_settings.c build/luajit/src/libluajit.a \
        -o build/luatest >"$LOG/luatest.log" 2>&1 && build/luatest >>"$LOG/luatest.log" 2>&1; then
    echo "luatest: ok $(grep -c ' ok ' "$LOG/luatest.log") checks; $(grep '^jit: [0-9]' "$LOG/luatest.log")"
else
    echo "luatest: FAIL, see $LOG/luatest.log"; status=1
fi

# gltest needs build/gen_all/gl_gen.c; it draws into a framebuffer object of a hidden window's GL context.
# tools/gl_metal_stubs.c supplies the inert gl_host_fn/gl_metal_current definitions that opengl32.c and
# gl_gen.c reference, same as the envtest and sdltest links.
if clang -O2 -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror -I runtime $(sdl2-config --cflags) \
        runtime/gl_test.c runtime/opengl32.c build/gen_all/gl_gen.c runtime/rt.c runtime/heap.c runtime/hle.c \
        tools/gl_metal_stubs.c \
        $(sdl2-config --libs) -framework OpenGL -o build/gltest >"$LOG/gltest.log" 2>&1 && build/gltest >>"$LOG/gltest.log" 2>&1; then
    echo "gltest: ok $(grep -c ' ok ' "$LOG/gltest.log") checks"
else
    echo "gltest: FAIL, see $LOG/gltest.log"; status=1
fi

# fmodtest needs the macOS FMOD Engine in build/fmod_api (the wizard's sound step; the user's own download, so it's
# skipped without it) and the game's banks in the game dir. FMOD_REAL_HEADERS checks fmod.h against the SDK.
if [ ! -f build/fmod_api/lib/libfmodstudio.dylib ]; then
    echo "fmodtest: skipped (no build/fmod_api: run the setup wizard, sound step)"
elif clang -O2 -ffp-contract=off -fno-strict-aliasing -Wall -Wextra -Werror -DFMOD_REAL_HEADERS -I build/fmod_api/inc -I runtime \
        runtime/fmod_test.c runtime/fmod.c runtime/fmod_stub.c runtime/fmod_native.c runtime/fmodbank.c runtime/fsb5.c runtime/stb_vorbis.c runtime/rt.c runtime/proc.c runtime/heap.c runtime/hle.c \
        -o build/fmodtest >"$LOG/fmodtest.log" 2>&1 && build/fmodtest >>"$LOG/fmodtest.log" 2>&1; then
    echo "fmodtest: ok $(grep -c ' ok ' "$LOG/fmodtest.log") checks, $(grep -m1 'FMOD runtime' "$LOG/fmodtest.log" | sed 's/^ *//')"
else
    echo "fmodtest: FAIL, see $LOG/fmodtest.log"; status=1
fi

# The launcher opens a window; with the display asleep (or on an unattended launch) it can block in SDL_GL_SwapWindow,
# hence the cap. SDL turns SIGTERM into a quit event that a stalled main loop never reads, so SIGKILL must follow.
# macOS's /usr/bin/timeout did not escalate to its -k against exactly that stall (observed 2026-12-10: a 32-minute
# hang with the display asleep), so the escalation is by hand: cap, TERM, a moment, KILL, reap.
# The scripted clicks pick New Game, then the first game mode (window points of the default 1280x720 window): the
# leads are past the ~15 s the game takes to settle (tools/determinism.sh waits the same), and the scheduled quit
# action ends the run on its own, so the cap is a backstop for a launch that hung, not the usual way out.
NOITAFORGE_CLICKS="20:639,352;25:445,250;50:quit" build/noitaforge >"$LOG/launcher.log" 2>&1 &
LPID=$!
for _ in $(seq 1 160); do kill -0 "$LPID" 2>/dev/null || break; sleep 0.5; done
kill -TERM "$LPID" 2>/dev/null || true
for _ in 1 2 3 4 5; do kill -0 "$LPID" 2>/dev/null || break; sleep 0.2; done
kill -KILL "$LPID" 2>/dev/null || true
wait "$LPID"
rc=$?
stop=$(grep -m1 -E '^(unimplemented|unimpl|no function|guest)' "$LOG/launcher.log" || tail -1 "$LOG/launcher.log")
echo "launcher: exit $rc, $stop"
# The exit code proves the quit action fired, not that the clicks landed: a parse bug once made
# every "t:x,y" action a silent no-op while quit still worked, and this step passed anyway. The
# runtime logs each push and each event the game's loop polls back; require the first press to
# have been consumed. Delivery is independent of what the menu shows at the time, so the
# first-launch release-notes dialog does not mask a delivery failure here.
if grep -q "\[input\] guest polled press" "$LOG/launcher.log"; then
    echo "launcher: ok scripted click delivered to the game loop"
else
    echo "launcher: FAIL no scripted click reached the game loop, see $LOG/launcher.log"
    status=1
fi

# Bundle integrity: the shipped product runs no shell scripts. When a bundle exists, its MacOS
# holds only the native launcher and the setup window, and the pipeline carries the native wizard,
# the native launcher and the vendored innoextract (zstd dylib beside it).
APP=build/NoitaForge.app
if [ -d "$APP" ]; then
    bad=""
    for f in "$APP"/Contents/MacOS/*; do
        b=$(basename "$f")
        case "$b" in NoitaForge|Setup) ;; *) bad="$bad $b" ;; esac
        file "$f" | grep -q "Mach-O" || bad="$bad non-native:$b"
    done
    for n in wizard Launcher innoextract libzstd.1.dylib; do
        [ -e "$APP/Contents/Resources/pipeline/build/native/$n" ] || bad="$bad missing:$n"
    done
    if [ -n "$bad" ]; then
        echo "bundle: FAIL ($bad )"
        status=1
    else
        echo "bundle: ok (native only: $(ls "$APP/Contents/MacOS" | tr '\n' ' '))"
        # Not a failure (dev flows repack after the gate), but a stale engine in the bundle is
        # exactly the kind of drift that shipped nondeterministic crashes once: say it out loud.
        if [ -f build/engine ] && ! cmp -s build/engine "$APP/Contents/Resources/pipeline/build/engine"; then
            echo "bundle: WARNING the bundled engine differs from build/engine -- repack to sync"
        fi
        # The same drift class for the runtime sources the wizard builds from: a stale copy once
        # shipped a binary without the mod watcher, and the GOG route died on it.
        if ! diff -rq runtime "$APP/Contents/Resources/pipeline/runtime" >/dev/null 2>&1; then
            echo "bundle: WARNING the bundled runtime sources differ from runtime/ -- repack to sync"
        fi
    fi
fi

exit $status
