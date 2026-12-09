#!/usr/bin/env bash
# Performance benchmark, the same scene in noitaforge and in the Wine build: tools/perfbench is a mod that pins
# WORLD_SEED, floods the start area with water, oil and lava 1 s after spawning, then logs the real time of 1800
# frames and writes a summary (fps, frame-time percentiles, fps per 300 frames) to <game dir>/perfbench.txt.
# SCENE=heavy picks the heavier scene (twice the flood, physics props, TNT), SCENE=jungle a busy scene (waves of
# enemies, fire and TNT in the Underground Jungle), SCENE=snow_quiet / snow_fire the snowcave baseline and its
# fires (PLAN5 Phase 19); the default is SCENE=flood. For
# noitaforge the run also reports the main thread's per-frame CPU side from NOITAFORGE_FRAMELOG (runtime/sdl2.c):
# work_ms is the wall time from one swap's return to the next swap (vsync-independent, includes waits for job
# workers), cpu_ms its thread CPU time, swap_ms the time in the swap; median and p95 over the measured frames.
# The game is started with `-no_logo_splashes -gamemode 0`, which skips the menu; each run first deletes the run in
# progress in save00, so every run starts from a fresh world. Like tools/determinism.sh, install turns the mod
# sandbox off (the mod writes a file) and remove turns it back on; run forces it off again too (the game rewrites
# config.xml on exit, so a play session can switch it back) and restores it afterwards. The mod is enabled only
# while a run goes on (the packaged app shares the save and, for Wine's install, the mods), so playing the game
# doesn't start a benchmark.
#   tools/perfbench.sh install noitaforge|wine     copy the mod in, sandbox off (game not running)
#   tools/perfbench.sh run noitaforge|wine [out]   run the benchmark once, print the summary (and copy it to out);
#                                                with UNCAPPED=1, vsync is off and the frame limit 1000 for the run
#   tools/perfbench.sh remove noitaforge|wine      disable + delete it again
# noitaforge runs build/noitaforge (or $NOITAFORGE_BIN, e.g. a copy for A/B runs) with extra arguments in NOITAFORGE_ARGS.
# The Wine build runs the Sikarugir wrapper (~/Applications/Noita Sikarugir.app), unchanged apart from its Program
# Flags during the run. Keep the game window visible and the Mac otherwise idle: an occluded window can stall a
# frame for many seconds, and results vary by about ±7% between runs, so compare medians of interleaved runs.
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/noitaforge_env.sh
. tools/noitaforge_profile.sh

APP="$HOME/Applications/Noita_noitaforge.app"
WINE_PREFIX="$APP/Contents/SharedSupport/prefix"
ARGS=(-no_logo_splashes -gamemode 0)
dirs() {
    case "$1" in
    noitaforge) GAME="$NOITAFORGE_GAME_DIR" SAVE="$NOITAFORGE_SAVE" ;;
    wine) GAME="$WINE_PREFIX/drive_c/GOG Games/Noita"
          SAVE="$WINE_PREFIX/drive_c/users/Sikarugir/AppData/LocalLow/Nolla_Games_Noita" ;;
    *) echo "noitaforge or wine"; exit 2 ;;
    esac
}

set_mod() {  # set_mod <0|1>: perfbench's entry in save00/mod_config.xml
    local cfg="$SAVE/save00/mod_config.xml"
    [ -f "$cfg" ] || { echo "no $cfg (run the game once first)"; exit 1; }
    if grep -q 'name="perfbench"' "$cfg"; then
        sed -i '' -E "s/<Mod enabled=\"[01]\" name=\"perfbench\"/<Mod enabled=\"$1\" name=\"perfbench\"/" "$cfg"
    elif [ "$1" = 1 ]; then
        sed -i '' 's#</Mods>#  <Mod enabled="1" name="perfbench" settings_fold_open="0" workshop_item_id="0" >\
  </Mod>\
</Mods>#' "$cfg"
    fi
}

case "${1:-}" in
install)
    dirs "${2:-}"
    rsync -a --delete tools/perfbench/ "$GAME/mods/perfbench/"
    sed -i '' -E 's/mods_disclaimer_accepted="0"/mods_disclaimer_accepted="1"/; s/mods_sandbox_enabled="1"/mods_sandbox_enabled="0"/' \
        "$SAVE/save_shared/config.xml"
    echo "installed perfbench in $GAME (save $SAVE)" ;;
remove)
    dirs "${2:-}"
    set_mod 0
    sed -i '' -E 's/mods_sandbox_enabled="0"/mods_sandbox_enabled="1"/' "$SAVE/save_shared/config.xml"
    rm -rf "$GAME/mods/perfbench"
    echo "removed perfbench from $GAME" ;;
run)
    dirs "${2:-}"
    [ -d "$GAME/mods/perfbench" ] || { echo "run tools/perfbench.sh install $2 first"; exit 1; }
    rm -f "$GAME/perfbench.txt" "$GAME/perfbench_frames.txt"
    # -gamemode 0 keeps the saved world (the flood, holes from earlier runs) and the player's position, so every
    # run would start where the last one ended and get slower; drop the run in progress for a fresh world
    rm -rf "$SAVE/save00/world" "$SAVE/save00/player.xml" "$SAVE/save00/world_state.xml"
    echo "${SCENE:-flood}" >"$GAME/mods/perfbench/scene.txt"
    log=build/perfbench_$2.log
    CFG="$SAVE/save_shared/config.xml"
    
    # Apply the test profile if set
    if [ -n "${PROFILE:-}" ]; then
        . "$NOITAFORGE_PROFILES_DIR/$PROFILE"
        apply_test_profile "$CFG"
    fi
    
    # the mod needs the sandbox off (the game strips io), but the flag does not survive between runs: the game
    # writes config.xml on exit, so an ordinary play session can put it back. Snapshot it, force it off for the
    # run and restore it once the game has stopped (the traps call stop first, or a late config write would
    # stomp the restore)
    sb=$(grep -oE 'mods_sandbox_enabled="[01]"' "$CFG" || true)
    sed -i '' -E 's/mods_sandbox_enabled="[01]"/mods_sandbox_enabled="0"/' "$CFG"
    
    # Backwards compatibility: UNCAPPED=1 overrides the profile's vsync/framerate settings
    if [ -n "${UNCAPPED:-}" ]; then
        v=$(grep -oE ' vsync="[0-9]+"' "$CFG") f=$(grep -oE ' framerate="[0-9]+"' "$CFG")
        sed -i '' -E 's/ vsync="[0-9]+"/ vsync="0"/; s/ framerate="[0-9]+"/ framerate="1000"/' "$CFG"
    fi
    
    cleanup() {
        if [ -n "${UNCAPPED:-}" ]; then
            sed -i '' -E "s/ vsync=\"[0-9]+\"/$v/; s/ framerate=\"[0-9]+\"/$f/" "$CFG"
        fi
        sed -i '' -E "s/mods_sandbox_enabled=\"[01]\"/$sb/" "$CFG"
    }
    stop() { :; }
    set_mod 1
    trap 'stop; cleanup; set_mod 0' EXIT
    if [ "$2" = noitaforge ]; then
        # The game is caffeinate's child, and killing the wrapper orphans it: the game's loop never sees the
        # signal and it keeps rendering into the shared outputs (an occluded window stalls it the same way).
        # Take the game's own pid and stop it first, wrapper last. A mod that is done measuring ends the run
        # itself (noitaforge_exit); stop() is only the backstop for a hung one.
        # shellcheck disable=SC2086
        NOITAFORGE_FRAMELOG="$GAME/perfbench_frames.txt" caffeinate -d -u "${NOITAFORGE_BIN:-build/noitaforge}" "${ARGS[@]}" ${NOITAFORGE_ARGS:-} >"$log" 2>&1 &
        WRAP_PID=$!
        RUN_PID=""
        GAME_SEEN=0
        # the game is the wrapper's one direct child, and it appears within milliseconds of the launch
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            RUN_PID=$(pgrep -P "$WRAP_PID" | head -1 || true)
            [ -n "$RUN_PID" ] && { GAME_SEEN=1; break; }
            sleep 0.2
        done
        stop() {
            if [ -n "$RUN_PID" ]; then
                # the game turns SIGTERM into a quit event its loop reads only while it is running, so a stalled
                # loop survives the TERM: give it a moment, then make sure it is gone (-k's escalation, by hand).
                # A run that ended itself (the mod's noitaforge_exit) leaves the pid already dead: the kills
                # are allowed to fail, or set -e would kill the script here, silently, before the summary.
                kill -TERM "$RUN_PID" 2>/dev/null || true
                for _ in 1 2 3 4 5; do kill -0 "$RUN_PID" 2>/dev/null || break; sleep 0.2; done
                kill -9 "$RUN_PID" 2>/dev/null || true
            fi
            if [ -n "$WRAP_PID" ]; then kill -TERM "$WRAP_PID" 2>/dev/null || true; wait "$WRAP_PID" 2>/dev/null || true; fi
            # A run whose game died before the pgrep loop found it would otherwise leak its
            # caffeinate wrapper (seen 2026-12-10: an orphan kept the display awake for hours).
            # Reap wrappers naming this binary only when this run never found its game, so a
            # concurrent real game session is never touched.
            if [ "${GAME_SEEN:-1}" = 0 ]; then
                pkill -f "caffeinate -d -u .*${NOITAFORGE_BIN:-build/noitaforge}" 2>/dev/null || true
            fi
            RUN_PID=""
        }
    else
        # Direct `wine noita.exe` fails here (wineboot won't start), so launch through the wrapper with its
        # "Program Flags" set for this run only (restored on exit), and stop it with wineserver -k.
        W="$APP/Contents/SharedSupport/wine"
        plutil -replace "Program Flags" -string "${ARGS[*]}" "$APP/Contents/Info.plist"
        trap 'stop; plutil -replace "Program Flags" -string "" "$APP/Contents/Info.plist"; cleanup; set_mod 0' EXIT
        open "$APP"
        RUN_PID=""
        # the game process itself ("C:\GOG Games\Noita\noita.exe ..."), not wine's short-lived helper processes
        for _ in $(seq 1 60); do
            RUN_PID=$(pgrep -f '^C:.*noita\.exe' | head -1 || true)
            [ -n "$RUN_PID" ] && break
            sleep 1
        done
        [ -n "$RUN_PID" ] || { echo "the wrapper didn't start noita.exe"; exit 1; }
        caffeinate -d -u -w "$RUN_PID" &
        WRAP_PID=$!
        stop() {
            WINEPREFIX="$WINE_PREFIX" DYLD_FALLBACK_LIBRARY_PATH="$W/lib:$APP/Contents/Frameworks:/usr/lib" "$W/bin/wineserver" -k || true
            sleep 2; pkill -f "$APP/Contents/MacOS/Sikarugir" || true
            RUN_PID=""
        }
    fi
    # A healthy run takes ~35 s of game time (flood) to ~40 s (jungle, whose warmup is 360 frames); the watchdog
    # only caps a run that hung, so the default is 3x the longest healthy run, and callers may set TIMEOUT higher
    # for their own slower builds.
    for _ in $(seq 1 $((${TIMEOUT:-120} * 2))); do
        grep -q "PERFBENCH done" "$GAME/perfbench.txt" 2>/dev/null && break
        kill -0 "${RUN_PID:-}" 2>/dev/null || break
        sleep 0.5
    done
    stop
    [ -f "$GAME/perfbench.txt" ] || { echo "no perfbench.txt (log: $log)"; exit 1; }
    if [ -f "$GAME/perfbench_frames.txt" ]; then  # the frames between the mod's start and end marks
        stat() {  # stat <column> <name>: median and p95 of that column
            awk '/^mark start/{on=1;next} /^mark end/{on=0} on&&/^f /{print $'"$1"'}' "$GAME/perfbench_frames.txt" |
                sort -n | awk -v n="$2" '{v[NR]=$1} END{if(NR) printf "PERFBENCH %s median %.2f p95 %.2f frames %d\n",
                    n, v[int((NR+1)/2)], v[int(NR*0.95+0.999)], NR}'
        }
        { stat 2 work_ms; stat 3 cpu_ms; stat 4 swap_ms; } >>"$GAME/perfbench.txt"
    fi
    tr -d '\r' <"$GAME/perfbench.txt" | sed 's/^PERFBENCH //'
    [ -z "${3:-}" ] || tr -d '\r' <"$GAME/perfbench.txt" >"$3"
    grep -q "PERFBENCH done" "$GAME/perfbench.txt" || { echo "(incomplete; log: $log)"; exit 1; }
    ! grep -q "PERFBENCH fail" "$GAME/perfbench.txt" || { echo "(the scene failed)"; exit 1; } ;;
*) sed -n '2,20p' "$0"; exit 2 ;;
esac
