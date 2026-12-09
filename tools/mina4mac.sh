#!/usr/bin/env bash
# mina4mac: the single entry point over the toolchain below. Every verb is a thin wrapper
# around a script that exists; nothing here adds behavior of its own, so what you see in
# the usage text is exactly what runs. Scripts resolve the game dir themselves via
# tools/mina4mac_env.sh (env MINA4MAC_GAME_DIR or the NOITA_DIR alias, then .mina4macrc,
# then the app-managed default under ~/Library/Application Support/mina4mac/game).
set -euo pipefail

TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$TOOLS")"

usage() {
    cat <<'EOF'
tools/mina4mac.sh <command> [args]

BUILD
  build [module ...]      compile the lift pipeline (build/engine build; default: noita + msvcp120,
                         the modules the launcher needs)
RUN
  run [game args]         run the game with the given arguments; through ~/Applications/Noita.app when it
                         exists (menu-bar handle "Noita"), else build/mina4mac; MINA4MAC_RAW=1 forces the
                         raw binary
VERIFY
  test [seed]             full verification gate: tools/check.sh (default: random seed, printed)
  doctor                  tools/doctor.sh: deps, game install + pinned sha, saves, app, build freshness
BENCH
  bench <install|run|remove> <mina4mac|wine> [out]
                         tools/perfbench.sh: install/undo the benchmark mod or run one benchmark
                         against a target (SCENE= and UNCAPPED= pass through as environment)
  ab <a.bin> <b.bin> [n]  tools/perfab.sh: interleaved A/B performance comparison of two bins
  prof                  tools/perfprof.sh: bucket/thread profile of a benchmark run
                         (SCENE=, UNCAPPED=, SECS=, INTERVAL=, DELAY= env knobs)
  play                  tools/playprof.sh: sample a running game (SECS=, INTERVAL= env knobs)
MODS
  mod <command>           tools/mod-cli.sh (install|remove|enable|disable|list|save-preset|load-preset)
STATE
  snapshot <command>      tools/save-snapshot.sh (save|restore|list|delete)
  shot [out.png] [delay]  tools/screenshot.sh: grab the game window (default build/window.png)
  determinism <command>   tools/determinism.sh (install|remove|diff|run)
PACKAGE
  app [args]             tools/package_app.sh: wrap build/mina4mac in a Noita.app
DEPENDENCIES
  fmod [installer.dmg]   tools/setup_fmod.sh: extract the FMOD dylibs from a user-owned download
  steam <dylib path>     tools/setup_steam.sh: copy your own libsteam_api.dylib (from the
                         Steamworks SDK) into build/steam_api/
INFO
  env                   print the resolved directories (game, save, profiles, presets, snapshots)
EOF
}

die() { echo "mina4mac: $*" >&2; exit 1; }

cmd=${1:-}
[ $# -gt 0 ] || { usage; exit 2; }
shift

case $cmd in
build)
    [ -x "$ROOT/build/engine" ] || bash "$ROOT/tools/build_engine.sh"
    (cd "$ROOT" && ./build/engine build "$@")
    ;;
run)
    [ -x "$ROOT/build/mina4mac" ] || die "nothing built yet: run 'tools/mina4mac.sh build' first"
    # Launch through the packaged bundle when it is there: LaunchServices registers it as "Noita", so the
    # menu-bar handle (and the Dock name) read Noita while you play. The raw binary is a child of this
    # shell, and macOS then keeps the launching app's handle, or the executable's own name ("mina4mac").
    # MINA4MAC_RAW=1 forces the raw binary (dev runs, MINA4MAC_* knobs the wrapper does not set).
    app="$HOME/Applications/Noita.app"
    if [ -d "$app" ] && [ -z "${MINA4MAC_RAW:-}" ]; then
        echo "mina4mac: launching $app (menu-bar handle \"Noita\"); MINA4MAC_RAW=1 runs build/mina4mac directly" >&2
        exec open "$app" --args "$@"
    fi
    "$ROOT/build/mina4mac" "$@"
    ;;
test)
    "$TOOLS/check.sh" "$@"
    ;;
doctor)
    "$TOOLS/doctor.sh" "$@"
    ;;
bench)
    "$TOOLS/perfbench.sh" "$@"
    ;;
ab)
    "$TOOLS/perfab.sh" "$@"
    ;;
prof)
    "$TOOLS/perfprof.sh" "$@"
    ;;
play)
    "$TOOLS/playprof.sh" "$@"
    ;;
mod)
    "$TOOLS/mod-cli.sh" "$@"
    ;;
snapshot)
    "$TOOLS/save-snapshot.sh" "$@"
    ;;
shot)
    "$TOOLS/screenshot.sh" "$@"
    ;;
determinism)
    "$TOOLS/determinism.sh" "$@"
    ;;
app)
    "$TOOLS/package_app.sh" "$@"
    ;;
fmod)
    "$TOOLS/setup_fmod.sh" "$@"
    ;;
steam)
    "$TOOLS/setup_steam.sh" "$@"
    ;;
env)
    . "$TOOLS/mina4mac_env.sh"
    printf 'game dir       = %s\n' "$MINA4MAC_GAME_DIR"
    printf 'save dir       = %s\n' "$MINA4MAC_SAVE"
    printf 'repo root      = %s\n' "$MINA4MAC_ROOT"
    printf 'test profiles  = %s (PROFILE= selects; see tools/test-profiles/)\n' "$ROOT/tools/test-profiles"
    printf 'mod presets    = %s (override with MINA4MAC_PRESET_DIR)\n' "${MINA4MAC_PRESET_DIR:-$HOME/Library/Application Support/mina4mac/mod-presets}"
    printf 'snapshots      = %s\n' "$HOME/Library/Application Support/mina4mac/snapshots"
    ;;
*)
    die "unknown command: '$cmd' (try 'tools/mina4mac.sh' with no arguments)"
    ;;
esac
