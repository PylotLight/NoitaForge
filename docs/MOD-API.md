# Mod API Reference

What a mod can actually use here, and what noitaforge adds on top. Everything in
"noitaforge host globals" and "Testing" is specific to this fork; everything under
"Game callbacks" and "GUI overlay" is the game's own API, verified against the
pinned `noita.exe` builds (GOG `f0f5ffd1…`, Steam `808d2a0a…`).

A previous revision of this document described APIs that do not exist
(`add_update_callback`, `<LuaChunk>`, `<Asset>`, `OnWorldUpdate`). They are gone;
the entries below were checked against the binary and the mods in `tools/`.

## Overview

The game runs as a guest process on an ARM64 host. Every `lua_*` call the game
makes crosses the bridge in `runtime/lua51.c` into host LuaJIT 2.1, which is
where noitaforge injects its own globals into **every** Lua state
(`add_telemetry()` in `open_base`, and the same pair on the other openlib
paths). A mod therefore sees `noitaforge_telemetry` / `noitaforge_exit` whether it
runs in the main state or a sandboxed one.

On other builds (Windows, Wine) those globals do not exist. Mods guard with
`if noitaforge_telemetry then … end` and stay portable.

## noitaforge host globals

### `noitaforge_telemetry(message)`

Keeps `message` (a string) in a host buffer. With `NOITAFORGE_FPS=1` the runtime
appends the latest buffered message to the once-a-second `[fps]` line
(`count_frame` in `runtime/sdl2.c`). That is the only observation channel the
host offers: there is no log sink of its own, and `print()` output is dropped in
release builds (which is why `tools/perfbench` writes to a file).

### `noitaforge_exit([code])`

Raises a quit request; the SDL bridge delivers it as `SDL_QUIT` on the next
`SDL_PollEvent`, so the game exits through its own loop (outputs flushed, config
written). Returns `code` (default 0). A mod that is done measuring ends the run
itself instead of waiting for a watchdog.

### Live bridge: `noitaforge_poll()` / `noitaforge_log(message)` (opt-in)

With `NOITAFORGE_LUA_BRIDGE=1` in the game's environment, every state also gets
two host globals, registered at the same points as the pair above. With the env
unset (the default) they are not registered at all — `type(noitaforge_poll)` is
`nil`, exactly as before the bridge existed. The budget
(`NOITAFORGE_LUA_BRIDGE_MAXINSTR`, below) and the queue dir come from the same
env family:

| variable | meaning |
|---|---|
| `NOITAFORGE_LUA_BRIDGE=1` | enable the bridge (registry + the two globals) |
| `NOITAFORGE_LUA_QUEUE=<dir>` | queue dir override (default `~/Library/Application Support/noitaforge/lua-bridge`, created `0700`) |
| `NOITAFORGE_LUA_BRIDGE_MAXINSTR=<n>` | per-snippet instruction budget (default 1,000,000) |

`tools/devbridge` is the preload mod: `OnWorldPostUpdate` calls
`noitaforge_poll()` once per frame (a no-op where the global is absent). Poll
does one scan of `<queue>/` and executes the oldest `queue/<id>.lua` (ids sort
lexicographically, so clients should mint sortable ids) **on the calling state,
on its owning thread** — never from a foreign thread — as the chunk
`=bridge/<id>`, under an instruction-count hook (the JIT engine is paused for
the snippet so the count can fire, and restored after) and the same guest-CPU
save/restore discipline as a guest `lua_pcall`. The queue file is consumed when
read (a snippet runs at most once). Poll returns `true` iff a snippet ran
(ok or error), `false` on an empty queue or a refusal.

Results land in `results/<id>.txt`: a `status: ok|error` line, then the payload
— return values serialised with `tostring`, tab-separated, capped at 4096 bytes
(`[truncated]` marks the cut). Errors (including a snippet calling a guest
function that errors, a `coroutine.yield` — treated as an error, never resumed
across the boundary — and budget exhaustion, whose message says `timeout`)
become `status: error` with the error message as the payload; the game keeps
running either way. Every execution appends an audit line
(`[<epoch>] bridge state=<seq> id=<id> status=… bytes=<chunk size>`) to
`bridge.log`; with `NOITAFORGE_TRACE_LUA=1` the same facts also go to stderr.
`noitaforge_log(message)` appends the message verbatim to the same
`bridge.log`, which rotates to `bridge.log.1` past 256 KiB. `noitaforge_telemetry`
keeps its exact old semantics; the log sink is additive.

The runtime keeps a registry of live states (in `luaL_newstate`/`lua_close`,
generation-counted so a reused guest pointer never aliases a dead state) and
rewrites `states.txt` in the queue dir on registry changes and executions:
tab-separated rows `seq, guest (0x…), owner (pthread), opened (epoch), age_s,
sandbox (bitmask sampled at open-libs: io=1 os=2 package=4 debug=8 ffi=16),
last_poll (epoch), polls, generation`. Execution is *targeted* by enabling the
dev mod in the intended save — there is no "main state" guessing.

Sandbox: while any of the io/os/package/debug/ffi thunks is patched (sandbox
on), poll audits `refused-sandbox` and takes the bridge's exit-10 guard —
snippet execution in a patched state is refused outright, not merely warned
about. Keep the sandbox off for bridge sessions (as `tools/perfbench.sh` does
for its runs). A snippet that runs can mutate the world like any mod code:
snapshot first if the save matters.

## Mod layout and manifest

```
mods/my-mod/
├── init.lua     -- loaded automatically by convention
└── mod.xml      -- metadata
```

The manifest is a bare `<Mod>` element carrying attributes; **it has no child
elements**. The game loads `init.lua` by convention — there is no `<LuaChunk>`
or `<Asset>` element, and none of the game's own mods or `tools/`'s use one.
Attributes seen on working mods (`tools/telemetry`, `tools/perfbench`, and the
bundled example/nightmare/daily_practice):

| attribute | meaning |
|---|---|
| `name` | display name (the mods menu keys entries by directory name) |
| `description` | shown in the mods menu |
| `request_no_api_restrictions="1"` | ask for the full Lua API (io/os/…); see Sandbox |
| `is_game_mode="1"` | appear in the new-game menu as a game mode |
| `ui_newgame_*`, `is_translation`, `translation_*_path` | menu banner / translation wiring |

## Game callbacks

The game invokes these by name if the mod defines them; there is no
registration function of any kind. Verified present in the pinned builds:

`OnModPreInit`, `OnModInit`, `OnModPostInit`, `OnWorldInitialized`,
`OnPlayerSpawned`, `OnPlayerDied`, `OnWorldPreUpdate`, `OnWorldPostUpdate`,
`OnMagicNumbersAndWorldSeedInitialized`, `OnModSettingsChanged`.

`OnWorldPostUpdate` runs on the main thread after each world update; it is the
hook `tools/telemetry` and `tools/perfbench` use, and the right place for both
telemetry and overlay painting.

Commonly used game API (signatures as embedded in the binary):

```lua
EntityGetWithTag(tag) -> {entity}
EntityGetInRadius(x, y, radius) -> {entity}
EntityGetInRadiusWithTag(x, y, radius, tag) -> {entity}
EntityGetTransform(entity) -> x, y
EntityGetFirstComponent(entity, component) -> component
GameGetFrameNum() -> int
GameGetRealWorldTimeSinceStarted() -> seconds
BiomeMapGetName(x, y) -> string
```

## Sandbox

With the sandbox on (`mods_sandbox_enabled="1"` in
`<save>/save_shared/config.xml`) the game strips `io`, `os`, `package`,
`debug` and `ffi` from mod states; the bridge also verifies the game's own
patch table and aborts on a tampered one. The game API and the two host globals
are unaffected.

A mod that writes files needs both halves: `request_no_api_restrictions="1"` in
its manifest **and** the sandbox off in config (the game rewrites config.xml on
exit, so `tools/perfbench.sh` forces it off for the run and restores it after).
`tools/fps_counter` needs neither: it draws with the game API and reports
through a host global.

## GUI overlay

On-screen text goes through the game's GUI object API (verified signatures):

```lua
GuiCreate() -> gui:obj
GuiStartFrame(gui:obj)
GuiText(gui:obj, x, y, text, scale, font, font_is_pixel_font)
GuiGetScreenDimensions(gui:obj) -> width, height
GuiDestroy(gui:obj)
```

Observed behaviour (`tools/fps_counter`, confirmed on screen): a widget is only
on screen for the frames it is painted into. Painting the counter once, or only
when its number changes, makes it flash; **painting it in every
`OnWorldPostUpdate` keeps it steady**. The fps figure itself can still be
recomputed a few times a second (a 0.25 s window smooths jitter) — only the
paint has to be per-frame. Coordinates are in the GUI coordinate system from
`GuiGetScreenDimensions`; `(10, 10)` is top-left.

```lua
local gui
function OnWorldPostUpdate()
    if not gui then gui = GuiCreate() end
    GuiStartFrame(gui)
    GuiText(gui, 10, 10, string.format("%.1f fps", fps), 1.0, "", false)
end
```

## Testing and observation

Unattended runs follow `tools/perfbench.sh`: launch `build/noitaforge` with
`-no_logo_splashes -gamemode 0` under `caffeinate`, **wait for the mod's own
output** (a telemetry suffix on the `[fps]` lines, or a file the mod writes)
rather than a fixed sleep — first-world generation spends seconds in its first
frame and a run that is killed early shows nothing and proves nothing. Stop the
game pid first (TERM, then KILL), the wrapper last.

`tools/screenshot.sh` captures the game window (`build/winlist` from
`tools/winlist.c`); note the window may be attributed to the caffeinate wrapper
pid rather than the game's own, so search both.

Log destinations: the packaged app's launcher writes `~/Library/Logs/noitaforge.log`
(previous launches in `.1`–`.5`); a raw `build/noitaforge` run puts `[fps]` lines
on stderr.

## Pitfalls

- Killing the game before it finishes loading yields empty output that looks
  like a broken mod; wait for the mod's output (above).
- `print()` is dropped in release builds: write to a file (needs the sandbox
  off) or use `noitaforge_telemetry`.
- A stuck `while true do end` in a mod freezes the game; there is no timeout.
- Gating an overlay's *paint* makes it flash; gate the *measurement*, not the
  paint.

## Examples in-tree

- `tools/telemetry/` — once-a-second state report via `noitaforge_telemetry`
- `tools/perfbench/` — pinned seed, scene setup, file output, self-exit
- `tools/fps_counter/` — steady on-screen counter (per-frame paint) plus telemetry