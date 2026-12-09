#!/usr/bin/env bash
# Guided first-run setup: the difference between the published app and a repo clone.
# Idempotent and resumable -- every step skips itself once its precondition holds, so re-running after a
# failure picks up where it stopped. Steps, in the order they run: deps, game files, build,
# then the optional extras (sound, Steam features) once a working build exists.
#
#   tools/first_run.sh            interactive: prompts on a TTY, macOS dialogs without one
#   tools/first_run.sh --game-dir DIR --fmod sound.dmg --gog setup_noita_....exe --yes
#                                 fully automated: no prompts at all (scriptable, CI-friendly)
#   NOITAFORGE_NONINTERACTIVE=1     print the exact commands for anything unsatisfied and exit 1
#
# A machine-readable twin of the human lines lands in build/wizard_progress.tsv (epoch, step,
# status) so the GUI can tail progress instead of scraping stdout.
#
# The game dir, once found, is written to ~/Library/Application Support/noitaforge/noita (a one-line file tools/noitaforge_env.sh reads), so neither the
# config nor the environment is ever hand-edited. The build step lifts and compiles the derived chunks from
# the user's licensed noita.exe: that part can never ship prebuilt (derived code is not redistributable),
# everything else ships inside the app bundle (NOITAFORGE_PIPELINE, set by the packaged wrapper).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT=$(pwd)
PIPE=${NOITAFORGE_PIPELINE:-$ROOT}
# NOITAFORGE_PIPELINE pointing at another tree (a bundle's pipeline, or a mis-set env): that is the tree
# we build in and inspect, not the one this copy of the script lives in. Without this, a repo copy of
# the wizard run with a bundle's PIPE would check and rewrite the REPO's build.
[ -d "$PIPE/runtime" ] && ROOT="$PIPE"
NI=${NOITAFORGE_NONINTERACTIVE:-0}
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

# The wizard's real stdout, saved at startup: protocol question lines go here and nowhere else.
# pick_dir/pick_file are called as $(...) captures, so a protocol line printed to the plain
# stdout would land in the answer variable instead of reaching the GUI (it did, once).
exec 3>&1
say()  { echo "first-run: $*"; }
die()  { echo "first-run: $*" >&2; exit 1; }
progress() {  # progress <step> <status>: machine-readable twin of say(), for a GUI to tail
    mkdir -p "$ROOT/build"
    printf '%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" >>"$ROOT/build/wizard_progress.tsv"
}
# This run owns the progress file: truncate at start so a killed run's half-written statuses
# never spin forever in a later window.
: >"$ROOT/build/wizard_progress.tsv" 2>/dev/null || true
# Question channels, in order of preference: the glass GUI speaks a line protocol over our
# stdin/stdout (it owns both pipes and renders the question natively inside its own window),
# a TTY prompts on the terminal, and a headless run without either falls back to macOS
# dialogs. Protocol lines: "@@confirm <q>", "@@text <q>", "@@pickdir <q>", "@@pickfile <q>",
# "@@choice <prompt>||<option>||<option>...", "@@explain <title>||<body>||<url>||<ext>";
# the answer comes back one line on stdin.
PROTOCOL=${NOITAFORGE_GUI_PROTOCOL:-0}
ask()  {  # ask <question> -> answer on stdout
    if [ "$PROTOCOL" = 1 ]; then
        printf '@@text %s\n' "$1" >&3; read -r REPLY || REPLY=""; echo "$REPLY"
    elif [ -t 0 ]; then read -r -p "first-run: $1 " REPLY; echo "$REPLY"
    else /usr/bin/osascript -e "text returned of (display dialog \"$1\" default answer \"\")"; fi
}
confirm() {  # confirm <question> -> 0 yes / 1 no (newlines travel as \n: the protocol is line-based)
    if [ "$PROTOCOL" = 1 ]; then
        printf '@@confirm %s\n' "${1//$'\n'/\n}" >&3; read -r REPLY || REPLY=""
        case $REPLY in [yY]*) return 0;; *) return 1;; esac
    elif [ -t 0 ]; then read -r -p "first-run: $1 [y/N] " REPLY; case $REPLY in [yY]*) return 0;; *) return 1;; esac
    else /usr/bin/osascript -e "button returned of (display dialog \"$1\" buttons {\"No\",\"Yes\"} default button \"No\")" | grep -q Yes; fi
}
pick_dir() {  # pick_dir <question> -> POSIX path
    if [ "$PROTOCOL" = 1 ]; then
        printf '@@pickdir %s\n' "$1" >&3; read -r REPLY || REPLY=""; echo "$REPLY"
    elif [ -t 0 ]; then ask "$1"; else
        /usr/bin/osascript -e "POSIX path of (choose folder with prompt \"$1\")"; fi
}
pick_file() {  # pick_file <question> -> POSIX path
    if [ "$PROTOCOL" = 1 ]; then
        printf '@@pickfile %s\n' "$1" >&3; read -r REPLY || REPLY=""; echo "$REPLY"
    elif [ -t 0 ]; then ask "$1"; else
        /usr/bin/osascript -e "POSIX path of (choose file with prompt \"$1\")"; fi
}
explain() {  # explain <title> <body> <url> <ext> <keep|skip> -> chosen path, "" when nothing chosen
    # For the extras a user has to download themselves (account-gated, never redistributable):
    # the GUI shows an explaining card with the download page beside the picker; the CLI tells
    # the same story and reads a path. "skip" offers a Skip button; "keep" does not -- the
    # caller decides whether an empty answer repeats the card or ends the step.
    if [ "$PROTOCOL" = 1 ]; then
        printf '@@explain %s||%s||%s||%s||%s\n' "$1" "$2" "$3" "$4" "$5" >&3
        read -r REPLY || REPLY="__closed__"  # stdin gone: the window closed, not a skip
        echo "$REPLY"
    else
        say "$1"
        say "$2"
        say "Download page: $3"
        read -r -p "first-run: path to the $4, or Enter when done " REPLY || REPLY=""
        echo "$REPLY"
    fi
}

# --- game-acquisition helpers -------------------------------------------------------------------------
STEAM_DEPOT_DIRS=("$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_881100/depot_881101"
                  "$HOME/Library/Application Support/Steam/steamapps/content/app_881100/depot_881101")
steam_installed() { [ -d "/Applications/Steam.app" ] || [ -d "$HOME/Library/Application Support/Steam" ]; }

steam_download() {  # The user's logged-in Steam client does the download through its console: no
    # steamcmd, no password anywhere in this app. The app opens Steam ready, hands the paste
    # command to the glass window (copy button, live download status, a Continue button), and
    # from then on only watches: it continues by itself when noita.exe lands. Sets GAME + DEPOT
    # on success.
    steam_installed || { say "no Steam install found on this machine"; return 1; }
    pgrep -f "MacOS/steam_osx" >/dev/null 2>&1 || {
        say "starting Steam (a first launch takes a moment)..."
        open -a Steam; sleep 12
    }
    printf 'download_depot 881100 881101' | pbcopy
    open "steam://open/console" >/dev/null 2>&1 || say "could not open steam://open/console"
    local waited=0 d sig="" size="" last=""
    if [ "$PROTOCOL" = 1 ]; then
        printf '@@steam %s\n' "download_depot 881100 881101" >&3
        printf '@@steamstat %s\n' "waiting for the download to start..." >&3
        while [ "$waited" -lt 1800 ]; do
            for d in "${STEAM_DEPOT_DIRS[@]}"; do
                [ -f "$d/noita.exe" ] || continue
                say "depot downloaded: $d"
                printf '@@steamclosed\n' >&3
                GAME=$d; DEPOT=1; return 0
            done
            # live tracker: re-measure every tick and report whenever the size moves, so the
            # window's status line tracks the download instead of sitting static
            size=$(du -sm "${STEAM_DEPOT_DIRS[0]}" "${STEAM_DEPOT_DIRS[1]}" 2>/dev/null | awk '{s+=$1} END {print s}')
            sig="watching the download..."
            [ -n "$size" ] && [ "$size" -gt 0 ] 2>/dev/null && sig="download in progress: ${size} MB so far"
            if [ "$sig" != "$last" ]; then printf '@@steamstat %s\n' "$sig" >&3; last=$sig; fi
            read -r -t 5 sig || sig=""   # doubles as the loop sleep; "done" = the Continue button
            if [ "$sig" = "done" ]; then
                printf '@@steamstat %s\n' "continue pressed: no depot on disk yet -- still watching" >&3
            fi
            waited=$((waited + 5))
        done
        printf '@@steamclosed\n' >&3
        say "gave up watching after 30 min. The download may still be running in Steam: let it finish"
        say "and re-run this app -- it finds a finished depot copy on disk and carries on."
        return 1
    fi
    # terminal / headless: the same watch, narrated on stdout
    say "Steam's console is open (the CONSOLE tab of the Steam window). The command"
    say "'download_depot 881100 881101' is on the clipboard: paste it there (Cmd+V, Enter)."
    say "From now on this step only watches the download -- no further input from you needed."
    while [ "$waited" -lt 1800 ]; do
        for d in "${STEAM_DEPOT_DIRS[@]}"; do
            [ -f "$d/noita.exe" ] || continue
            say "depot downloaded: $d"
            GAME=$d; DEPOT=1; return 0
        done
        sleep 5; waited=$((waited + 5))
    done
    say "gave up watching after 30 min. The download may still be running in Steam: let it finish"
    say "and re-run this app -- it finds a finished depot copy on disk and carries on."
    return 1
}

choose_game_route() {  # ONE question with ONE action -- never a folder picker while the console
    # opens (the old flow did both, which read as contradictory). Sets ROUTE: steam|dir|gog|"".
    local opts=() routes=() o r i list="" sel=""
    # Steam is always offered: picking it without a Steam install is a clear error (below),
    # not a silently missing option.
    # Clean short buttons; the explanation lives in the prompt, and each route's own card
    # carries its next step (Steam detects a finished download, GOG opens the picker).
    opts+=("Steam"); routes+=("steam")
    opts+=("GOG"); routes+=("gog")
    ROUTE=""
    if [ "$PROTOCOL" = 1 ]; then
        local joined="" sel
        for o in "${opts[@]}"; do joined="$joined||$o"; done
        printf '@@choice %s||%s\n' "How should NoitaForge get Noita for you? Steam: your logged-in client does the download (you paste one command). GOG: you hand over an offline installer from gog.com." "${joined#||}" >&3
        read -r sel || sel=""
        i=1
        for o in "${opts[@]}"; do
            [ "$o" = "$sel" ] && ROUTE=${routes[$((i - 1))]}
            i=$((i + 1))
        done
        return 0
    fi
    if [ -t 0 ]; then
        say "How should NoitaForge get Noita for you? Steam: your logged-in client does the download (you paste one command). GOG: you hand over an offline installer from gog.com."
        i=1
        for o in "${opts[@]}"; do say "  [$i] $o"; i=$((i + 1)); done
        say "  [0] Cancel"
        read -r -p "first-run: choice [0-${#opts[@]}] " r || r=""
        if [ -n "$r" ] && [ "$r" -ge 1 ] 2>/dev/null && [ "$r" -le "${#opts[@]}" ] 2>/dev/null; then
            ROUTE=${routes[$((r - 1))]}
        fi
    else
        for o in "${opts[@]}"; do list="$list\"$o\", "; done
        list="[${list%, }]"
        sel=$(/usr/bin/osascript -e "choose from list $list with prompt \"How should NoitaForge get Noita for you?\" default items 1" 2>/dev/null) || sel=""
        i=1
        for o in "${opts[@]}"; do
            [ "$o" = "$sel" ] && ROUTE=${routes[$((i - 1))]}
            i=$((i + 1))
        done
    fi
}

# --- 1. deps: clang (the one external ask) and the native engine -----------------------------------
if ! command -v clang >/dev/null 2>&1; then
    say "clang missing: Command Line Tools are the one thing this app cannot bundle."
    if [ "$NI" = 1 ]; then die "run: xcode-select --install"; fi
    say "opening the Apple installer dialog; finish it, then re-run this app."
    /usr/bin/xcode-select --install >/dev/null 2>&1 || true
    /usr/bin/osascript -e 'display dialog "Finish the Command Line Tools installer Apple just opened, then open Noita again." buttons {"OK"}' >/dev/null 2>&1
    exit 1
fi
# The build pipeline is the native engine: no interpreter ships with the app anymore. A bundle
# carries a prebuilt one (Resources/pipeline/build/engine); a repo checkout builds it on demand.
ENGINE=""
if [ -x "$PIPE/build/engine" ]; then ENGINE="$PIPE/build/engine"
elif [ -x "$ROOT/build/engine" ]; then ENGINE="$ROOT/build/engine"
elif [ -x "$ROOT/tools/build_engine.sh" ]; then
    say "building the engine (one time)..."
    bash "$ROOT/tools/build_engine.sh" >/dev/null || die "engine build failed (needs Xcode's swiftc)"
    ENGINE="$ROOT/build/engine"
fi
[ -n "$ENGINE" ] || die "no engine: run tools/build_engine.sh, or re-package the app"
[ -d "$PIPE/sdl/include" ] && export NOITAFORGE_SDL_PREFIX="$PIPE/sdl"  # bundled SDL: no brew needed
say "deps ok (clang; engine: $ENGINE)"

# --- 2. game files: the user's own licensed install, pinned-build checked ----------------------------
. "$PIPE/tools/noitaforge_env.sh" 2>/dev/null || true
GAME=${GAME_ARG:-${NOITAFORGE_GAME_DIR:-}}
# Where a downloaded copy becomes permanent: under the app's support dir, not ~/Games. Steam may
# clean its download caches at any time, and modders who keep their own install just point
# NOITAFORGE_GAME_DIR at it -- the app never needs a user-visible game folder of its own.
GAME_PERSIST="$HOME/Library/Application Support/noitaforge/game"
progress game running
# A GOG offline installer given up front: unpack it (the download itself needs your gog.com
# account, so it stays with you) instead of asking for a folder afterwards.
if [ -n "$GOG_ARG" ]; then
    command -v innoextract >/dev/null 2>&1 || die "innoextract missing: brew install innoextract"
    [ -f "$GOG_ARG" ] || die "no file at $GOG_ARG"
    GOG_TARGET=${GAME_ARG:-$GAME_PERSIST}
    say "unpacking $GOG_ARG into $GOG_TARGET"
    innoextract -e "$GOG_TARGET" "$GOG_ARG" || die "innoextract failed"
    GAME=$GOG_TARGET
fi
DEPOT=0
if { [ -z "$GAME" ] || [ ! -f "$GAME/noita.exe" ]; } && [ -z "$GOG_ARG" ]; then
    # Context first: how should the game arrive? Only the Steam route can make use of a
    # download already in Steam's content cache, so the depot question lives under it and
    # never orphans itself in front of the route choice.
    if [ "$STEAM_DEPOT" = 1 ]; then
        ROUTE=steam
    else
        say "no Noita install found yet. The app uses YOUR licensed copy; nothing is redistributed."
        if [ "$NI" = 1 ]; then die "set NOITAFORGE_GAME_DIR, or pass --game-dir DIR / --gog INSTALLER / --steam-depot (see README)"; fi
        choose_game_route
    fi
    case ${ROUTE:-} in
    steam)
        steam_installed || die "Steam does not appear to be installed on this Mac: install it from steam.com, or re-run and pick another route"
        for d in "${STEAM_DEPOT_DIRS[@]}"; do
            [ -f "$d/noita.exe" ] || continue
            say "Steam depot copy already on disk at $d"
            if [ "$NI" = 1 ] || [ "$YES" = 1 ] || confirm "You chose Steam, and Steam has already finished a Noita download on this Mac. The finished files are here:
$d
Use them as your game folder?
(Copies and verifies them first. No downloads a fresh copy.)"; then GAME=$d; DEPOT=1; fi
            break
        done
        if { [ -z "$GAME" ] || [ ! -f "$GAME/noita.exe" ]; }; then
            steam_download || die "Steam download did not complete; re-run with --steam-depot when ready"
        fi ;;
    dir)
        GAME=$(pick_dir "Choose the folder that contains Noita's files (the one with noita.exe)")
        [ -f "$GAME/noita.exe" ] || die "no noita.exe in '$GAME'" ;;
    gog)
        command -v innoextract >/dev/null 2>&1 || die "innoextract missing: brew install innoextract"
        GOG_PICK=$(pick_file "Choose Noita's GOG offline installer (.exe or .zip)")
        [ -f "$GOG_PICK" ] || die "no file at '$GOG_PICK'"
        innoextract -e "$GAME_PERSIST" "$GOG_PICK" || die "innoextract failed"
        GAME="$GAME_PERSIST" ;;
    *) die "setup stopped: no game source chosen (re-run this app when you are ready)" ;;
    esac
fi
# Depots are download caches Steam/steamcmd may clean: move the chosen one somewhere permanent.
if [ "$DEPOT" = 1 ] && [ ! -f "$GAME_PERSIST/noita.exe" ]; then
    say "copying the depot to $GAME_PERSIST (Steam may clean its download caches)"
    ditto "$GAME" "$GAME_PERSIST" || die "ditto failed"
    GAME="$GAME_PERSIST"
fi
progress game done
# Pass the game dir explicitly: the engine resolves env -> rc -> default on its own, and with no
# rc on a fresh machine it would look at the default dir and reject a perfectly good build.
build=$(NOITAFORGE_GAME_DIR="$GAME" "$ENGINE" game-build 2>/dev/null) || build=""
case $build in
    gog|steam) say "game: $GAME (supported $build build, Jan 25 2025)" ;;
    *)
        say "this noita.exe is not one of the two verified builds (Noita, Build Jan 25 2025, GOG or Steam)."
        say "fix: Steam -> Library -> Noita -> Properties -> Installed Files -> Verify integrity"
        say "(and leave any beta branch); GOG -> download the current offline installer from gog.com."
        die "$GAME/noita.exe is not a supported build (Noita, Build Jan 25 2025, GOG or Steam)" ;;
esac
mkdir -p "$HOME/Library/Application Support/noitaforge"
printf '%s\n' "$GAME" >"$HOME/Library/Application Support/noitaforge/noita"
say "game dir recorded in ~/Library/Application Support/noitaforge/noita"

# --- 3. sound (optional): FMOD dylibs from a user-owned installer -----------------------------------
if [ ! -f "$ROOT/build/fmod_api/lib/libfmodstudio.dylib" ]; then
    say "sound is required: FMOD's licence blocks bundling, so the Mac installer is a one-time download of yours (fmod.com, free account, FMOD Studio API 2.01.x)."
    if [ -n "$FMOD_ARG" ]; then
        [ -f "$FMOD_ARG" ] || die "no file at $FMOD_ARG"
        "$PIPE/tools/setup_fmod.sh" "$FMOD_ARG" || die "setup_fmod failed"
        progress sound done
    elif [ "$YES" = 1 ] || [ "$NI" = 1 ]; then
        say "sound: skipped (silent stub; run tools/setup_fmod.sh <dmg> later for audio)"
        progress sound skipped
    else
        # Audio always: no skip. The card repeats until a real installer is chosen; closing the
        # window stays the only way out.
        while :; do
            dmg=$(explain "Set up sound now?" \
                "Required: Noita's audio runs through FMOD Studio, and its licence blocks us from bundling the Mac libraries. Nothing has been downloaded for this step yet. Three steps: 1) open the download page and sign in (free account); 2) download the Mac installer for FMOD Studio API 2.01.x (fmodstudioapi20123mac-installer.dmg); 3) choose that file here. The game plays silent until you do." \
                "https://www.fmod.com/download" dmg keep)
            [ "$dmg" = "__closed__" ] && die "window closed during the sound step"
            [ -z "$dmg" ] && { say "sound is required: choose the FMOD installer when the card is ready"; continue; }
            [ -f "$dmg" ] && break
            say "no file at $dmg; choose the FMOD installer"
        done
        "$PIPE/tools/setup_fmod.sh" "$dmg" && progress sound done || progress sound failed
    fi
else say "sound: FMOD dylibs present"; progress sound done; fi

# --- 4. Steam features (optional): your own Steamworks dylib, Steam builds only --------------
if [ "$build" = steam ] && [ ! -f "$ROOT/build/steam_api/libsteam_api.dylib" ]; then
    if [ -n "$STEAM_DYLIB" ]; then
        "$PIPE/tools/setup_steam.sh" "$STEAM_DYLIB" || die "setup_steam failed"
        progress steam done
    elif [ "$YES" = 1 ] || [ "$NI" = 1 ]; then
        say "steam: offline (silent stub); pass --steam-dylib or run tools/setup_steam.sh later for Steam features"
        progress steam skipped
    else
        dy=$(explain "Set up Steam features now?" \
            "Optional: achievements, the overlay and cloud saves. You need one file, libsteam_api.dylib. 1) Open the download page -- the public SDK mirror needs no account; or sign in at partner.steamgames.com (free) and download the Steamworks SDK. 2) The Mac library is libsteam_api.dylib under redistributable_bin/osx -- inside the SDK zip that is sdk/redistributable_bin/osx. 3) Choose it here. Skipping plays fully offline." \
            "https://github.com/rlabrecque/SteamworksSDK/tree/main/redistributable_bin/osx" dylib skip)
        if [ -z "$dy" ]; then
            say "steam: offline (add Steam features later from the Steam dylib button under Advanced)"
            progress steam skipped
        elif [ -f "$dy" ]; then
            "$PIPE/tools/setup_steam.sh" "$dy" && progress steam done || progress steam failed
        else
            die "no file at $dy"
        fi
    fi
else say "steam: dylib present, or GOG build (not needed)"; progress steam done; fi

# --- 5. build (last): lift + compile + link the derived core from the user's exe -----------------------
# The core product step: everything optional happens after this, so a working game arrives first.
if [ -x "$ROOT/build/noitaforge" ]; then
    newer=$(find "$PIPE/runtime" -name '*.c' -newer "$ROOT/build/noitaforge" 2>/dev/null | head -1)
    if [ -z "$newer" ]; then
        say "build: up to date"
    else
        say "build: stale ($newer), rebuilding"
        if [ "$NI" = 1 ]; then die "run: tools/noitaforge.sh build"; fi
        progress build running
        NOITAFORGE_GAME_DIR="$GAME" "$ENGINE" build --no-harness || { progress build failed; die "build failed"; }
    fi
    progress build done
else
    if [ "$NI" = 1 ]; then die "run: tools/noitaforge.sh build"; fi
    say "building the runtime from your files (a few minutes; the window stays responsive)."
    # The engine's analysis caches are per noita.exe: drop them when the exe changes. Discovery
    # then happens inside the build (the engine decodes and caches what it needs).
    EXE_SHA=$(shasum -a 256 "$GAME/noita.exe" | cut -d' ' -f1)
    if [ "$(cat "$ROOT/build/noita/exe.sha256" 2>/dev/null)" != "$EXE_SHA" ]; then
        rm -rf "$ROOT/build/noita"
        mkdir -p "$ROOT/build/noita" && echo "$EXE_SHA" >"$ROOT/build/noita/exe.sha256"
    fi
    progress build running
    NOITAFORGE_GAME_DIR="$GAME" "$ENGINE" build --no-harness || { progress build failed; die "build failed"; }
    progress build done
fi

# Inside an app bundle: repoint the built binary's SDL paths at the bundle's Frameworks and ad-hoc
# sign it (Apple silicon refuses to run it otherwise); sdl2-compat dlopens SDL3 by @loader_path, so
# that dylib sits next to the binary.
if [ -f "$PIPE/../../Info.plist" ]; then  # inside an app bundle: pipeline is two levels under Contents
    # Point SDL deps at the binary's own directory and put the dylibs beside it (@loader_path):
    # Frameworks sits several levels up, a relative @executable_path is brittle, and on a clean
    # machine the brew install names the binary was linked against do not exist at all.
    for l in $(otool -L "$ROOT/build/noitaforge" | awk '/libSDL/ {print $1}'); do
        b=$(basename "$l")
        install_name_tool -change "$l" "@loader_path/$b" "$ROOT/build/noitaforge"
        [ -f "$PIPE/../../Frameworks/$b" ] && cp -L "$PIPE/../../Frameworks/$b" "$ROOT/build/"
    done
    [ -f "$PIPE/../../Frameworks/libSDL3.dylib" ] && cp "$PIPE/../../Frameworks/libSDL3.dylib" "$ROOT/build/"
    codesign -s - -f "$ROOT/build/noitaforge"
fi

# --- 6. install (last): the game as its own app in ~/Applications ----------------------------
# Launchpad, Spotlight and the Dock index ~/Applications; the runtime only exists after the build,
# so this is the final step. Idempotent: a later re-run simply replaces the bundle.
say "installing Noita.app into ~/Applications"
progress install running
NOITAFORGE_PIPELINE="$PIPE" /bin/bash "$PIPE/tools/make_game_app.sh" && progress install done || { progress install failed; die "could not install Noita.app"; }

say "setup complete; Noita is in your Applications folder."