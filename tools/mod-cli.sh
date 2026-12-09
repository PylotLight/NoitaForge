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

cmd_install() {
    local src="$1"
    local name="${2:-$(basename "$src")}"
    
    if [ ! -d "$src" ]; then
        echo "Error: $src is not a directory" >&2
        exit 1
    fi
    
    echo "Installing mod: $name"
    
    # Copy to game mods directory
    local dest="$MINA4MAC_GAME_DIR/mods/$name"
    mkdir -p "$dest"
    cp -r "$src"/* "$dest/"
    
    echo "Installed: $name"
}

cmd_remove() {
    local name="$1"
    
    echo "Removing mod: $name"
    rm -rf "$MINA4MAC_GAME_DIR/mods/$name"
    
    echo "Removed: $name"
}

cmd_enable() {
    local name="$1"
    local preset="${2:-current}"
    
    local cfg="$MINA4MAC_SAVE/save_shared/config.xml"
    local preset_file="$PRESET_DIR/$preset"
    
    echo "Enabling mod: $name (preset: $preset)"
    
    # Update config.xml
    if grep -q "name=\"$name\"" "$cfg"; then
        sed -i '' "s/name=\"$name\"[^>]*enabled=\"0\"/name=\"$name\" enabled=\"1\"/" "$cfg"
    else
        # Add to config
        sed -i '' "s#</Mods>#  <Mod enabled=\"1\" name=\"$name\" settings_fold_open=\"0\" workshop_item_id=\"0\" >\
  </Mod>\
</Mods>#'$cfg"
    fi
    
    # Update preset file
    echo "$name: enabled" >> "$preset_file"
    
    echo "Enabled: $name in preset $preset"
}

cmd_disable() {
    local name="$1"
    
    local cfg="$MINA4MAC_SAVE/save_shared/config.xml"
    
    echo "Disabling mod: $name"
    
    if grep -q "name=\"$name\"" "$cfg"; then
        sed -i '' "s/name=\"$name\"[^>]*enabled=\"1\"/name=\"$name\" enabled=\"0\"/" "$cfg"
        echo "Disabled: $name"
    else
        echo "Warning: $name is not installed" >&2
    fi
}

cmd_save_preset() {
    local preset="${1:-default}"
    local preset_file="$PRESET_DIR/$preset"
    
    echo "Saving current mod state to preset: $preset"
    
    # Clear preset file
    > "$preset_file"
    
    # List all enabled mods
    local cfg="$MINA4MAC_SAVE/save_shared/config.xml"
    grep '<Mod name=' "$cfg" | while read -r line; do
        local mod_name=$(echo "$line" | sed 's/.*name="\([^"]*\)".*/\1/')
        local enabled=$(echo "$line" | grep -o 'enabled="[^"]*"' | cut -d'"' -f2)
        echo "$mod_name: $enabled" >> "$preset_file"
    done
    
    echo "Saved preset: $preset"
}

cmd_load_preset() {
    local preset="$1"
    local preset_file="$PRESET_DIR/$preset"
    
    if [ ! -f "$preset_file" ]; then
        echo "Error: preset '$preset' does not exist" >&2
        exit 1
    fi
    
    echo "Loading preset: $preset"
    
    local cfg="$MINA4MAC_SAVE/save_shared/config.xml"
    
    # Apply each line in the preset
    while IFS=: read -r mod_name enabled; do
        if [ -n "$mod_name" ]; then
            # Trim whitespace
            mod_name=$(echo "$mod_name" | xargs)
            enabled=$(echo "$enabled" | xargs)
            
            if grep -q "name=\"$mod_name\"" "$cfg"; then
                sed -i '' "s/name=\"$mod_name\"[^>]*enabled=\"[01]\"/name=\"$mod_name\" enabled=\"$enabled\"/" "$cfg"
            fi
        fi
    done < "$preset_file"
    
    echo "Loaded preset: $preset"
}

main() {
    local cmd="${1:-}"
    shift || true
    
    case "$cmd" in
        list)
            cmd_list "$@"
            ;;
        install)
            cmd_install "$@"
            ;;
        remove)
            cmd_remove "$@"
            ;;
        enable)
            cmd_enable "$@"
            ;;
        disable)
            cmd_disable "$@"
            ;;
        save-preset)
            cmd_save_preset "$@"
            ;;
        load-preset)
            cmd_load_preset "$@"
            ;;
        *)
            usage
            ;;
    esac
}

main "$@"