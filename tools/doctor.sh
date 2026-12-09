#!/usr/bin/env bash
# doctor: diagnose a mina4mac install the way a newcomer would hit it -- dependencies, the licensed
# game install and its pinned build sha, save dir, packaged app, build freshness, profiles.
# Hard failures (exit 1): missing dependencies, missing/unrecognized game install. Warnings: the
# rest (they block part of the toolset, not all of it). Nothing here changes state.
#   tools/doctor.sh        or: tools/mina4mac.sh doctor
set -uo pipefail
cd "$(dirname "$0")/.."
. tools/mina4mac_env.sh
fail=0
ok()   { echo "  ok   $*"; }
warn() { echo "  warn $*"; }
bad()  { echo "  FAIL $*"; fail=1; }

echo "dependencies"
for c in clang uv sdl2-config; do
    command -v "$c" >/dev/null 2>&1 && ok "$c" || bad "$c missing (brew install sdl2 uv; xcode-select --install)"
done

echo "game install"
if [ -n "${MINA4MAC_GAME_DIR:-}" ] && [ -f "$MINA4MAC_GAME_DIR/noita.exe" ]; then
    ok "MINA4MAC_GAME_DIR=$MINA4MAC_GAME_DIR"
    if [ -x build/engine ]; then
        build=$(./build/engine game-build 2>/dev/null) || build=""
    else
        build=$(uv run python -c 'import sys; sys.path.insert(0, "tools"); import pe; print(pe.game_build())' 2>/dev/null) || build=""
    fi
    case "$build" in
        gog|steam) ok "noita.exe sha matches the pinned $build build (Jan 25 2025)" ;;
        "") bad "noita.exe sha is not a supported build (engine's BUILDS table); see README 'Supported builds'" ;;
        *)  bad "game-build detection failed: $build" ;;
    esac
    [ -f "$MINA4MAC_GAME_DIR/data/data.wak" ] && ok "data/data.wak present" || bad "data/data.wak missing (incomplete install)"
else
    bad "no game install at MINA4MAC_GAME_DIR=${MINA4MAC_GAME_DIR:-<unset>}/noita.exe (README 'Get Noita's Windows files')"
fi

echo "saves and config"
if [ -f "$MINA4MAC_SAVE/save_shared/config.xml" ]; then
    ok "save dir: $MINA4MAC_SAVE"
    grep -q 'mods_disclaimer_accepted="1"' "$MINA4MAC_SAVE/save_shared/config.xml" &&
        ok "mod disclaimer accepted" || warn "mod disclaimer not accepted (mods may not load until the game shows it once)"
else
    warn "no save dir yet at $MINA4MAC_SAVE (run the game once)"
fi

echo "app and build"
[ -x "$HOME/Applications/Noita.app/Contents/MacOS/Noita" ] && ok "packaged app: ~/Applications/Noita.app" ||
    warn "no packaged app (tools/mina4mac.sh app); menu-bar handle and launch-log rotation need it"
if [ -x build/mina4mac ]; then
    newer=$(find runtime -name '*.c' -newer build/mina4mac 2>/dev/null | head -1)
    [ -z "$newer" ] && ok "build/mina4mac is newer than every runtime/*.c" ||
        warn "build/mina4mac is stale ($newer is newer); run tools/mina4mac.sh build"
else
    warn "no build/mina4mac yet (tools/mina4mac.sh build)"
fi

echo "profiles"
n=$(ls tools/test-profiles 2>/dev/null | grep -vc README || true)
[ "${n:-0}" -ge 4 ] && ok "$n test profiles (base windowed borderless lowres uncapped)" || warn "test-profiles incomplete"

echo
[ "$fail" = 0 ] && echo "doctor: ok (warnings above are advisory)" || echo "doctor: failures above block the toolset that needs them"
exit "$fail"