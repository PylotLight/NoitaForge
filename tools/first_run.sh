#!/usr/bin/env bash
# Guided first-run setup: the difference between the published app and a repo clone.
# Idempotent and resumable -- every step skips itself once its precondition holds, so re-running after a
# failure picks up where it stopped. Steps: deps, game files, sound (optional), build, handoff.
#
#   tools/first_run.sh            interactive: prompts on a TTY, macOS dialogs without one
#   tools/first_run.sh --game-dir DIR --fmod sound.dmg --gog setup_noita_....exe --yes
#                                 fully automated: no prompts at all (scriptable, CI-friendly)
#   MINA4MAC_NONINTERACTIVE=1     print the exact commands for anything unsatisfied and exit 1
#
# A machine-readable twin of the human lines lands in build/wizard_progress.tsv (epoch, step,
# status) so the GUI can tail progress instead of scraping stdout.
#
# The game dir, once found, is written to ~/.mina4macrc (tools/mina4mac_env.sh reads it), so neither the
# config nor the environment is ever hand-edited. The build step lifts and compiles the derived chunks from
# the user's licensed noita.exe: that part can never ship prebuilt (derived code is not redistributable),
# everything else ships inside the app bundle (MINA4MAC_PIPELINE, set by the packaged wrapper).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$(pwd)
PIPE=${MINA4MAC_PIPELINE:-$ROOT}
# MINA4MAC_PIPELINE pointing at another tree (a bundle's pipeline, or a mis-set env): that is the tree
# we build in and inspect, not the one this copy of the script lives in. Without this, a repo copy of
# the wizard run with a bundle's PIPE would check and rewrite the REPO's build.
[ -f "$PIPE/tools/build_all.py" ] && ROOT="$PIPE"
NI=${MINA4MAC_NONINTERACTIVE:-0}
GAME_ARG="" FMOD_ARG="" GOG_ARG="" STEAM_DYLIB="" STEAM_DEPOT=0 YES=0
while [ $# -gt 0 ]; do
    case "$1" in
    --game-dir) GAME_ARG=${2:?--game-dir needs a path}; shift ;;
    --fmod)     FMOD_ARG=${2:?--fmod needs a path}; shift ;;
    --gog)      GOG_ARG=${2:?--gog needs a path to the offline installer}; shift ;;
    --steam-dylib) STEAM_DYLIB=${2:?--steam-dylib needs a path to libsteam_api.dylib}; shift ;;
    --steam-depot) STEAM_DEPOT=1 ;;
    -y|--yes)   YES=1 ;;
    *)          echo "first-run: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

say()  { echo "first-run: $*"; }
die()  { echo "first-run: $*" >&2; exit 1; }
progress() {  # progress <step> <status>: machine-readable twin of say(), for a GUI to tail
    mkdir -p "$ROOT/build"
    printf '%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" >>"$ROOT/build/wizard_progress.tsv"
}
ask()  {  # ask <question> -> answer on stdout; TTY prompt, else an osascript dialog
    if [ -t 0 ]; then read -r -p "first-run: $1 " REPLY; echo "$REPLY"
    else /usr/bin/osascript -e "text returned of (display dialog \"$1\" default answer \"\")"; fi
}
confirm() {  # confirm <question> -> 0 yes / 1 no
    if [ -t 0 ]; then read -r -p "first-run: $1 [y/N] " REPLY; case $REPLY in [yY]*) return 0;; *) return 1;; esac
    else /usr/bin/osascript -e "button returned of (display dialog \"$1\" buttons {\"No\",\"Yes\"} default button \"No\")" | grep -q Yes; fi
}
pick_dir() {  # pick_dir <question> -> POSIX path
    if [ -t 0 ]; then ask "$1"; else
        /usr/bin/osascript -e "POSIX path of (choose folder with prompt \"$1\")"; fi
}
pick_file() {  # pick_file <question> -> POSIX path
    if [ -t 0 ]; then ask "$1"; else
        /usr/bin/osascript -e "POSIX path of (choose file with prompt \"$1\")"; fi
}

# --- 1. deps: clang (the one external ask), and a python that can run the pipeline -------------------
if ! command -v clang >/dev/null 2>&1; then
    say "clang missing: Command Line Tools are the one thing this app cannot bundle."
    if [ "$NI" = 1 ]; then die "run: xcode-select --install"; fi
    say "opening the Apple installer dialog; finish it, then re-run this app."
    /usr/bin/xcode-select --install >/dev/null 2>&1 || true
    /usr/bin/osascript -e 'display dialog "Finish the Command Line Tools installer Apple just opened, then open Noita again." buttons {"OK"}' >/dev/null 2>&1
    exit 1
fi
PY=()  # the command that runs python: the bundle's venv, uv's project env, or the system one
if [ -x "$PIPE/venv/bin/python" ]; then PY=("$PIPE/venv/bin/python")
elif command -v uv >/dev/null 2>&1; then PY=(uv run python)
elif [ -x "$PIPE/tools/python/bin/python3" ]; then PY=("$PIPE/tools/python/bin/python3")
elif command -v python3 >/dev/null 2>&1; then PY=(python3)
else die "no python: install uv (brew install uv) or re-package the app with a bundled interpreter"; fi
[ -d "$PIPE/sdl/include" ] && export MINA4MAC_SDL_PREFIX="$PIPE/sdl"  # bundled SDL: no brew needed
say "deps ok (clang; runner: ${PY[*]})"

# --- 2. game files: the user's own licensed install, pinned-build checked ----------------------------
. "$PIPE/tools/mina4mac_env.sh" 2>/dev/null || true
GAME=${GAME_ARG:-${MINA4MAC_GAME_DIR:-}}
progress game running
# A GOG offline installer given up front: unpack it (the download itself needs your gog.com
# account, so it stays with you) instead of asking for a folder afterwards.
if [ -n "$GOG_ARG" ]; then
    command -v innoextract >/dev/null 2>&1 || die "innoextract missing: brew install innoextract"
    [ -f "$GOG_ARG" ] || die "no file at $GOG_ARG"
    GOG_TARGET=${GAME_ARG:-$HOME/Games/Noita}
    say "unpacking $GOG_ARG into $GOG_TARGET"
    innoextract -e "$GOG_TARGET" "$GOG_ARG" || die "innoextract failed"
    GAME=$GOG_TARGET
fi
# A Steam console copy may already be on disk: offer it instead of asking.
DEPOT=0
if { [ -z "$GAME" ] || [ ! -f "$GAME/noita.exe" ]; } && [ -z "$GOG_ARG" ]; then
    for d in "$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_881100/depot_881101" \
             "$HOME/Library/Application Support/Steam/steamapps/content/app_881100/depot_881101"; do
        [ -f "$d/noita.exe" ] || continue
        say "Steam depot copy already on disk at $d"
        if [ "$NI" = 1 ] || [ "$YES" = 1 ] || confirm "use it as the game dir?"; then GAME=$d; DEPOT=1; fi
        break
    done
    # Steam route without credentials: the user's Steam client is already logged in, so the depot
    # download goes through its console -- no steamcmd, no password anywhere in this app. We put the
    # command on the clipboard, open the console, and wait for the depot to land on disk.
    if { [ -z "$GAME" ] || [ ! -f "$GAME/noita.exe" ]; } && [ "$STEAM_DEPOT" = 1 ]; then
        [ -d "/Applications/Steam.app" ] || [ -d "$HOME/Library/Application Support/Steam" ] ||
            die "--steam-depot: no Steam install found on this machine"
        printf 'download_depot 881100 881101' | pbcopy
        open "steam://open/console" >/dev/null 2>&1 || say "could not open steam://open/console"
        say "the command 'download_depot 881100 881101' is on the clipboard: paste it into the"
        say "Steam console (Cmd+V, Enter) and let it download; waiting up to 10 min for the depot..."
        waited=0
        while [ "$waited" -lt 600 ]; do
            for d in "$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_881100/depot_881101" \
                     "$HOME/Library/Application Support/Steam/steamapps/content/app_881100/depot_881101"; do
                [ -f "$d/noita.exe" ] || continue
                say "depot downloaded: $d"
                GAME=$d; DEPOT=1; break 2
            done
            sleep 5; waited=$((waited + 5))
        done
        [ "$DEPOT" = 1 ] || die "no depot after 10 min: check the Steam console, then re-run"
    fi
fi
# Depots are download caches Steam/steamcmd may clean: move the chosen one somewhere permanent.
if [ "$DEPOT" = 1 ] && [ ! -f "$HOME/Games/Noita/noita.exe" ]; then
    say "copying the depot to $HOME/Games/Noita (download caches get cleaned)"
    ditto "$GAME" "$HOME/Games/Noita" || die "ditto failed"
    GAME="$HOME/Games/Noita"
fi
if [ -z "$GAME" ] || [ ! -f "$GAME/noita.exe" ]; then
    say "no Noita install found yet. The app uses YOUR licensed copy; nothing is redistributed."
    if [ "$NI" = 1 ]; then die "set MINA4MAC_GAME_DIR, or pass --game-dir / --gog (see README: Steam console copy or GOG offline installer)"; fi
    say "or pass --steam-depot (your logged-in Steam client does the download: clipboard, console, wait),"
    say "--gog <offline installer>, or point the app at a folder holding noita.exe."
    if [ "$NI" != 1 ] && confirm "open the Steam console now?"; then open "steam://open/console" >/dev/null 2>&1 || say "could not open steam://open/console"; fi
    GAME=$(pick_dir "Folder holding Noita's Windows files (with noita.exe)")
    [ -f "$GAME/noita.exe" ] || die "no noita.exe in '$GAME'"
fi
progress game done
build=$("${PY[@]}" -c 'import sys; sys.path.insert(0, sys.argv[1]); import pe; print(pe.game_build())' "$PIPE/tools" 2>/dev/null) || build=""
case $build in
    gog|steam) say "game: $GAME (supported $build build, Jan 25 2025)" ;;
    *) die "$GAME/noita.exe is not a supported build (Noita, Build Jan 25 2025, GOG or Steam; tools/pe.py BUILDS)" ;;
esac
grep -q '^MINA4MAC_GAME_DIR=' "$HOME/.mina4macrc" 2>/dev/null &&
    sed -i '' -E "s|^MINA4MAC_GAME_DIR=.*|MINA4MAC_GAME_DIR=$GAME|" "$HOME/.mina4macrc" ||
    echo "MINA4MAC_GAME_DIR=$GAME" >>"$HOME/.mina4macrc"
say "game dir recorded in ~/.mina4macrc"

# --- 3. sound (optional): FMOD dylibs from a user-owned installer -----------------------------------
if [ ! -f "$ROOT/build/fmod_api/lib/libfmodstudio.dylib" ]; then
    say "sound is optional (silent stub without it). FMOD needs your own Mac installer from fmood.com."
    if [ -n "$FMOD_ARG" ]; then
        [ -f "$FMOD_ARG" ] || die "no file at $FMOD_ARG"
        "$PIPE/tools/setup_fmod.sh" "$FMOD_ARG" || die "setup_fmod failed"
    elif [ "$YES" = 1 ] || [ "$NI" = 1 ]; then
        say "sound: skipped (silent stub; run tools/setup_fmod.sh <dmg> later for audio)"
    elif confirm "set up FMOD sound now?"; then
        dmg=$(pick_file "fmodstudioapi201XXmac-installer.dmg")
        [ -f "$dmg" ] && "$PIPE/tools/setup_fmod.sh" "$dmg" || say "skipped (no dmg given)"
    else say "skipped"; fi
else say "sound: FMOD dylibs present"; fi

# --- 3b. Steam features (optional): your own Steamworks dylib, Steam builds only ---------------
if [ "$build" = steam ] && [ ! -f "$ROOT/build/steam_api/libsteam_api.dylib" ]; then
    if [ -n "$STEAM_DYLIB" ]; then
        "$PIPE/tools/setup_steam.sh" "$STEAM_DYLIB" || die "setup_steam failed"
    elif [ "$YES" = 1 ] || [ "$NI" = 1 ]; then
        say "steam: offline (silent stub); pass --steam-dylib or run tools/setup_steam.sh later for Steam features"
    elif confirm "set up Steam features with your Steamworks dylib?"; then
        dy=$(pick_file "libsteam_api.dylib from Steamworks SDK 1.57")
        [ -f "$dy" ] && "$PIPE/tools/setup_steam.sh" "$dy" || say "skipped (no dylib given)"
    else say "steam: offline"; fi
else say "steam: dylib present, or GOG build (not needed)"; fi

# --- 4. build: lift + compile + link the derived core from the user's exe ---------------------------
if [ -x "$ROOT/build/mina4mac" ]; then
    newer=$(find "$PIPE/runtime" -name '*.c' -newer "$ROOT/build/mina4mac" 2>/dev/null | head -1)
    [ -z "$newer" ] && say "build: up to date" || say "build: stale ($newer), rebuilding"
    if [ -n "$newer" ] && [ "$NI" = 1 ]; then die "run: tools/mina4mac.sh build"; fi
    if [ -n "$newer" ]; then
        MINA4MAC_GAME_DIR="$GAME" "${PY[@]}" "$PIPE/tools/build_all.py" || die "build failed"
    fi
else
    [ "$NI" = 1 ] && die "run: tools/mina4mac.sh build"
    say "building the runtime from your files (a few minutes; the window stays responsive)."
    # The same prerequisites package_app.sh applies: cached analysis (discover.pkl, ...) is per
    # noita.exe, so drop it when the exe changes, and discover what is missing.
    EXE_SHA=$(shasum -a 256 "$GAME/noita.exe" | cut -d' ' -f1)
    if [ "$(cat "$ROOT/build/noita/exe.sha256" 2>/dev/null)" != "$EXE_SHA" ]; then
        rm -rf "$ROOT/build/noita"
        mkdir -p "$ROOT/build/noita" && echo "$EXE_SHA" >"$ROOT/build/noita/exe.sha256"
    fi
    for m in noita msvcp120; do
        [ -f "$ROOT/build/$m/discover.pkl" ] || "${PY[@]}" "$PIPE/tools/discover.py" "$m" || die "discover $m failed"
    done
    progress build running
    MINA4MAC_GAME_DIR="$GAME" "${PY[@]}" "$PIPE/tools/build_all.py" || { progress build failed; die "build failed"; }
    progress build done
fi
# Inside an app bundle: repoint the built binary's SDL paths at the bundle's Frameworks and ad-hoc
# sign it (Apple silicon refuses to run it otherwise); sdl2-compat dlopens SDL3 by @loader_path, so
# that dylib sits next to the binary.
if [ -f "$PIPE/../../Info.plist" ]; then  # inside an app bundle: pipeline is two levels under Contents
    # Point SDL deps at the binary's own directory and put the dylibs beside it (@loader_path):
    # Frameworks sits several levels up, a relative @executable_path is brittle, and on a clean
    # machine the brew install names the binary was linked against do not exist at all.
    for l in $(otool -L "$ROOT/build/mina4mac" | awk '/libSDL/ {print $1}'); do
        b=$(basename "$l")
        install_name_tool -change "$l" "@loader_path/$b" "$ROOT/build/mina4mac"
        [ -f "$PIPE/../../Frameworks/$b" ] && cp -L "$PIPE/../../Frameworks/$b" "$ROOT/build/"
    done
    [ -f "$PIPE/../../Frameworks/libSDL3.dylib" ] && cp "$PIPE/../../Frameworks/libSDL3.dylib" "$ROOT/build/"
    codesign -s - -f "$ROOT/build/mina4mac"
fi

say "setup complete; launching Noita.app again starts the game."