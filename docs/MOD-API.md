# Mod API Reference

This document describes the mod-development API exposed by mina4mac.

## Overview

mina4mac runs the game as a guest process on an ARM64 host, with a Lua bridge that connects the two. The guest side runs the original x86 LuaJIT 2.0.4, while the host side runs host LuaJIT 2.1 (ARM64, JIT on).

Every Lua call crosses from guest to host via trampolines in `runtime/lua51.c`. This allows the host to inject globals into every Lua state, creating opportunities for new mod APIs.

## Existing Host Globals

### `mina4mac_telemetry(message)`

Sends a message to the telemetry stream, which gets appended to the `[fps]` lines in `~/Library/Logs/mina4mac.log`.

**Parameters:**
- `message` (string): The message to send

**Returns:** Nothing

**Example:**
```lua
function OnWorldPostUpdate()
    if GameGetFrameNum() % 60 == 0 then
        local player = EntityGetWithTag("player_unit")[1]
        if player then
            local x, y = EntityGetTransform(player)
            mina4mac_telemetry(string.format("pos %.0f,%.0f", x, y))
        end
    end
end
```

**Notes:**
- This is the established pattern for mod-to-host communication
- Called from guest Lua, routed to host, appended to the log
- Non-blocking; the message is buffered

## Sandbox Restrictions

The mod sandbox (enforced in `runtime/lua51.c`) disables these libraries:
- `io` — file I/O
- `os` — system access
- `package` — module loading
- `debug` — debugger access
- `ffi` — foreign function interface

Any attempt to open a patched library causes an abort (simulating the original access-violation behavior on x86 Windows).

## Guest Lua API

The guest Lua has access to the game's standard API:

### Entity Functions

```lua
EntityGetWithTag(tag)              -- Get all entities with the tag
EntityGetInRadius(x, y, radius)  -- Get all entities in radius
EntityGetRadius(x, y, radius, tag) -- Count entities with tag in radius
EntityGetComponentValue(entity, component, field) -- Read component field
```

### Game State Functions

```lua
GameGetFrameNum()                  -- Current frame number
BiomeMapGetName(x, y)             -- Get biome name at world position
```

### Physics Functions

```lua
PhysicsBodyComponent              -- Component for physics bodies
PhysicsBody2Component             -- Component for rigid bodies
```

## Building a Mod

### Directory Structure

```
mods/my-mod/
├── init.lua              -- Main Lua file
├── mod.xml               -- Metadata (name, description, author)
├── components/           -- Lua components
└── assets/              -- Textures, sprites
```

### mod.xml Format

```xml
<Mod
    name="my-mod"
    description="What my mod does"
    author="Your Name"
    version="1.0"
>
    <!-- Lua files -->
    <LuaChunk source="init.lua" />
    
    <!-- Assets (optional) -->
    <Asset file="assets/textures.png" />
</Mod>
```

### init.lua Pattern

```lua
-- Called once on mod load
function on_init()
    -- Initialize your mod
end

-- Called every frame
function OnWorldUpdate()
    -- Main update loop
end

-- Called after world update
function OnWorldPostUpdate()
    -- Post-update hook (good for telemetry)
end

-- Register callbacks
add_update_callback(on_init)
add_world_update_callback(OnWorldUpdate)
add_world_post_update_callback(OnWorldPostUpdate)
```

## Telemetry Pattern

The most common pattern is to report state to the host:

```lua
local TELEMETRY_INTERVAL = 60  -- frames

function OnWorldPostUpdate()
    if GameGetFrameNum() % TELEMETRY_INTERVAL ~= 0 then
        return  -- Skip this frame
    end
    
    local player = EntityGetWithTag("player_unit")[1]
    if not player then
        mina4mac_telemetry("f " .. GameGetFrameNum() .. ", no player")
        return
    end
    
    local x, y = EntityGetTransform(player)
    local biome = BiomeMapGetName(x, y)
    local nearby = EntityGetInRadius(x, y, 1024) or {}
    local enemies = EntityGetInRadiusWithTag(x, y, 1024, "enemy") or {}
    
    mina4mac_telemetry(string.format(
        "f %d, %s at %.0f,%.0f, entities %d, enemies %d",
        GameGetFrameNum(),
        biome,
        x, y,
        #nearby,
        #enemies
    ))
end
```

## Performance Considerations

- **Telemetry has overhead**: Calling host functions crosses the guest/host boundary
- **Batch your telemetry**: Emit once per N frames, not every frame
- **Cache expensive computations**: If you're scanning the world, cache the result

## Debugging

### Viewing Telemetry

The `[fps]` log lines go to:
- `~/Library/Logs/mina4mac.log`
- Previous runs: `mina4mac.log.1` to `.5` (newest first)

### Stderr Output

If your mod prints to stderr, it will appear in:
- The terminal running the game
- `build/perfbench_<type>.log` when running benchmarks

### Common Pitfalls

1. **Accessing the sandboxed libraries**: Attempting to `require("io")` will abort
2. **Cross-boundary pointer issues**: Lua objects are allocated from the guest heap
3. **Infinite loops**: The guest has no timeout; a stuck `while true do end` freezes the game

## Examples

### Telemetry Mod

See `tools/telemetry/init.lua` for a complete example that:
- Finds the player (handles polymorph)
- Counts entities and enemies
- Reports biome and position

### Perfbench Mod

See `tools/perfbench/init.lua` for a more complex example that:
- Spawns entities in a controlled pattern
- Measures frame timing
- Writes results to a file

## Future API Extensions

Planned additions (not yet implemented):

- `mina4mac_screenshot()` — trigger a screenshot
- `mina4mac_log(level, message)` — structured logging to host
- `mina4mac_query(lua_code)` — evaluate Lua code on the host
- `mina4mac_register_command(name, callback)` — register a chat command

These would require a REPL/socket API, which is under consideration.

## Resources

- **Source code**: `runtime/lua51.c` (the Lua bridge)
- **Example mods**: `tools/telemetry/`, `tools/perfbench/`
- **Game API docs**: Consult the official Noita modding wiki

## Getting Help

- Check the existing mods for patterns
- Read the source code of the telemetry and perfbench mods
- Ask in the Noita modding Discord

---

**Note**: This API is specific to mina4mac and does not apply to the original Windows version of Noita. Mods that use these APIs will only work on this platform.