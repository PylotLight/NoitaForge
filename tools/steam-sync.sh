#!/usr/bin/env bash
# App-managed Steam Cloud sync for Noita saves (ROADMAP item 5): the save directory in, the user's
# Steam Cloud (ISteamRemoteStorage, appid 881100) out, from a standalone native process. The game's
# own save logic is never involved. Remote files are namespaced "nf-*", so the files Noita's own
# Windows-tagged AutoCloud config uploaded are never touched — and probing showed the macOS client
# does not serve them to the RemoteStorage API at all ("Skipping download ... to our platform";
# GetFileCount/FileExists/FileRead all come back empty for those names). AutoCloud's macOS
# non-sync is unaffected; see docs/DEVELOPMENT.md.
#
#   tools/steam-sync.sh test           prove the Steam connection + a remote round-trip
#   tools/steam-sync.sh sync           pull-first merge: cloud down, local up, nothing deleted
#   tools/steam-sync.sh pull           download cloud saves over the local ones (snapshots first)
#   tools/steam-sync.sh list           list the cloud files NoitaForge owns
#   tools/steam-sync.sh probe [names]  read-only probes; no names: the client's own cloud cache
#   tools/steam-sync.sh prune --yes    delete cloud files whose local save is gone
#
# Requires: Steam running and logged in, the account owning Noita, and the user-supplied
# libsteam_api.dylib (the wizard's steam step installs it; tools/noitaforge.sh steam <dylib>).
# Sync only while the game is CLOSED — the game rewrites its config on exit, and racing it is how
# saves get corrupted; sync/pull/prune refuse to run otherwise.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."  # noitaforge_env.sh resolves relative paths against the repo root
. "$SCRIPT_DIR/noitaforge_env.sh"

usage() {
    cat <<EOF
Usage:
  tools/steam-sync.sh test           prove the Steam connection + a remote round-trip
  tools/steam-sync.sh sync           pull-first merge: cloud down, local up, nothing deleted
  tools/steam-sync.sh pull           download cloud saves over the local ones (snapshots first)
  tools/steam-sync.sh list           list the cloud files NoitaForge owns
  tools/steam-sync.sh probe [names]  read-only probes; no names: the client's own cloud cache
  tools/steam-sync.sh prune --yes    delete cloud files whose local save is gone

Requires Steam running and logged in, and the user-supplied libsteam_api.dylib
(tools/noitaforge.sh steam <dylib> installs it). Sync only while the game is closed.
EOF
    exit 2
}

cmd=${1:-}
[ $# -gt 0 ] || usage

# Build the helper, recompiling only when the source changed (build_setup_gui.sh's pattern).
SRC="$SCRIPT_DIR/steam_sync.c"
BIN="$NOITAFORGE_ROOT/build/native/steam-sync"
mkdir -p "$(dirname "$BIN")"
now=$(shasum -a 256 "$SRC" | cut -d' ' -f1)
if [ ! -x "$BIN" ] || [ ! -f "$BIN.sha256" ] || [ "$(cat "$BIN.sha256")" != "$now" ]; then
    echo "steam-sync: building $(basename "$BIN")" >&2
    xcrun clang -O2 -Wall -Wextra -o "$BIN" "$SRC"
    codesign -s - -f "$BIN" 2>/dev/null || true
    echo "$now" >"$BIN.sha256"
fi

# The dylib: NOITAFORGE_STEAM wins (the game bridge's own variable, a directory), else the repo
# copy the wizard installs. Never committed — it is the user's file from the Steamworks SDK.
case "${NOITAFORGE_STEAM:-}" in
    "" | off)
        if [ -f "$NOITAFORGE_ROOT/build/steam_api/libsteam_api.dylib" ]; then
            NOITAFORGE_STEAM="$NOITAFORGE_ROOT/build/steam_api"
        else
            echo "steam-sync: no libsteam_api.dylib — run 'tools/noitaforge.sh steam <path-to-dylib>' (the wizard's Steam step) first" >&2
            exit 1
        fi
        ;;
esac
export NOITAFORGE_STEAM

# The game-closed rule: the game rewrites config.xml on exit, so syncing mid-run races it.
case "$cmd" in
    sync | pull | prune)
        if pgrep -x noitaforge >/dev/null || pgrep -x NoitaForge >/dev/null ||
            pgrep -f "MacOS/noitaforge" >/dev/null || pgrep -f "MacOS/NoitaForge" >/dev/null ||
            pgrep -f "noita\.exe" >/dev/null; then
            echo "steam-sync: the game is running — close it first, then sync" >&2
            exit 1
        fi
        ;;
esac

# probe with no names: hand the binary the file names the Steam client itself cached for this
# app's cloud (userdata/<id>/881100/remotecache.vdf) — the only local record of what AutoCloud
# left up there, since RemoteStorage enumeration does not show it. Sampled: a point probe per
# name is an API round-trip. Override the sample size with PROBE_NAMES=N.
if [ "$cmd" = probe ] && [ $# -eq 1 ]; then
    limit=${PROBE_NAMES:-24}
    names=()
    for vdf in "$HOME/Library/Application Support/Steam/userdata/"*/881100/remotecache.vdf; do
        [ -f "$vdf" ] || continue
        while IFS= read -r name; do names+=("$name"); done < <(
            grep -oE '"Nolla_Games_Noita/[^"]*"' "$vdf" | tr -d '"' | head -"$limit"
        )
    done
    if [ ${#names[@]} -gt 0 ]; then
        echo "steam-sync: probing ${#names[@]} name(s) from the client's cloud cache (PROBE_NAMES=N to change)" >&2
        exec "$BIN" probe "${names[@]}"
    fi
    echo "steam-sync: no cloud cache found for appid 881100 — probing canonical names" >&2
fi

# Pull and sync replace local files with cloud ones; snapshot first so it is undoable, the
# snapshot-first rule the save manager follows. Skip with NOITAFORGE_SKIP_SNAPSHOT=1 (fresh
# machine). The snapshot is made by the native manager (the whole-save script is retired).
if { [ "$cmd" = pull ] || [ "$cmd" = sync ]; } && [ -z "${NOITAFORGE_SKIP_SNAPSHOT:-}" ] &&
    [ -d "$NOITAFORGE_SAVE" ] && [ -n "$(ls -A "$NOITAFORGE_SAVE" 2>/dev/null)" ]; then
    SNAP_DIR="$HOME/Library/Application Support/noitaforge/snapshots"
    base="pre-cloud-$cmd-$(date +%Y%m%d-%H%M%S)"
    name="$base"
    i=1
    while [ -e "$SNAP_DIR/$name" ]; do name="$base-$((++i))"; done
    echo "steam-sync: snapshotting current saves first (undo: tools/noitaforge.sh snapshot restore $name)"
    SNAP_BIN="$NOITAFORGE_ROOT/build/native/noitaforge-save"
    [ -x "$SNAP_BIN" ] || bash "$SCRIPT_DIR/build_setup_gui.sh" >/dev/null
    "$SNAP_BIN" snapshot "$name"
fi

exec "$BIN" "$@"