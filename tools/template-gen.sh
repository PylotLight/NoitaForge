#!/usr/bin/env bash
# Scaffold a new mina4mac mod with boilerplate files.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
    cat <<EOF
Usage:
  tools/template-gen.sh <mod-name> [<output-dir>]

Creates a new mod with boilerplate files in the output directory (default: current directory).

Example:
  tools/template-gen.sh my-cool-mod ~/projects
EOF
    exit 2
}

scaffold_mod() {
    local mod_name="$1"
    local output_base="${2:-.}"
    
    if [ -z "$mod_name" ]; then
        usage
    fi
    
    local mod_dir="$output_base/$mod_name"
    
    if [ -e "$mod_dir" ]; then
        echo "Error: directory '$mod_dir' already exists" >&2
        exit 1
    fi
    
    echo "Creating mod: $mod_name"
    echo "Location: $mod_dir"
    echo ""
    
    mkdir -p "$mod_dir"
    mkdir -p "$mod_dir/components"
    mkdir -p "$mod_dir/assets"
    
    # Create mod.xml
    cat > "$mod_dir/mod.xml" <<EOF
<Mod
    name="$mod_name"
    description="My awesome Noita mod"
    author="Your Name"
    version="1.0"
>
    <LuaChunk source="init.lua" />
</Mod>
EOF

    # Create init.lua
    cat > "$mod_dir/init.lua" <<'EOFLUA'
-- Main entry point for the mod
-- Called by the game when the mod is loaded

function on_init()
    -- Initialize your mod here
    print("[my-mod] Initialized")
end

-- Called every frame
function on_update(dt)
    -- Update logic here
    -- dt = time since last frame (seconds)
end

-- Called when the world is being updated
function on_world_update()
    -- World update logic here
end

-- Called after world update
function on_world_update_post()
    -- Post-update hook (good for telemetry or profiling)
end
EOFLUA

    # Create a simple component
    cat > "$mod_dir/components/example_component.lua" <<'EOFLUA'
-- Example component to inherit from
-- This component will be hooked when the corresponding entities are created.

local ExampleComponent = Class.new(function(self, entity, owner, comps)
    -- entity: the entity that has this component
    -- owner: the parent entity that this child-entity belongs to
    -- comps: every existing component that this entity has
end)

function ExampleComponent:on_entity_created(self)
    -- Handler for when the object is attached to an entity get
    -- "owner" is the parent entity
    log("ExampleComponent: Attached to entity")
end

function ExampleComponent:update(self, dt)
    -- update is called every frame
    -- dt is time passed in seconds
end

return ExampleComponent
EOFLUA

    # Create a README
    cat > "$mod_dir/README.md" <<EOF
# $mod_name

Describe what your mod does here.

## Installation

Copy this folder to your mods directory.

## Usage

Describe usage instructions here.

## Credits

Credit contributions here if any.
EOF

    echo ""
    echo "✓ Created mod scaffold"
    echo ""
    echo "Structure:"
    echo "  $mod_dir/"
    echo "  ├── mod.xml"
    echo "  ├── init.lua"
    echo "  ├── README.md"
    echo "  ├── components/"
    echo "  │   └── example_component.lua"
    echo "  └── assets/"
    echo ""
    echo "Next steps:"
    echo "  1. Edit $mod_dir/mod.xml to set description, author, version"
    echo "  2. Implement your mod logic in $mod_dir/init.lua"
    echo "  3. Install: tools/mod-cli.sh install $mod_dir"
}

main() {
    if [ $# -lt 1 ]; then
        usage
    fi
    
    local cmd="$1"
    shift
    
    case "$cmd" in
        create|new|init)
            if [ "$#" -lt 1 ]; then
                echo "Error: mod name is required" >&2
                usage
            fi
            scaffold_mod "$@"
            ;;
        --help|-h)
            usage
            ;;
        *)
            echo "Unknown command: $cmd" >&2
            usage
            ;;
    esac
}

main "$@"