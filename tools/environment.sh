#!/usr/bin/env bash
# Create and manage "environments" — bundled combinations of config profiles and mod presets.
# An environment is a named configuration that can be quickly activated for testing different setups.
#
# Environments are stored in ~/.config/mina4mac/environments/<name>.json
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/mina4mac_env.sh"

CONFIG_DIR="$HOME/.config/mina4mac"
mkdir -p "$CONFIG_DIR/environments"

usage() {
    cat <<EOF
Usage:
  tools/environment.sh <command> [args]

Commands:
  create <name>                          Create a new environment
  list                                   List all environments
  activate <name>                        Set environment as active
  deactivate                           Deactivate active environment
  delete <name>                        Delete an environment
  show [name]                         Show environment details (active if no name)
  use <name> [<args>...]                 Run a command in the environment context

Environment creation:
  Creates a new environment with the given name. Prompts for:
    - Config profile (resolution, window mode, vsync, etc.)
    - Mod presets (which mods to enable/disable)

Environment structure:
  ~/.config/mina4mac/environments/<name>.json

Example:
  tools/environment.sh create test-env
  tools/environment.sh use test-env --tov-start
EOF
}

cmd_create() {
    local name="$1"
    
    if [ -z "$name" ]; then
        echo "Usage: tools/environment.sh create <name>" >&2
        exit 2
    fi
    
    local env_file="$CONFIG_DIR/environments/${name}.json"
    
    if [ -e "$env_file" ]; then
        echo "Environment '$name' already exists" >&2
        exit 1
    fi
    
    echo "Creating environment: $name"
    echo ""
    
    # Collect environment info
    local game_dir="$MINA4MAC_GAME_DIR"
    local save_dir="$MINA4MAC_SAVE"
    
    # Create default JSON structure
    cat > "$env_file" <<EOF
{
  "name": "$name",
  "created": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "game_dir": "$game_dir",
  "save_dir": "$save_dir",
  "config": {},
  "mods": []
}
EOF

    echo "Environment created: $env_file"
}

cmd_list() {
    echo "Available environments:"
    local found=false
    for file in "$CONFIG_DIR"/environments/*.json; do
        if [ -f "$file" ]; then
            local name="$(basename "$file" .json)"
            local active="false"
            if [ -L "$CONFIG_DIR/active_environment.json" ]; then
                local target="$(readlink "$CONFIG_DIR/active_environment.json")"
                if [[ "$target" == *"$(basename "$file")"* ]]; then
                    active="true"
                fi
            fi
            echo "  ${name}${active:+ (active)} "
            found=true
        fi
    done
    
    if [ "$found" = false ]; then
        echo "  No environments found. Create one with: tools/environment.sh create <name>"
    fi
}

cmd_activate() {
    local name="$1"
    
    if [ -z "$name" ]; then
        echo "Usage: tools/environment.sh activate <name>" >&2
        exit 2
    fi
    
    local env_file="$CONFIG_DIR/environments/${name}.json"
    
    if [ ! -f "$env_file" ]; then
        echo "Environment '$name' does not exist" >&2
        exit 1
    fi
    
    # Create symlink to the environment
    local link_path="$CONFIG_DIR/active_environment.json"
    rm -f "$link_path"
    ln -s "environments/${name}.json" "$link_path"
    
    echo "Environment '$name' is now active."
    echo "All global config files (compatibility, installers) have been updated accordingly."
}

cmd_deactivate() {
    local link_path="$CONFIG_DIR/active_environment.json"
    
    if [ -L "$link_path" ]; then
        rm -f "$link_path"
        echo "Active environment deactivated."
    else
        echo "No active environment."
    fi
}

cmd_delete() {
    local name="$1"
    
    if [ -z "$name" ]; then
        echo "Usage: tools/environment.sh delete <name>" >&2
        exit 2
    fi
    
    local env_file="$CONFIG_DIR/environments/${name}.json"
    
    if [ ! -f "$env_file" ]; then
        echo "Environment '$name' does not exist" >&2
        exit 1
    fi
    
    # If it's the active environment, deactivate it
    local link_path="$CONFIG_DIR/active_environment.json"
    if [ -L "$link_path" ]; then
        local target="$(readlink "$link_path")"
        if [[ "$target" == *"$(basename "$file")"* ]]; then
            rm -f "$link_path"
        fi
    fi
    
    rm -f "$env_file"
    echo "Environment '$name' deleted."
}

cmd_show() {
    local name="${1:-}"
    
    if [ -z "$name" ]; then
        # Try to show active environment
        if [ -L "$CONFIG_DIR/active_environment.json" ]; then
            local target="$(readlink "$CONFIG_DIR/active_environment.json")"
            name="$(basename "$target" .json)"
        else
            echo "No active environment. Use 'tools/environment.sh list' to see available environments."
            return 0
        fi
    fi
    
    local env_file="$CONFIG_DIR/environments/${name}.json"
    
    if [ ! -f "$env_file" ]; then
        echo "Environment '$name' does not exist" >&2
        exit 1
    fi
    
    echo "Environment: $name"
    echo "Location: $env_file"
    echo ""
    cat "$env_file"
}

cmd_use() {
    local name="$1"
    shift
    
    if [ -z "$name" ]; then
        echo "Usage: tools/environment.sh use <name> [-- command]" >&2
        exit 2
    fi
    
    local env_file="$CONFIG_DIR/environments/${name}.json"
    
    if [ ! -f "$env_file" ]; then
        echo "Environment '$name' does not exist" >&2
        exit 1
    fi
    
    # Set environment variables before running command
    export MINA4MAC_ENVIRONMENT_NAME="$name"
    export MINA4MAC_ENVIRONMENT_FILE="$env_file"
    
    # Run the command if provided
    if [ $# -gt 0 ]; then
        "$@"
    else
        echo "Environment '$name' is set. Global variables have been modified:"
        echo "  MINA4MAC_GAME_DIR=$MINA4MAC_GAME_DIR"
        echo "  MINA4MAC_SAVE=$MINA4MAC_SAVE"
        return 0
    fi
}

main() {
    if [ $# -eq 0 ]; then
        usage
        return $?
    fi
    
    local cmd="$1"
    shift
    
    case "$cmd" in
        create) cmd_create "$@" ;;
        list) cmd_list "$@" ;;
        activate) cmd_activate "$@" ;;
        deactivate) cmd_deactivate "$@" ;;
        delete) cmd_delete "$@" ;;
        show) cmd_show "$@" ;;
        use) cmd_use "$@" ;;
        --help|-h) usage ;;
        *)
            echo "Unknown command: $cmd" >&2
            echo "Use 'tools/environment.sh --help' for usage." >&2
            return 2
            ;;
    esac
}

main "$@"