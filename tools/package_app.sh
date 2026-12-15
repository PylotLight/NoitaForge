#!/usr/bin/env bash
# package_app.sh: build the runtime locally from a licensed install and wrap it in an app bundle.
# The recompiled code is derived from the game and never shipped; the bundle runs the game from the
# install in place (no game files copied).
# Usage: tools/package_app.sh [--no-build] [--fps] [--telemetry] [--bundle-pipeline] [--setup-app] [install dir]
#   install dir   defaults to the configured game dir (NOITAFORGE_GAME_DIR, then
#                 ~/Library/Application Support/noitaforge/noita, then the app-managed install)
#   output        $NOITAFORGE_APP, default build/NoitaForge.app
#   --no-build    reuse build/noitaforge (must be built from the same exe)
#   --bundle-pipeline  ship tools/, runtime/, third_party/ and the engine inside the app, so a clean
#                 machine needs no repo clone; the wizard builds the derived part on first run
#   --setup-app   distributable bundle: no install, no derived binary, SDL + engine bundled;
#                 the artifact make_dmg.sh turns into the release DMG
#   --fps         fps + worst frame time in the window title (NOITAFORGE_FPS=1; not in fullscreen)
#   --telemetry   --fps plus the playtest mod, so [fps] log lines name the frame and position
set -euo pipefail
cd "$(dirname "$0")/.."
. tools/noitaforge_env.sh
BUILD=1 FPS= TELEMETRY=0 BUNDLE=0 SETUP=0
while [ $# -gt 0 ]; do
    case "$1" in
    --no-build) BUILD=0 ;;
    --bundle-pipeline) BUNDLE=1 ;;
    --setup-app) SETUP=1; BUNDLE=1 ;;
    --fps) FPS=1 ;;
    --telemetry) FPS=1; TELEMETRY=1 ;;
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
cp build/noitaforge "$C/MacOS/noitaforge-game"  # distinct name: MacOS/NoitaForge is the launcher (case-insensitive APFS would collide)
sdl=$(otool -L build/noitaforge | awk '/libSDL2/ {print $1}')
cp -L "$sdl" "$C/Frameworks/"
chmod u+w "$C/Frameworks/$(basename "$sdl")"
codesign --remove-signature "$C/Frameworks/$(basename "$sdl")" 2>/dev/null || true # strip brew's sig first: patching a signed dylib warns
install_name_tool -id "@executable_path/../Frameworks/$(basename "$sdl")" "$C/Frameworks/$(basename "$sdl")"
codesign -s - -f "$C/Frameworks/$(basename "$sdl")"
codesign --remove-signature "$C/MacOS/noitaforge" 2>/dev/null || true
install_name_tool -change "$sdl" "@executable_path/../Frameworks/$(basename "$sdl")" "$C/MacOS/noitaforge-game"
fi
# A setup app bundles SDL itself (dylibs for the runtime, headers+lib for the wizard's build): the
# binary it builds on the user's machine gets its SDL paths rewritten to Frameworks by the wizard.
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
codesign --remove-signature "$C/Frameworks/$(basename "$sdl")" 2>/dev/null || true
install_name_tool -id "@executable_path/../Frameworks/$(basename "$sdl")" "$C/Frameworks/$(basename "$sdl")"
codesign -s - -f "$C/Frameworks/$(basename "$sdl")"
fi
# Homebrew's sdl2 is sdl2-compat, which dlopens SDL3 at runtime (not an otool dependency); among other places it
# looks for @loader_path/libSDL3.dylib, so that is where SDL3 goes.
if strings "$sdl" | grep -q '@loader_path/libSDL3.dylib'; then
    sdl3=$(dirname "$sdl")/libSDL3.dylib
    [ -f "$sdl3" ] || sdl3="$(brew --prefix sdl3)/lib/libSDL3.dylib"
    [ -f "$sdl3" ] || { echo "$sdl is sdl2-compat, but there is no SDL3 to bundle (brew install sdl3)"; exit 1; }
    cp -L "$sdl3" "$C/Frameworks/libSDL3.dylib"
    chmod u+w "$C/Frameworks/libSDL3.dylib"
    codesign --remove-signature "$C/Frameworks/libSDL3.dylib" 2>/dev/null || true
    install_name_tool -id "@loader_path/libSDL3.dylib" "$C/Frameworks/libSDL3.dylib"
    codesign -s - -f "$C/Frameworks/libSDL3.dylib"
fi
fmod=no
# FMOD is never bundled, local or distributable: bundles are native-only. The FMOD
# A/B comparison mode runs via the raw dev binary with NOITAFORGE_FMOD pointing at
# a locally obtained lib dir, never from inside a shipped bundle.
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

# The bundle's executable: the native launcher (tools/launcher.swift). It decides setup-vs-play
# at runtime, resolves the game dir (env -> baked install -> pointer file -> default), keeps the
# display awake and rotates the launch log -- no generated bash, no name that can resolve to
# the launcher itself.
[ -x build/native/Launcher ] || bash tools/build_setup_gui.sh
cp build/native/Launcher "$C/MacOS/NoitaForge"
chmod +x "$C/MacOS/NoitaForge"
# A local bundle without the bundled pipeline still needs the Mod Settings
# helpers beside the game binary (the Lua bridge looks in the exe dir first).
# Both are our own C binaries: bundles stay native-only, zero FMOD dylibs.
if [ $SETUP = 0 ] && [ $BUNDLE = 0 ]; then
    [ -x build/native/fmodprobe ] && [ -x build/native/engines_write ] || bash tools/build_setup_gui.sh
    cp build/native/fmodprobe build/native/engines_write "$C/MacOS/"
fi
if [ $SETUP = 0 ]; then printf '%s' "$SRC" >"$C/Resources/baked-game-dir"; fi
[ -z "$FPS" ] || printf 'NOITAFORGE_FPS=1\n' >"$C/Resources/baked-env"
# The icon ships from assets/NoitaForge.icns (tools/make_icon.sh); a bundle without it just
# falls back to the generic app icon rather than failing.
if [ -f assets/NoitaForge.icns ]; then cp assets/NoitaForge.icns "$C/Resources/"; fi
if [ -f assets/icon-source.png ]; then cp assets/icon-source.png "$C/Resources/AppIcon.png"; fi

if [ $BUNDLE = 1 ]; then
    # The pipeline ships inside the app so a clean machine needs no repo clone. Derived artifacts
    # (build/, caches) are excluded: the wizard builds them from the user's own licensed exe.
    mkdir -p "$C/Resources/pipeline/third_party"
    # capstone is not shipped: the engine links it statically and nothing in the bundle builds it.
    rsync -a --exclude build --exclude __pycache__ --exclude .git --exclude '*.pkl' --exclude '*.profraw' \
        --exclude capstone tools runtime docs pyproject.toml uv.lock third_party "$C/Resources/pipeline/"
    chmod +x "$C/Resources/pipeline/tools/"*.sh 2>/dev/null || true  # the wizard runs these directly
    # The build pipeline: one native binary, no interpreter. (build/ itself is never bundled.)
    [ -x build/engine ] || bash tools/build_engine.sh
    mkdir -p "$C/Resources/pipeline/build"
    cp build/engine "$C/Resources/pipeline/build/engine"
    # The wizard, the launcher and the app's own Inno Setup unpacker are native binaries the
    # bundle runs; ship them with the pipeline (zstd rides beside innoextract at @loader_path).
    mkdir -p "$C/Resources/pipeline/build/native"
    [ -x build/native/engines_write ] || bash tools/build_setup_gui.sh
    cp build/native/wizard build/native/Launcher build/native/fmodprobe build/native/engines_write "$C/Resources/pipeline/build/native/"
    [ -x build/native/innoextract ] || bash tools/build_innoextract.sh
    cp build/native/innoextract build/native/libzstd.1.dylib "$C/Resources/pipeline/build/native/"
fi
if [ $SETUP = 1 ]; then
    # The glass setup UI (SwiftUI over the system glass material): the visible face of the wizard.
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

# the setup window's footer shows this: release tag as the version, commit as the build
TAG=$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')
[ -n "$TAG" ] || TAG=0
COMMIT=$(git rev-parse --short HEAD)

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
    <key>CFBundleShortVersionString</key><string>$TAG</string>
    <key>CFBundleVersion</key><string>$COMMIT</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NoitaForgeGameDir</key><string>$(if [ $SETUP = 0 ]; then sed 's/&/\&amp;/g; s/</\&lt;/g' <<<"$SRC"; fi)</string>
</dict>
</plist>
EOF

# install_name_tool invalidated the linker's ad-hoc signatures; Apple silicon won't run unsigned code.
codesign -s - -f "$C/Frameworks/"*.dylib
if [ $SETUP = 0 ]; then codesign -s - -f "$C/MacOS/noitaforge-game"; fi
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
# The engines settings mod (Pass 56 B3 fallback surface): Options > Mod
# Settings > NoitaForge > Engines, on local bundles with a real install.
# (A --setup-app bundle has no install on the packaging machine; the mod
# rides in the bundled pipeline tools/ instead. Title readout remains the
# fallback when the mod is unavailable/disabled.)
if [ $SETUP = 0 ]; then
rsync -a --delete tools/noitaforge_engines/ "$SRC/mods/noitaforge_engines/"
# Opt-out preserved (PR review H3): an explicitly disabled entry stays
# disabled; a missing save is reported loudly below, never silently
# skipped or force-enabled.
if [ ! -f "$SAVE" ]; then
    echo "engines: mod installed in $SRC/mods/noitaforge_engines but NOT enabled: no save at $SAVE yet."
    echo "engines: start the game once, then re-run packaging (or enable NoitaForge Engines in the Mods menu)."
elif grep -q 'enabled="0" name="noitaforge_engines"' "$SAVE"; then
    echo "engines: mod installed in $SRC/mods/noitaforge_engines; left DISABLED as set in your save (enable in the Mods menu)"
elif grep -q 'name="noitaforge_engines"' "$SAVE"; then
    sed -i '' -E 's/<Mod enabled="[01]" name="noitaforge_engines"/<Mod enabled="1" name="noitaforge_engines"/' "$SAVE"
    echo "engines: mods/noitaforge_engines in $SRC, enabled in the app's save"
else
    sed -i '' 's#</Mods>#  <Mod enabled="1" name="noitaforge_engines" settings_fold_open="0" workshop_item_id="0" >\
  </Mod>\
</Mods>#' "$SAVE"
    echo "engines: mods/noitaforge_engines in $SRC, enabled in the app's save"
fi
fi
# The benchmark mods pin the seed (perfbench also floods the world): tools/perfbench.sh enables its mod only
# while it runs, but a killed run can leave it on; seedprint stays on until tools/determinism.sh remove.
for m in perfbench seedprint; do
    [ -d "$SRC/mods/$m" ] && grep -q "<Mod enabled=\"1\" name=\"$m\"" "$SAVE" 2>/dev/null &&
        echo "warning: the $m mod is installed in $SRC and enabled in the app's save (disable it in the mod menu or with its tool's remove)"
done
true
