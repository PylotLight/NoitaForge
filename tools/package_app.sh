#!/usr/bin/env bash
# Build Noita.app from the user's own Noita install. The recompiled code is derived from the game, so it is
# never shipped: this runs the discover/lift/build pipeline locally against the install's noita.exe and
# msvcp120.dll, then wraps build/noitaforge in an app bundle that runs the game from that install (it copies
# no game files; binaries and data/ are read in place, and logger.txt is written there, as on Windows).
# Saves live under ~/Library/Application Support/noitaforge/. The launcher log goes to ~/Library/Logs/noitaforge.log
# (the previous launches' in noitaforge.log.1 to .5, newest first).
# Usage: tools/package_app.sh [--no-build] [--fps] [--telemetry] [--bundle-pipeline] [install dir]
#   install: $1, defaulting to the configured game dir (tools/noitaforge_env.sh: env NOITAFORGE_GAME_DIR or the
#     NOITA_DIR alias, then ~/Library/Application Support/noitaforge/noita, then the app-managed install)
#   $NOITAFORGE_BUILD_ARGS: extra engine build arguments, e.g. "--sync check"
#   output: $NOITAFORGE_APP, default build/NoitaForge.app (gitignored; copy it anywhere, e.g. ~/Applications)
#   --no-build: reuse the existing build/noitaforge (it must have been built from the same exe)
#   --bundle-pipeline: ship tools/, runtime/, third_party/ (luajit, Khronos gl.xml), the native engine
#     (Resources/pipeline/build/engine) and the manifests inside the app, so a clean machine needs no
#     repo clone: the wrapper runs
#     tools/first_run.sh (guided deps/game/sound/build) when the install or the build is missing.
#     Derived artifacts (build/) are never bundled; first_run builds them from the user's own exe.
#   --setup-app: imply --bundle-pipeline and build the DISTRIBUTABLE bundle: no game install on the
#     packaging machine, no derived binary inside (it cannot ship), SDL headers+dylibs and the native
#     engine bundled so the wizard can build on a clean machine with only Command Line Tools. This is
#     the artifact tools/make_dmg.sh turns into the release DMG.
#   --fps: the app shows fps and the worst frame time in the window title (NOITAFORGE_FPS=1; not in fullscreen)
#   --telemetry: --fps, plus the playtest mod tools/telemetry, installed into the install's mods/ and enabled in
#     the app's save, so each [fps] line in the log also names the frame, biome, position and nearby entities
#     (the game drops mods it can't find from the save's list, so run this again after benchmark runs in the game dir)
# Bundles Homebrew's SDL2 (sdl2-compat, plus the SDL3 it loads) and, if tools/setup_fmod.sh ran, the FMOD dylibs (else audio is the silent stub).
# For the Steam build, also libsteam_api.dylib if tools/setup_steam.sh ran (else the game runs offline).
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/noitaforge_env.sh
BUILD=1 FPS= TELEMETRY=0 BUNDLE=0 SETUP=0
while [ $# -gt 0 ]; do
    case "$1" in
    --no-build) BUILD=0 ;;
    --bundle-pipeline) BUNDLE=1 ;;
    --setup-app) SETUP=1; BUNDLE=1 ;;
    --fps) FPS='export NOITAFORGE_FPS="${NOITAFORGE_FPS:-1}"' ;;
    --telemetry) FPS='export NOITAFORGE_FPS="${NOITAFORGE_FPS:-1}"' TELEMETRY=1 ;;
    *) break ;;
    esac
    shift
done
SRC=${1:-$NOITAFORGE_GAME_DIR}
APP=${NOITAFORGE_APP:-build/NoitaForge.app}
GAME_BUILD=""

# The runtime is written against the Jan 25 2025 build of the game, from GOG or Steam (tools/pe.py BUILDS):
# check the binaries it recompiles. A --setup-app bundle has no install on the packaging machine (and
# none in CI), so there is nothing to check: the wizard checks the user's copy on their machine.
if [ $SETUP = 0 ]; then
sha() { [ -f "$SRC/$1" ] || { echo "no Noita install at $SRC ($1 missing)"; exit 1; }; shasum -a 256 "$SRC/$1" | cut -d' ' -f1; }
EXE_SHA=$(sha noita.exe)
case $EXE_SHA in
f0f5ffd1c64558663ac7cffaf689f4899732a56494c3530b806bf3357d094363) GAME_BUILD=GOG ;;
808d2a0ab51ea0b46e9ad2aeb3327a4b0ce3feae04f32ba26326bf585b5779bd) GAME_BUILD=Steam ;;
*) echo "$SRC/noita.exe is not a supported build (Noita, Build Jan 25 2025, GOG or Steam)"; exit 1 ;;
esac
[ "$(sha msvcp120.dll)" = 87c42ca155473e4e71857d03497c8cbc28fa8ff7f2c8d72e8a1f39b71078f608 ] ||
    { echo "$SRC/msvcp120.dll is not the supported build"; exit 1; }
[ -f "$SRC/data/data.wak" ] || { echo "no Noita install at $SRC (data/data.wak missing)"; exit 1; }
SRC=$(cd "$SRC" && pwd)
fi
made_here() {  # made by this script (NoitamacGameDir: before the project was renamed)
    local k; for k in NoitaForgeGameDir NoitamacGameDir; do
        /usr/libexec/PlistBuddy -c "Print :$k" "$APP/Contents/Info.plist" >/dev/null 2>&1 && return 0
    done; return 1
}
if [ -e "$APP" ] && ! made_here; then
    echo "refusing to overwrite $APP: it wasn't made by this script"; exit 1
fi

if [ $BUILD = 1 ] && [ $SETUP = 0 ]; then
    export NOITAFORGE_GAME_DIR="$SRC"  # the engine reads the modules from here
    # The engine's analysis caches are for one noita.exe: drop them when the exe changes.
    [ "$(cat build/noita/exe.sha256 2>/dev/null)" = "$EXE_SHA" ] || rm -rf build/noita
    mkdir -p build/noita && echo "$EXE_SHA" >build/noita/exe.sha256
    bash tools/build_engine.sh
    ./build/engine build ${NOITAFORGE_BUILD_ARGS:-}
fi
if [ $SETUP = 0 ]; then
[ -x build/noitaforge ] || { echo "build/noitaforge is missing (run without --no-build)"; exit 1; }
fi

TMP="$APP.tmp"
rm -rf "$TMP"
mkdir -p "$TMP/Contents/MacOS" "$TMP/Contents/Frameworks" "$TMP/Contents/Resources"
C="$TMP/Contents"
if [ $SETUP = 0 ]; then
cp build/noitaforge "$C/MacOS/noitaforge"
sdl=$(otool -L build/noitaforge | awk '/libSDL2/ {print $1}')
cp -L "$sdl" "$C/Frameworks/"
chmod u+w "$C/Frameworks/$(basename "$sdl")"
install_name_tool -id "@executable_path/../Frameworks/$(basename "$sdl")" "$C/Frameworks/$(basename "$sdl")"
install_name_tool -change "$sdl" "@executable_path/../Frameworks/$(basename "$sdl")" "$C/MacOS/noitaforge"
fi
# A setup app bundles SDL itself (dylibs for the runtime, headers+lib for the wizard's build): the
# binary it builds on the user's machine gets its SDL paths rewritten to Frameworks by first_run.sh.
if [ $SETUP = 1 ]; then
sdl_prefix=$(brew --prefix sdl2)
sdl=$(ls "$sdl_prefix"/lib/libSDL2*.dylib | head -1)
# The runtime includes <SDL.h> flat and links -lSDL2: bundle exactly what sdl2-config points at
# (the include dir holding SDL.h) and name the dylib libSDL2.dylib so -lSDL2 resolves.
sdlincl=$(sdl2-config --cflags | tr ' ' '\n' | sed -n 's/^-I//p' | head -1)
mkdir -p "$C/Resources/pipeline/sdl/include" "$C/Resources/pipeline/sdl/lib"
cp -R "$sdlincl/." "$C/Resources/pipeline/sdl/include/"
cp -L "$sdl" "$C/Resources/pipeline/sdl/lib/libSDL2.dylib"
cp -L "$sdl" "$C/Frameworks/"
chmod u+w "$C/Frameworks/$(basename "$sdl")"
install_name_tool -id "@executable_path/../Frameworks/$(basename "$sdl")" "$C/Frameworks/$(basename "$sdl")"
fi
# Homebrew's sdl2 is sdl2-compat, which dlopens SDL3 at runtime (not an otool dependency); among other places it
# looks for @loader_path/libSDL3.dylib, so that is where SDL3 goes.
if strings "$sdl" | grep -q '@loader_path/libSDL3.dylib'; then
    sdl3=$(dirname "$sdl")/libSDL3.dylib
    [ -f "$sdl3" ] || sdl3="$(brew --prefix sdl3)/lib/libSDL3.dylib"
    [ -f "$sdl3" ] || { echo "$sdl is sdl2-compat, but there is no SDL3 to bundle (brew install sdl3)"; exit 1; }
    cp -L "$sdl3" "$C/Frameworks/libSDL3.dylib"
    chmod u+w "$C/Frameworks/libSDL3.dylib"
    install_name_tool -id "@loader_path/libSDL3.dylib" "$C/Frameworks/libSDL3.dylib"
fi
fmod=no
# FMOD and Steamworks dylibs are proprietary: never bundled into a distributable --setup-app.
if [ $SETUP = 0 ] && [ -f build/fmod_api/lib/libfmodstudio.dylib ]; then
    cp build/fmod_api/lib/libfmod.dylib build/fmod_api/lib/libfmodstudio.dylib "$C/Frameworks/"
    fmod=yes
fi
steam=no
if [ $SETUP = 0 ] && [ "$GAME_BUILD" = Steam ] && [ -f build/steam_api/libsteam_api.dylib ]; then
    cp build/steam_api/libsteam_api.dylib "$C/Frameworks/"
    steam=yes
fi
# The app icon: GOG's (in app/), else the window icon both builds ship (noita.exe has no icon resources).
# icns needs a standard size, hence -z.
if [ $SETUP = 0 ]; then
for icon in "$SRC"/goggame-*.ico "$SRC"/app/goggame-*.ico "$SRC"/data/icon.bmp ""; do [ -f "$icon" ] && break; done
[ -z "$icon" ] || sips -z 256 256 -s format icns "$icon" --out "$C/Resources/Noita.icns" >/dev/null ||
    echo "warning: couldn't convert $icon to an app icon"
fi

# The bundle's executable: point the launcher at the install, keep the display awake (with it asleep,
# SDL_GL_SwapWindow blocks on vsync) and log to ~/Library/Logs. NOITAFORGE_GAME_DIR/NOITAFORGE_* from the environment win.
if [ $SETUP = 0 ]; then q=$(printf %q "$SRC"); else q=""; fi
cat >"$C/MacOS/NoitaForge" <<EOF
#!/bin/bash
# Generated by noitaforge's tools/package_app.sh.
C="\$(cd "\$(dirname "\$0")/.." && pwd)"
GAME=$q  # the install this app was built from (empty in a --setup-app bundle)
[ -n "\$GAME" ] && export NOITAFORGE_GAME_DIR="\${NOITAFORGE_GAME_DIR:-\$GAME}"
BIN="\$C/Resources/pipeline/build/noitaforge"  # the wizard builds it there in every bundle kind;
# no fallback name beside the launcher: on a case-insensitive volume MacOS/noitaforge resolves to
# the launcher script itself, and caffeinate would re-exec this script forever.
GDIR=\$(cat "\$HOME/Library/Application Support/noitaforge/noita" 2>/dev/null | tr -d '\r\n')
D="\${NOITAFORGE_GAME_DIR:-\${GDIR:-\$HOME/Library/Application Support/noitaforge/game}}"
if [ ! -f "\$D/noita.exe" ] || [ ! -x "\$BIN" ]; then
    PIPE="\$C/Resources/pipeline"
    if [ -x "\$C/MacOS/Setup" ]; then
        # Glass setup UI: the same wizard with a visible face. Once the runtime build exists the
        # next launch falls through to the game; nothing here blocks on the GUI being present.
        export NOITAFORGE_PIPELINE="\$PIPE"
        exec "\$C/MacOS/Setup"
    fi
    if [ -x "\$PIPE/tools/first_run.sh" ]; then
        # Guided first-run setup, the published-app path: deps, game files, sound, build. It records the
        # game dir in ~/Library/Application Support/noitaforge/noita; re-resolve it here because this launch exported the stale one.
        # The wizard's words go to the user-folder log too: launched from Finder, stdout goes nowhere.
        mkdir -p "\$HOME/Library/Logs/noitaforge"
        NOITAFORGE_PIPELINE="\$PIPE" /bin/bash "\$PIPE/tools/first_run.sh" 2>&1 |
            tee -a "\$HOME/Library/Logs/noitaforge/setup.log"
        rc=\${PIPESTATUS[0]}
        [ "\$rc" = 0 ] || {
            /usr/bin/osascript -e "display alert \"Setup incomplete\" message \"Finish the steps the wizard printed, then open Noita again.\"" >/dev/null
            exit 1; }
        g=\$(cat "\$HOME/Library/Application Support/noitaforge/noita" 2>/dev/null | tr -d '\r\n')
        [ -n "\$g" ] && export NOITAFORGE_GAME_DIR="\$g"
    else
        /usr/bin/osascript -e "display alert \"Noita install not found\" message \"No noita.exe in \$D. Rebuild the app with tools/package_app.sh.\"" >/dev/null
        exit 1
    fi
fi
[ -f "\$C/Frameworks/libfmodstudio.dylib" ] && export NOITAFORGE_FMOD="\${NOITAFORGE_FMOD:-\$C/Frameworks}"
[ -f "\$C/Frameworks/libsteam_api.dylib" ] && export NOITAFORGE_STEAM="\${NOITAFORGE_STEAM:-\$C/Frameworks}"
$FPS
LOG="\$HOME/Library/Logs/noitaforge.log"
mkdir -p "\$HOME/Library/Logs"
for i in 4 3 2 1; do  # keep the last 5 launches' logs (a crash, a playtest): noitaforge.log.1 (newest) to .5
    [ -f "\$LOG.\$i" ] && mv -f "\$LOG.\$i" "\$LOG.\$((i + 1))"
done
[ -f "\$LOG" ] && mv -f "\$LOG" "\$LOG.1"
exec /usr/bin/caffeinate -d -u "\$BIN" "\$@" >"\$LOG" 2>&1
EOF
chmod +x "$C/MacOS/NoitaForge"
# The icon ships from assets/NoitaForge.icns (tools/make_icon.sh); a bundle without it just
# falls back to the generic app icon rather than failing.
if [ -f assets/NoitaForge.icns ]; then cp assets/NoitaForge.icns "$C/Resources/"; fi
if [ -f assets/icon-source.png ]; then cp assets/icon-source.png "$C/Resources/AppIcon.png"; fi

if [ $BUNDLE = 1 ]; then
    # The pipeline ships inside the app so a clean machine needs no repo clone. Derived artifacts
    # (build/, caches) are excluded: first_run builds them from the user's own licensed exe.
    mkdir -p "$C/Resources/pipeline/third_party"
    # capstone is not shipped: the engine links it statically and nothing in the bundle builds it.
    rsync -a --exclude build --exclude __pycache__ --exclude .git --exclude '*.pkl' --exclude '*.profraw' \
        --exclude capstone tools runtime docs pyproject.toml uv.lock third_party "$C/Resources/pipeline/"
    chmod +x "$C/Resources/pipeline/tools/"*.sh 2>/dev/null || true  # the wizard runs these directly
    # The build pipeline: one native binary, no interpreter. (build/ itself is never bundled.)
    [ -x build/engine ] || bash tools/build_engine.sh
    mkdir -p "$C/Resources/pipeline/build"
    cp build/engine "$C/Resources/pipeline/build/engine"
fi
if [ $SETUP = 1 ]; then
    # The glass setup UI (SwiftUI over the system glass material): the visible face of first_run.sh.
    # A packing machine without swiftc simply ships without it; the wrapper then falls back to the
    # headless wizard, which does everything this window does.
    if xcrun --find swiftc >/dev/null 2>&1; then
        if tools/build_setup_gui.sh >/dev/null 2>&1; then
            cp build/gui/Setup "$C/MacOS/Setup"
        else
            echo "warning: GUI compile failed; the bundle ships the headless wizard"
        fi
    fi
fi

cat >"$C/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>NoitaForge</string>
    <key>CFBundleIdentifier</key><string>local.noitaforge.NoitaForge</string>
    <key>CFBundleName</key><string>NoitaForge</string>
    <key>CFBundleIconFile</key><string>NoitaForge</string>
    <key>CFBundleDisplayName</key><string>NoitaForge</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$(git rev-parse --short HEAD)</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NoitaForgeGameDir</key><string>$(if [ $SETUP = 0 ]; then sed 's/&/\&amp;/g; s/</\&lt;/g' <<<"$SRC"; fi)</string>
</dict>
</plist>
EOF

# install_name_tool invalidated the linker's ad-hoc signatures; Apple silicon won't run unsigned code.
codesign -s - -f "$C/Frameworks/"*.dylib
if [ $SETUP = 0 ]; then codesign -s - -f "$C/MacOS/noitaforge"; fi
codesign -s - -f "$TMP"
rm -rf "$APP"
mv "$TMP" "$APP"
echo "$APP: game $SRC ($GAME_BUILD), FMOD $fmod, Steam $steam ($(du -sh "$APP" | cut -f1))"

# The app's save (AppData under ~/Library/Application Support/noitaforge, as runtime/shell32.c maps it).
SAVE="$HOME/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita/save00/mod_config.xml"
if [ $TELEMETRY = 1 ]; then
    rsync -a --delete tools/telemetry/ "$SRC/mods/noitaforge_telemetry/"
    if [ ! -f "$SAVE" ]; then
        echo "telemetry: installed, but there is no $SAVE yet: start the app once, quit, and run this again"
    elif grep -q 'name="noitaforge_telemetry"' "$SAVE"; then
        sed -i '' -E 's/<Mod enabled="[01]" name="noitaforge_telemetry"/<Mod enabled="1" name="noitaforge_telemetry"/' "$SAVE"
    else
        sed -i '' 's#</Mods>#  <Mod enabled="1" name="noitaforge_telemetry" settings_fold_open="0" workshop_item_id="0" >\
  </Mod>\
</Mods>#' "$SAVE"
    fi
    echo "telemetry: mods/noitaforge_telemetry in $SRC, enabled in the app's save"
fi
# The benchmark mods pin the seed (perfbench also floods the world): tools/perfbench.sh enables its mod only
# while it runs, but a killed run can leave it on; seedprint stays on until tools/determinism.sh remove.
for m in perfbench seedprint; do
    [ -d "$SRC/mods/$m" ] && grep -q "<Mod enabled=\"1\" name=\"$m\"" "$SAVE" 2>/dev/null &&
        echo "warning: the $m mod is installed in $SRC and enabled in the app's save (disable it in the mod menu or with its tool's remove)"
done
true
