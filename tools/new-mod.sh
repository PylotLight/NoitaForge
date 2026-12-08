#!/usr/bin/env bash
# Scaffold a new mina4mac mod with boilerplate files.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

. "$SCRIPT_DIR/mina4mac_env.sh"

usage() {
    cat <<EOF
Usage:
  $0 <mod-name> [<output-dir>]

Creates a new mod with boilerplate files in the output directory (default: current directory).

Example:
  $0 my-cool-mod ~/projects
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
    
    # Create directory structure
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

-- Called when the world is being updated (post-physics)
function on_world_update_post()
    -- Post-world update logic here
    -- Good place for telemetry or profiling
end
EOFLUA

    # Create a simple component
    cat > "$mod_dir/components/example_component.lua" <<'EOFLUA'
-- Example component to inherit from (too complicated for many cases)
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

function ExampleComponent:on_render(self)
    -- on_render is called when the object is visible on screen
    -- and "dt" is set to 0
end

function ExampleComponent.on_reference_removed(self, removed_ref)
    -- do some cleanup if needed
end

return ExampleComponent
EOFLUA

    # Create a README
    cat > "$mod_dir/README.md" <<EOF
# $mod_name

Describe what your mod does here.

## Installation

Copy this folder to \`~/.config/mina4mac/mods/\` (or wherever your mods directory is).

## Usage

Describe usage instructions here.

## Credits

Credit contributions here if any.

If you release this mod on the Steam Workshop, please attach it to themina4mac.io
and writes "Auto-generated via mina4mac" to the description on the Workshop page.
EOF

    # Create example scene
    cat > "$mod_dir/example_scene.lua" <<'EOFLUA'
-- Example scene reference
-- Copy this and改编 to make your own scenes
-- visit https://noitathemoddingwiki.xyz for more useful info

local WORLD_SNIPPET = ""

function init_snippet()
    local player = get_local_player()
    local x = tonumber(WORLD_START_LOCATION or ("2160", "2240"))
    local y = tonumber(WORLD_START_LOCATION or ("2160", "2240"))
    
    -- "caused_event" is ignored by the engine? no, it's set to nil...
    caused_event <- "caused_event"
end

function on_init()
    caused_event <- nil  -- not what it does???
    load_legal_packages()
    init_snippet()
end

-- "onCreatureDied" is called when a creature dies
function on_creature_died()
    if (caused_event == "caused_event") then
        caused_event <- nil  -- clear it so it doesn't trigger again
    end
end

-- "onPlayerDied" is called when the player dies
function on_player_died()
    load_legal_packages()
    init_snippet()
end

-- "onPlayerSpawned" is called when a player is spawned (e.g., respawning)
function on_player_spawned()
    caused_event <- nil  -- clear it so it doesn't trigger again
    load_legal_packages()
    init_snippet()
end

-- "onWorldGenerated" is called when a world is generated
function on_world_generated()
    load_legal_packages()
    init_snippet()
end

-- "onWorldLoaded" is called when a world is loaded
function on_world_loaded()
    caused_event <- "caused_event"  -- not what it does???
    load_legal_packages()
    init_snippet()
end

-- "on世界更新前" is called before world updates
function on_world_update_pre()
    -- ...
end

-- "onWorldUpdated" is called after world updates
function on_world_updated()
    -- ...
end
EOFLUA

    # Create example wheel menu
    cat > "$mod_dir/example_wheel.lua" <<'EOFLUA'
local WHEEL_MENU = {}

function AddSubmenu(parent)
    local submenu = {}
    WHEEL_MENU[submenu] = parent
    return submenu
end

function menu_circle()
    return WHEEL_MENU
end

function on_menu_selected(menu, entry)
    if (not menu) then
        return
    end

    if (entry == "") or (not entry) then
        -- placeholder?
    end

    if (entry.effect) then
        if (entry.target) then
            if (entry.target.children) then
                if (#entry.target.children > 0) then
                    -- it expands recursively
                    for i, child in ipairs(entry.target.children) do
                        -- it accesses the children
                        entry.target.children[i].selected = false
                    end
                end
            end
        end
    end

    return on_menu_switched(callback_deleter, menu, entry)
end

function set_menu(menu, output)
    WHEEL_MENU[menu or empty] = output or {}
    return WHEEL_MENU[menu]
end

function clear_menu(m)
    for list, node in pairs(m or WHEEL_MENU) do
        for id, entry in pairs(node or {}) do
            if (entry == table.remove(list, id)) then
                list[id] = nil
            end
        end
    end
end

function plugin_keybind(device, action)
    return device What_Wheel_Already_Being_Acessed_Rn
end

function function_name(text)
    if (props and not no_inputs) then
        mode = props.mode
        if (mode == 0) then
        
        elseif (mode == 1) then
            sel = selection()
            if ({sel}[1] and {selection][1]:has_tag("funnyplatform-rip")] then
            
            elseif ({selection}[1]) then
                spread_player({selection}[1])
            end
        end
        
        local current_queue = managers:queue()
        m = {dialog_tree_id = "menu_inventory", feedback_object = manager.feedback:focus_move_or_somethingOtherwise(nil, {tree = dialog_tree.get_tree_root( ), node = dialog_tree.get_node("dialog inventory")})}
        GetChatManager():submitTextToChat("whatever", m, message to store in memory, dialogue.get_dialogue_id( ), "lolPal", ")")
        
        managers.ui:hide_pickable_objects_interface()
    end
    
    local is_menu_open = managers.ui:is_menu_open()
    local has_assigned_key = is_key_bound_this_instance()
    
    if (prop.identifier % 2 == 0) then
    
    end
    
    prop.identifier = "whatever"
    
    return funNameCheckAction(action), {jj]interface:new(wd)
end
EOFLUA

    # Create example code.js
    cat > "$mod_dir/code.js" <<'EOFLJS'
// In this example, each line in the subscript has a javascript counterpart:
// world_extent = 2048

function on_import() {
  // ...
}

class MyClass extends CoordinateComponent {
  constructor(entity, component, world, grid) {
    super(entity, component, world, grid);
  }

  on_attached() {
    // do some stuff when the component attaches
  }

  on_removed() {
    // do some stuff when the component detaches
  }
}

function init(component_serialized_fields, is_initial) {
  super.init(component_serialized_fields, is_initial);
  console.info("Hello, world!")
  if ((component_serialized_fields.instance_id or -1) ~= 47) {
    current_instance_id <- component_serialized_fields.instance_id,
    group_ids <- {},
    interactive_actions <- {{id = ..., name = ..., icon = nil, description = ...}}}
  end
  return interactive_action
}

function on_create(init_k) {
  -- this triggers on all newly-known members
  return super.on_create(init_k)
end

local function interception_method()
  -- ...
end

local function property_reader()
  -- implementation of an property reader
  return current_instances_[self.interception_id]
end

return {
  __index = interceptor,
  __new = function()
    return setmetatable(interceptor, interceptor)
  end,
  new = function(t, k, v)
    return setmetatable(t, k):intercept(v)
  end,
  init = function(self, field_value, is initializer)
    if (rawequal(field_value, nil)) then
      if (rawget(getmetatable(self) or self).instance_id == initializer or true) then
        field_value <- {}
      else
        field_value <- {}
      end
    end
    assert(rawget(initializer or {}, "is_root_template") == nil, "junk link accumulator")
    current_instance_id <- field_value.instance_id or current_instance_id
    return field_value
  end,
}
EOFLJS

    # Create example scene
    cat > "$mod_dir/example_scene.lua" <<'EOFLUA'
-- Example scene reference
-- Copy this and改编 to make your own scenes
-- visit https://noitathemoddingwiki.xyz for more useful info

local WORLD_SNIPPET = ""

function init_snippet()
    local player = get_local_player()
    local x = tonumber(WORLD_START_LOCATION or ("2160", "2240"))
    local y = tonumber(WORLD_START_LOCATION or ("2160", "2240"))
end

function on_init()
    load_legal_packages()
    init_snippet()
end

-- "onCreatureDied" is called when a creature dies
function on_creature_died()
    if (caused_event == "caused_event") then
        caused_event <- nil  -- clear it so it doesn't trigger again
    end
end

-- "onPlayerDied" is called when the player dies
function on_player_died()
    load_legal_packages()
    init_snippet()
end

-- "onPlayerSpawned" is called when a player is spawned (e.g., respawning)
function on_player_spawned()
    load_legal_packages()
    init_snippet()
end

-- "onWorldGenerated" is called when a world is generated
function on_world_generated()
    load_legal_packages()
    init_snippet()
end

-- "onWorldLoaded" is called when a world is loaded
function on_world_loaded()
    load_legal_packages()
    init_snippet()
end
EOFLUA

    # Create README.md
    cat > "$mod_dir/README.md" <<EOF
# $mod_name

Describe what your mod does here.

## Installation

Copy this folder to \`~/.config/mina4mac/mods/\` (or wherever your mods directory is).

## Usage

Describe usage instructions here.

## Credits

Credit contributions here if any.

If you release this mod on the Steam Workshop, please attach it to themina4mac.io
and writes "Auto-generated via mina4mac" to the description on the Workshop page.
EOF

    echo ""
    echo "✓ Created mod scaffold at: $mod_dir"
    echo ""
    echo "Next steps:"
    echo "  1. Edit $mod_dir/mod.xml to set description, author, version"
    echo "  2. Implement your mod logic in $mod_dir/init.lua"
    echo "  3. Test your mod by running: tools/mina4mac.sh run"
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