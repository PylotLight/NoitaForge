#!/usr/bin/env bash
# Single entry point over the toolchain scripts; the usage text is exactly what runs.
set -euo pipefail

TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$TOOLS")"

usage() {
    cat <<'EOF'
tools/noitaforge.sh <command> [args]

BUILD
  build [module ...]      compile the lift pipeline (build/engine build; default: the 4-module
                         artifact noita + msvcp120 + fmod + fmodstudio, cont81)
RUN
  run [game args]         run the game with the given arguments; through ~/Applications/Noita.app when it
                         exists (menu-bar handle "Noita"), else build/noitaforge; NOITAFORGE_RAW=1 forces the
                         raw binary
VERIFY
  test [seed]             full verification gate: tools/check.sh (default: random seed, printed)
  doctor                  tools/doctor.sh: deps, game install + pinned sha, saves, app, build freshness
BENCH
  bench <install|run|remove> <noitaforge|wine> [out]
                         tools/perfbench.sh: install/undo the benchmark mod or run one benchmark
                         against a target (SCENE= and UNCAPPED= pass through as environment)
  ab <a.bin> <b.bin> [n]  tools/perfab.sh: interleaved A/B performance comparison of two bins
  prof                  tools/perfprof.sh: bucket/thread profile of a benchmark run
                         (SCENE=, UNCAPPED=, SECS=, INTERVAL=, DELAY= env knobs)
  play                  tools/playprof.sh: sample a running game (SECS=, INTERVAL= env knobs)
MODS
  mod <command>           build/native/noitaforge-mod (install|remove|enable|disable|list|save-preset|load-preset)
STATE
  snapshot <command>      the whole-save verbs over build/native/noitaforge-save:
                         save|restore|list|delete (the legacy whole-save contract,
                         mapped onto the manager: save=snapshot, restore=restore-all,
                         delete=delete-snapshot; the manager's other verbs pass through)
  cloud <command>         tools/steam-sync.sh (test|sync|pull|list|probe|prune): sync the save
                         dir through Steam RemoteStorage (app-managed; game must be closed)
  save <command>          build/native/noitaforge-save (list|validate|snapshot|restore|
                         delete-snapshot|backup|restore-backup): the local save system:
                         validate the save tree, snapshot it, back a slot up (sha256-
                         manifested) and restore (docs/SAVE-SYSTEM.md)
  cloudfetch <command>    build/native/noitaforge-cloudfetch (login|session|list|fetch|import):
                         fetch the legacy Windows-era AutoCloud uploads through Steam's web
                         pages (docs/STEAM-CLOUD-FETCH.md)
  shot [out.png] [delay]  tools/screenshot.sh: grab the game window (default build/window.png)
  determinism <command>   tools/determinism.sh (install|remove|diff|run)
PACKAGE
  app [args]             tools/package_app.sh: wrap build/noitaforge in a Noita.app
DEPENDENCIES (the native wizard runs the whole idempotent sequence; these two verbs
                 only pre-supply the file its steps ask for)
  fmod <installer.dmg>   wizard sound step: extract the FMOD dylibs from a user-owned download
  steam <dylib path>     wizard Steam-features step: copy your own libsteam_api.dylib (from the
                         Steamworks SDK) into build/steam_api/
INFO
  env                   print the resolved directories (game, save, profiles, presets, snapshots, backups)
EOF
}

die() { echo "noitaforge: $*" >&2; exit 1; }

# Cont55 lifted capability gate: module gen dirs + executable are NOT enough
# — the binary must carry the capability marker (pre-cont55 binaries fail
# here with an honest reason instead of a late routing failure).
nf_lifted_fail_reason=""
nf_lifted_capable() {
    nf_lifted_fail_reason=""
    if [ ! -d "$ROOT/build/fmod/gen" ] || [ ! -d "$ROOT/build/fmodstudio/gen" ] || [ ! -x "$ROOT/build/noitaforge" ]; then
        nf_lifted_fail_reason="4-module artifact missing (build/fmod/gen + build/fmodstudio/gen + build/noitaforge)"
        return 1
    fi
    if ! grep -a -q -F "NOITAFORGE_LIFTED_FMOD_CAPABLE_V1" "$ROOT/build/noitaforge" 2>/dev/null; then
        nf_lifted_fail_reason="binary lacks lifted capability marker NOITAFORGE_LIFTED_FMOD_CAPABLE_V1 (pre-cont55 binary; rebuild the 4-module artifact)"
        return 1
    fi
    return 0
}

cmd=${1:-}
[ $# -gt 0 ] || { usage; exit 2; }
shift

case $cmd in
build)
    [ -x "$ROOT/build/engine" ] || bash "$ROOT/tools/build_engine.sh"
    (cd "$ROOT" && ./build/engine build "$@")
    ;;
run)
    [ -x "$ROOT/build/noitaforge" ] || die "nothing built yet: run 'tools/noitaforge.sh build' first"
    # Launch through the packaged bundle when it is there: LaunchServices registers it as "Noita", so the
    # menu-bar handle (and the Dock name) read Noita while you play. The raw binary is a child of this
    # shell, and macOS then keeps the launching app's handle, or the executable's own name ("noitaforge").
    # NOITAFORGE_RAW=1 forces the raw binary (dev runs, NOITAFORGE_* knobs the wrapper does not set).
    app="$HOME/Applications/Noita.app"
    if [ -d "$app" ] && [ -z "${NOITAFORGE_RAW:-}" ]; then
        echo "noitaforge: launching $app (menu-bar handle \"Noita\"); NOITAFORGE_RAW=1 runs build/noitaforge directly" >&2
        # pass 32: forward explicit overrides; the installed launcher
        # itself reads saved settings fresh at launch. Cont55: private
        # derived keys (AUDIO_MODE/AUDIO_SOFT/NATIVE_AUDIO_OUT) are NEVER
        # forwarded — the launcher resolver clears+rederives them itself.
        open_env=()
        for kv in NOITAFORGE_AUDIO NOITAFORGE_GL NOITAFORGE_FMOD NOITAFORGE_GAME_DIR; do
            v="${!kv:-}"
            [ -n "$v" ] && open_env+=(--env "$kv=$v")
        done
        if [ "${#open_env[@]}" -gt 0 ]; then
            exec open "${open_env[@]}" "$app" --args "$@"
        else
            exec open "$app" --args "$@"
        fi
    fi
    # Pass 32 raw settings resolver (mirrors tools/settings_resolver.swift
    # and tools/launcher.swift): original env > saved settings >
    # defaults (native/gl). Literal key=value parse, no evaluation.
    # Cont55 (Terra cont54 review): capture this-launch explicit intent,
    # then CLEAR inherited private derived keys — AUDIO_MODE/AUDIO_SOFT are
    # rederived below on EVERY path (saved fmod/native/lifted, hard env,
    # default), so a stale exported value can never authorize a backend.
    nf_explicit_native_out=0
    [ -n "${NOITAFORGE_NATIVE_AUDIO_OUT+x}" ] && nf_explicit_native_out=1
    unset NOITAFORGE_AUDIO_MODE NOITAFORGE_AUDIO_SOFT || true
    nf_settings="$HOME/Library/Application Support/noitaforge/settings"
    nf_saved_audio=""; nf_saved_gl=""
    if [ -f "$nf_settings" ]; then
        while IFS='=' read -r k v || [ -n "$k" ]; do
            v=$(printf '%s' "$v" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
            k=$(printf '%s' "$k" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
            case "$k" in
                NOITAFORGE_AUDIO)
                    case "$v" in native|fmod|lifted-fmod) nf_saved_audio="$v" ;;
                    *) echo "noitaforge: ignoring invalid saved NOITAFORGE_AUDIO=$v" >&2 ;; esac ;;
                NOITAFORGE_GL)
                    case "$v" in gl|metal) nf_saved_gl="$v" ;;
                    *) echo "noitaforge: ignoring invalid saved NOITAFORGE_GL=$v" >&2 ;; esac ;;
            esac
        done < "$nf_settings"
    fi
    nf_eff_audio="${NOITAFORGE_AUDIO:-}"
    nf_audio_src="default"
    [ -n "${NOITAFORGE_AUDIO:-}" ] && nf_audio_src="environment"
    if [ -z "${NOITAFORGE_AUDIO:-}" ] && [ -n "$nf_saved_audio" ]; then
        nf_audio_src="saved"
        if [ "$nf_saved_audio" = "fmod" ]; then
            # probe candidate dirs in order; explicit pin means no substitution.
            # Quoted array (PR review MEDIUM 2): paths with spaces must not split.
            nf_dirs=()
            if [ -n "${NOITAFORGE_FMOD:-}" ]; then
                nf_dirs+=("$NOITAFORGE_FMOD")
            else
                nf_dirs+=("$ROOT/build/fmod_api/lib")
                [ -n "${NOITAFORGE_PIPELINE:-}" ] && nf_dirs+=("$NOITAFORGE_PIPELINE/build/fmod_api/lib")
            fi
            nf_probe=""; [ -x "$ROOT/build/native/fmodprobe" ] && nf_probe="$ROOT/build/native/fmodprobe"
            nf_eff_audio="native"; nf_reason="no valid FMOD dir"
            if [ -z "$nf_probe" ]; then
                # fail closed (PR review): without the 2.01.x smoke probe there
                # is no acceptance path, architecture checks included.
                nf_reason="probe helper unavailable"
            else
                for d in "${nf_dirs[@]}"; do
                    if "$nf_probe" "$d" >/dev/null 2>&1; then nf_eff_audio="fmod"; nf_fmoddir="$d"; break; fi
                    nf_reason="probe failed in $d"
                done
            fi
            if [ "$nf_eff_audio" = "fmod" ]; then
                export NOITAFORGE_AUDIO_SOFT=fmod NOITAFORGE_FMOD="$nf_fmoddir"
                echo "[noitaforge] launch audio: effective=fmod source=saved path=$nf_fmoddir" >&2
            else
                export NOITAFORGE_AUDIO_SOFT=fallback  # title/Mod Settings read the fallback, not "default"
                echo "[noitaforge] launch audio: FMOD unavailable: $nf_reason. Using Native (source=saved)" >&2
            fi
        elif [ "$nf_saved_audio" = "lifted-fmod" ]; then
            # cont54/55: lifted-fmod needs the verified 4-module artifact
            # (gen dirs + capability-marked binary); NEVER the Mac-dylib
            # FMODProbe path. Unavailable -> honest native fallback.
            if nf_lifted_capable; then
                nf_eff_audio="lifted-fmod"
                export NOITAFORGE_AUDIO_SOFT=lifted-fmod NOITAFORGE_AUDIO_MODE=lifted-fmod
                echo "[noitaforge] launch audio: effective=lifted-fmod source=saved artifact=$ROOT/build" >&2
            else
                nf_eff_audio="native"
                export NOITAFORGE_AUDIO_SOFT=fallback
                echo "[noitaforge] launch audio: lifted-fmod unavailable: $nf_lifted_fail_reason. Using Native (source=saved)" >&2
            fi
        else
            nf_eff_audio="native"
            export NOITAFORGE_AUDIO_SOFT=native  # saved native, distinct from the default in the status model
            echo "[noitaforge] launch audio: effective=native source=saved" >&2
        fi
    fi
    # cont81 factory default (no env, no saved): lifted-fmod SOFT,
    # artifact-gated -> honest native fallback with visible reason.
    if [ "$nf_audio_src" = "default" ] && [ -z "$nf_eff_audio" ]; then
        if nf_lifted_capable; then
            nf_eff_audio="lifted-fmod"
            export NOITAFORGE_AUDIO_SOFT=lifted-fmod NOITAFORGE_AUDIO_MODE=lifted-fmod
        else
            nf_eff_audio="native"
            export NOITAFORGE_AUDIO_SOFT=fallback
            echo "[noitaforge] launch audio: lifted-fmod unavailable: $nf_lifted_fail_reason. Using Native (source=default)" >&2
        fi
    fi
    [ -z "$nf_eff_audio" ] && nf_eff_audio="native"
    # cont54/55 hard lifted (env-selected): verified capability required,
    # fail closed honestly (never silent native substitution). AUDIO_SOFT
    # was cleared at resolver start and stays cleared here (hard env is
    # conveyed by AUDIO_MODE + the explicit AUDIO value, source=env).
    if [ "$nf_audio_src" = "environment" ] && [ "$nf_eff_audio" = "lifted-fmod" ]; then
        if nf_lifted_capable; then
            export NOITAFORGE_AUDIO_MODE=lifted-fmod
        else
            die "lifted-fmod requested via NOITAFORGE_AUDIO but $nf_lifted_fail_reason; rebuild the 4-module artifact first (fail-closed, no fallback)"
        fi
    fi
    [ "$nf_eff_audio" != "lifted-fmod" ] && unset NOITAFORGE_AUDIO_MODE || true  # stale private mode never authorizes (belt over the resolver-start clear)
    if [ "$nf_audio_src" = "environment" ]; then
        echo "[noitaforge] launch audio: effective=$nf_eff_audio source=environment" >&2
    elif [ "$nf_audio_src" = "default" ]; then
        echo "[noitaforge] launch audio: effective=$nf_eff_audio source=default" >&2
    fi
    nf_eff_gl="${NOITAFORGE_GL:-$nf_saved_gl}"
    nf_gl_src="default"
    [ -n "${NOITAFORGE_GL:-}" ] && nf_gl_src="environment"
    [ -z "${NOITAFORGE_GL:-}" ] && [ -n "$nf_saved_gl" ] && nf_gl_src="saved"
    [ -z "$nf_eff_gl" ] && nf_eff_gl="metal"  # cont81 graphics default flip (explicit env/saved preserved above)
    [ -n "$nf_eff_gl" ] && export NOITAFORGE_GL="$nf_eff_gl"
    export NOITAFORGE_GL_SOURCE="$nf_gl_src"  # private origin for the shared engine status model
    echo "[noitaforge] launch gl: effective=${nf_eff_gl:-metal} source=$nf_gl_src" >&2
    # the native backend mixes but only opens the audio device when asked;
    # ask for native and for soft FMOD requests (fallback stays audible)
    # cont54/55 NATIVE_AUDIO_OUT policy: a lifted run never auto-enables it,
    # and a non-explicit (inherited/derived) value is UNSET for lifted so
    # no HLE device can open from a stale setting. Only a value explicitly
    # present in THIS launch's environment (captured at resolver start,
    # before defaults) is honored in lifted mode.
    if [ "$nf_eff_audio" = "lifted-fmod" ] && [ "$nf_explicit_native_out" != "1" ]; then
        unset NOITAFORGE_NATIVE_AUDIO_OUT || true
    fi
    # native out only for effective native or Mac-FMOD soft fallback.
    if [ -z "${NOITAFORGE_NATIVE_AUDIO_OUT:-}" ] &&
       { [ "$nf_eff_audio" = "native" ] || [ "${NOITAFORGE_AUDIO_SOFT:-}" = "fallback" ] || [ "${NOITAFORGE_AUDIO_SOFT:-}" = "fmod" ]; }; then
        export NOITAFORGE_NATIVE_AUDIO_OUT=1
    fi
    "$ROOT/build/noitaforge" "$@"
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
    [ -x "$ROOT/build/native/noitaforge-mod" ] || bash "$ROOT/tools/build_setup_gui.sh" >/dev/null
    exec "$ROOT/build/native/noitaforge-mod" "$@"
    ;;
snapshot)
    # The legacy whole-save verbs over the native save manager (the retired
    # whole-save script's contract, queue item 7): save=snapshot, delete=
    # delete-snapshot, restore=restore-all (whole-save, snapshot-first),
    # list=list. Anything else passes through to the manager.
    [ -x "$ROOT/build/native/noitaforge-save" ] || bash "$ROOT/tools/build_setup_gui.sh" >/dev/null
    sub=${1:-}
    [ $# -gt 0 ] && shift
    case $sub in
        save) exec "$ROOT/build/native/noitaforge-save" snapshot "$@" ;;
        delete) exec "$ROOT/build/native/noitaforge-save" delete-snapshot "$@" ;;
        restore)
            [ $# -ge 1 ] || die "snapshot restore: a snapshot name is required"
            exec "$ROOT/build/native/noitaforge-save" restore-all --from "$1" "${@:2}"
            ;;
        *) exec "$ROOT/build/native/noitaforge-save" ${sub:+"$sub"} "$@" ;;
    esac
    ;;
cloud)
    "$TOOLS/steam-sync.sh" "$@"
    ;;
save)
    [ -x "$ROOT/build/native/noitaforge-save" ] || bash "$ROOT/tools/build_setup_gui.sh" >/dev/null
    exec "$ROOT/build/native/noitaforge-save" "$@"
    ;;
cloudfetch)
    [ -x "$ROOT/build/native/noitaforge-cloudfetch" ] || bash "$ROOT/tools/build_setup_gui.sh" >/dev/null
    exec "$ROOT/build/native/noitaforge-cloudfetch" "$@"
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
    [ -x "$ROOT/build/native/wizard" ] || bash "$ROOT/tools/build_setup_gui.sh" >/dev/null
    exec "$ROOT/build/native/wizard" --fmod "${1:?usage: noitaforge.sh fmod <installer.dmg>}"
    ;;
steam)
    [ -x "$ROOT/build/native/wizard" ] || bash "$ROOT/tools/build_setup_gui.sh" >/dev/null
    exec "$ROOT/build/native/wizard" --steam-dylib "${1:?usage: noitaforge.sh steam <dylib>}"
    ;;
env)
    . "$TOOLS/noitaforge_env.sh"
    printf 'game dir       = %s\n' "$NOITAFORGE_GAME_DIR"
    printf 'save dir       = %s\n' "$NOITAFORGE_SAVE"
    printf 'repo root      = %s\n' "$NOITAFORGE_ROOT"
    printf 'test profiles  = %s (PROFILE= selects; see tools/test-profiles/)\n' "$ROOT/tools/test-profiles"
    printf 'mod presets    = %s (override with NOITAFORGE_PRESET_DIR)\n' "${NOITAFORGE_PRESET_DIR:-$HOME/Library/Application Support/noitaforge/mod-presets}"
    printf 'snapshots      = %s\n' "$HOME/Library/Application Support/noitaforge/snapshots"
    printf 'backups        = %s\n' "$HOME/Library/Application Support/noitaforge/backups"
    ;;
*)
    die "unknown command: '$cmd' (try 'tools/noitaforge.sh' with no arguments)"
    ;;
esac
