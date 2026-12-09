# shellcheck shell=bash
# Shared game-directory resolution, sourced by tools/*.sh: $COVEN_GAME_DIR is the one place the
# game install is decided, and the value the recompiled code is built against. Precedence, identical in
# pe.py and the launcher (runtime/main.c):
#   1. an already-set COVEN_GAME_DIR (or the deprecated NOITA_DIR) from the environment
#   2. the key in the repo root's gitignored .covenrc
#   3. the default install, the app-managed dir under ~/Library/Application Support/coven/game
# It also exports COVEN_SAVE, the game's save dir (the Wine build's save lives under its own prefix).
# Parse, never source: quoted keys with spaces survive, and no other variable leaks in.
_coven_rc_value() {  # _coven_rc_value <key>: its value from .covenrc, if the file sets it
    local line first rc
    rc="$HOME/.covenrc"  # the user's rc (the wizard writes it); a repo-root one is a dev override
    [ -f "$rc" ] || rc="$_coven_root/.covenrc"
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
_coven_root="$(pwd)"
COVEN_GAME_DIR=${COVEN_GAME_DIR:-${NOITA_DIR:-$(_coven_rc_value COVEN_GAME_DIR)}}
[ -n "$COVEN_GAME_DIR" ] || COVEN_GAME_DIR="$HOME/Library/Application Support/coven/game"  # the default install
case "$COVEN_GAME_DIR" in /*) ;; *) COVEN_GAME_DIR="$_coven_root/$COVEN_GAME_DIR" ;; esac  # a relative value is repo-root-relative
COVEN_SAVE=${COVEN_SAVE:-$HOME/Library/Application Support/coven/AppData/LocalLow/Nolla_Games_Noita}
case "$COVEN_SAVE" in /*) ;; *) COVEN_SAVE="$_coven_root/$COVEN_SAVE" ;; esac
export COVEN_GAME_DIR COVEN_SAVE COVEN_ROOT="$_coven_root"
unset -f _coven_rc_value
