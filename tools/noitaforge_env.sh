# shellcheck shell=bash
# Shared game-directory resolution, sourced by tools/*.sh: $NOITAFORGE_GAME_DIR is the one place the
# game install is decided, and the value the recompiled code is built against. Precedence, identical in
# pe.py and the launcher (runtime/main.c):
#   1. an already-set NOITAFORGE_GAME_DIR (or the deprecated NOITA_DIR) from the environment
#   2. the key in the repo root's gitignored .noitaforgerc
#   3. the default install, the app-managed dir under ~/Library/Application Support/noitaforge/game
# It also exports NOITAFORGE_SAVE, the game's save dir (the Wine build's save lives under its own prefix).
# Parse, never source: quoted keys with spaces survive, and no other variable leaks in.
_noitaforge_rc_value() {  # _noitaforge_rc_value <key>: its value from .noitaforgerc, if the file sets it
    local line first rc
    rc="$HOME/.noitaforgerc"  # the user's rc (the wizard writes it); a repo-root one is a dev override
    [ -f "$rc" ] || rc="$_noitaforge_root/.noitaforgerc"
    [ -f "$rc" ] || return 0
    line=$(sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*(.*)[[:space:]]*\$/\1/p" "$rc" | tail -1)
    [ -n "$line" ] || return 0
    first=${line:0:1}
    case $first in
    '"' | "'") line=${line:1:${#line}-2} ;;  # strip one enclosing quote pair
    esac
    line=${line/#\~/"$HOME"}
    printf '%s' "$line"
}
# Assume the caller has cd'd to the repo root (as tools/*.sh do)
_noitaforge_root="$(pwd)"
NOITAFORGE_GAME_DIR=${NOITAFORGE_GAME_DIR:-${NOITA_DIR:-$(_noitaforge_rc_value NOITAFORGE_GAME_DIR)}}
[ -n "$NOITAFORGE_GAME_DIR" ] || NOITAFORGE_GAME_DIR="$HOME/Library/Application Support/noitaforge/game"  # the default install
case "$NOITAFORGE_GAME_DIR" in /*) ;; *) NOITAFORGE_GAME_DIR="$_noitaforge_root/$NOITAFORGE_GAME_DIR" ;; esac  # a relative value is repo-root-relative
NOITAFORGE_SAVE=${NOITAFORGE_SAVE:-$HOME/Library/Application Support/noitaforge/AppData/LocalLow/Nolla_Games_Noita}
case "$NOITAFORGE_SAVE" in /*) ;; *) NOITAFORGE_SAVE="$_noitaforge_root/$NOITAFORGE_SAVE" ;; esac
export NOITAFORGE_GAME_DIR NOITAFORGE_SAVE NOITAFORGE_ROOT="$_noitaforge_root"
unset -f _noitaforge_rc_value
