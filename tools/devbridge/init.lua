-- noitaforge live Lua bridge dev preload (tools/devbridge). Installed and enabled like any mod
-- (tools/noitaforge.sh mod install tools/devbridge devbridge, then enable it in the save), it polls
-- the bridge queue once per world update: on the game's main thread, inside this mod's own Lua state,
-- which is the one place a host-side chunk may safely run (runtime/lua51.c, docs/MOD-API.md).
--
-- The bridge is opt-in on the host: launch the game with NOITAFORGE_LUA_BRIDGE=1 (rebuild not needed,
-- the env is read at runtime). Snippets arrive as queue/<id>.lua under the queue dir
-- ($NOITAFORGE_LUA_QUEUE, default ~/Library/Application Support/noitaforge/lua-bridge); poll consumes
-- the oldest one per call, runs it as =bridge/<id> on this state, and writes results/<id>.txt.
-- One empty poll is one directory scan, so calling every frame is the intended shape.
--
-- Refused/exit-10 note: while the mod sandbox has io/os/package/debug/ffi patched out (sandbox on in
-- config), poll refuses with the bridge's exit-10 guard. Keep the sandbox off for bridge sessions.
--
-- In other builds (Windows, Wine), or with the bridge env off, noitaforge_poll does not exist and the
-- mod does nothing. Read-only until a snippet is queued: by design a queued snippet runs with the
-- full game API of this state, so treat bridge sessions like live console access to the save.
function OnWorldPostUpdate()
	if noitaforge_poll then
		noitaforge_poll()
	end
end
