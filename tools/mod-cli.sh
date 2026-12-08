#!/usr/bin/env bash
# Mod management for mina4mac: install, update, list, enable/disable mods.
# This script assumes you are in the repo root and have sourced tools/mina4mac_env.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

. "$SCRIPT_DIR/mina4mac_env.sh"

PRESET_DIR="$HOME/Library/Application Support/mina4mac/mod-presets"
mkdir -p "$PRESET_DIR"

usage() {
    cat <<EOF
Usage:
  $0 <command> [args]

Commands:
  install <mod-src> [<mod-name>]
  remove <mod-name>
  enable <mod-name> [preset-name]
  disable <mod-name>
  save-preset [preset-name]
  load-preset <preset-name>
  list

Examples:
  $0 install ~/Downloads/my-mod
  $0 enable my-mod benchmarking
  $0 save-preset benchmarking
  $0 list
EOF
    exit 2
}

cmd_list() {
    echo "Installed mods:"
    ls -1 "$MINA4MAC_GAME_DIR/mods/" 2>/dev/null || echo "  (none installed)"
    echo ""
    echo "Preset status:"
    local cfg="$MINA4MAC_SAVE/save_shared/config.xml"
    if [ -f "$cfg" ]; then
        grep '<Mod name=' "$cfg" | while read -r line; do
            local mod_name=$(echo "$line" | sed 's/.*name="\([^"]*\)".*/\1/')
            local enabled=$(echo "$line" | grep -o 'enabled="[^"]*"' | cut -d'"' -f2)
            echo "  $mod_name: $enabled"
        done
    else
        echo "  (no config.xml found)"
    fi
}

main() {
    local cmd="${1:-}"
    shift || true
    
    case "$cmd" in
        list)
            cmd_list "$@"
            ;;
        *)
            usage
            ;;
    esac
}

main "$@"