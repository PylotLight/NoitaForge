# shellcheck shell=bash
# Shared game-directory resolution, sourced by tools/*.sh: $MINA4MAC_GAME_DIR is the one place the
# game install is decided, and the value the recompiled code is built against. Precedence, identical in
# pe.py and the launcher (runtime/main.c):
#   1. an already-set MINA4MAC_GAME_DIR (or the deprecated NOITA_DIR) from the environment
#   2. the key in the repo root's gitignored .mina4macrc
#   3. the default install, $HOME/Games/Noita
# It also exports MINA4MAC_SAVE, the game's save dir (the Wine build's save lives under its own prefix).
# Parse, never source: quoted keys with spaces survive, and no other variable leaks in.
_mina4mac_rc_value() {  # _mina4mac_rc_value <key>: its value from .mina4macrc, if the file sets it
    local line first
    [ -f "$_mina4mac_root/.mina4macrc" ] || return 0
    line=$(sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*(.*)[[:space:]]*\$/\1/p" "$_mina4mac_root/.mina4macrc" | tail -1)
    [ -n "$line" ] || return 0
    first=${line:0:1}
    case $first in
    '"' | "'") line=${line:1:${#line}-2} ;;  # strip one enclosing quote pair
    esac
    line=${line/#\~/"$HOME"}
    printf '%s' "$line"
}
_itself="${BASH_SOURCE[0]}"
# Resolve to absolute path before navigating
case "$_itself" in
/*) ;;
*) _itself="$(pwd)/$_itself" ;;
esac
_mina4mac_root=$(cd "$(dirname "$_itself")/.." && pwd)
MINA4MAC_GAME_DIR=${MINA4MAC_GAME_DIR:-${NOITA_DIR:-$(_mina4mac_rc_value MINA4MAC_GAME_DIR)}}
[ -n "$MINA4MAC_GAME_DIR" ] || MINA4MAC_GAME_DIR="$HOME/Games/Noita"  # the default install
case "$MINA4MAC_GAME_DIR" in /*) ;; *) MINA4MAC_GAME_DIR="$_mina4mac_root/$MINA4MAC_GAME_DIR" ;; esac  # a relative value is repo-root-relative
MINA4MAC_SAVE=${MINA4MAC_SAVE:-$HOME/Library/Application Support/mina4mac/AppData/LocalLow/Nolla_Games_Noita}
case "$MINA4MAC_SAVE" in /*) ;; *) MINA4MAC_SAVE="$_mina4mac_root/$MINA4MAC_SAVE" ;; esac
export MINA4MAC_GAME_DIR MINA4MAC_SAVE
# MINA4MAC_ROOT assumes the caller has cd'd to the repo root (as tools/*.sh do)
export MINA4MAC_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
unset -f _mina4mac_rc_value
