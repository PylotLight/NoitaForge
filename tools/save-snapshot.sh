#!/usr/bin/env bash
# Snapshot/restore the entire save directory.
# Unlike mod presets (which just flip enabled/disabled), snapshots capture the full state:
# save_shared/, save00/ (world, player, mod config, stats) and everything else below it.
# Useful for "try this mod setup, then roll back" experiments.
#
# Snapshots live in ~/Library/Application Support/noitaforge/snapshots/
#
#   tools/save-snapshot.sh save <name>       create a named snapshot of the current save state
#   tools/save-snapshot.sh restore <name>   restore the save from a snapshot (backs up the
#                                           current state first, and asks before replacing)
#   tools/save-snapshot.sh list            list available snapshots
#   tools/save-snapshot.sh delete <name>   delete a snapshot
#
# Snapshots include the entire save dir, so they're large (MB to GB depending on world state).
# Mod presets (tools/noitaforge.sh mod) are lighter-weight and only affect which mods are enabled.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

. "$SCRIPT_DIR/noitaforge_env.sh"

SNAPSHOT_DIR="$HOME/Library/Application Support/noitaforge/snapshots"
mkdir -p "$SNAPSHOT_DIR"

usage() {
    cat <<EOF
Usage:
  $0 <command> [args]

Commands:
  save <name>      Create a snapshot of the current save state
  restore <name>   Restore the save from a snapshot
  list            List available snapshots
  delete <name>   Delete a snapshot

Snapshots capture the entire save directory (world, player, config, etc.).
For mod-only enable/disable, see tools/noitaforge.sh mod instead.
EOF
    exit 2
}

cmd_save() {
    local name="$1"
    local dest="$SNAPSHOT_DIR/$name"
    
    if [ -e "$dest" ]; then
        echo "Error: snapshot '$name' already exists" >&2
        echo "Use '$0 delete $name' to delete it first, or choose another name." >&2
        exit 1
    fi
    
    echo "Creating snapshot: $name"
    cp -r "$NOITAFORGE_SAVE" "$dest"
    
    echo "Snapshot saved to: $dest"
}

cmd_restore() {
    local name="$1"
    local src="$SNAPSHOT_DIR/$name"
    
    if [ ! -d "$src" ]; then
        echo "Error: snapshot '$name' does not exist" >&2
        exit 1
    fi
    
    echo "Restoring from snapshot: $name"
    echo "This will replace the current save directory."
    read -p "Are you sure? (y/n) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        exit 0
    fi
    
    # Back up current state before restoring
    if [ -d "$NOITAFORGE_SAVE" ]; then
        local backup="$SNAPSHOT_DIR/${name}.pre-restore.$(date +%Y%m%d-%H%M%S)"
        echo "Backing up current save to: $backup"
        cp -r "$NOITAFORGE_SAVE" "$backup"
    fi
    
    # Replace current save with snapshot
    rm -rf "$NOITAFORGE_SAVE"
    cp -r "$src" "$NOITAFORGE_SAVE"
    
    echo "Restored snapshot: $name"
}

cmd_list() {
    echo "Available snapshots:"
    if [ -d "$SNAPSHOT_DIR" ] && [ -n "$(ls -A "$SNAPSHOT_DIR" 2>/dev/null)" ]; then
        local i=1
        for dir in "$SNAPSHOT_DIR"/*/; do
            if [ -d "$dir" ]; then
                local name="$(basename "$dir")"
                local size="$(du -sh "$dir" | cut -f1)"
                echo "  $i. $name ($size)"
                ((i++))
            fi
        done
    else
        echo "  (none)"
    fi
}

cmd_delete() {
    local name="$1"
    local target="$SNAPSHOT_DIR/$name"
    
    if [ ! -d "$target" ]; then
        echo "Error: snapshot '$name' does not exist" >&2
        exit 1
    fi
    
    echo "Deleting snapshot: $name"
    rm -rf "$target"
    
    echo "Deleted: $name"
}

case "${1:-}" in
    save) shift; cmd_save "$@" ;;
    restore) shift; cmd_restore "$@" ;;
    list) shift; cmd_list "$@" ;;
    delete) shift; cmd_delete "$@" ;;
    *) usage ;;
esac