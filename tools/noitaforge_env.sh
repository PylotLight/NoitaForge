# shellcheck shell=bash
# Shared game-directory resolution, sourced by tools/*.sh: $NOITAFORGE_GAME_DIR is the one place the
# game install is decided, and the value the recompiled code is built against. Precedence, identical in
# pe.py and the launcher (runtime/main.c):
#   1. an already-set NOITAFORGE_GAME_DIR (or the deprecated NOITA_DIR) from the environment
#   2. ~/Library/Application Support/noitaforge/noita: the one-line file the wizard records (a plain path, no key= ceremony)
#   3. the default install, the app-managed dir under ~/Library/Application Support/noitaforge/game
# It also exports NOITAFORGE_SAVE, the game's save dir (the Wine build's save lives under its own prefix).
_noitaforge_dir_file() {  # the recorded game dir, if one exists (always status 0: callers set -e)
    if [ -r "$HOME/Library/Application Support/noitaforge/noita" ]; then tr -d '\r\n' <"$HOME/Library/Application Support/noitaforge/noita"; fi
    return 0
}
# Assume the caller has cd'd to the repo root (as tools/*.sh do)
_noitaforge_root="$(pwd)"
NOITAFORGE_GAME_DIR=${NOITAFORGE_GAME_DIR:-${NOITA_DIR:-$(_noitaforge_dir_file)}}
[ -n "$NOITAFORGE_GAME_DIR" ] || NOITAFORGE_GAME_DIR="$HOME/Library/Application Support/noitaforge/game"  # the default install
case "$NOITAFORGE_GAME_DIR" in /*) ;; *) NOITAFORGE_GAME_DIR="$_noitaforge_root/$NOITAFORGE_GAME_DIR" ;; esac  # a relative value is repo-root-relative
NOITAFORGE_SAVE=${NOITAFORGE_SAVE:-$HOME/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita}
case "$NOITAFORGE_SAVE" in /*) ;; *) NOITAFORGE_SAVE="$_noitaforge_root/$NOITAFORGE_SAVE" ;; esac
export NOITAFORGE_GAME_DIR NOITAFORGE_SAVE NOITAFORGE_ROOT="$_noitaforge_root"
unset -f _noitaforge_dir_file
