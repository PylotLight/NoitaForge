-- noitaforge on-screen fps/frame-time counter.
-- The fps figure is recomputed 4x/second (a 0.25 s window smooths the jitter), but the text
-- is repainted EVERY frame: the GUI object is immediate-mode, showing only what was drawn into
-- it on the current frame, so painting solely when the number changes makes the counter flash.

local gui = nil
local frame_count = 0
local last_time = 0
local fps = 0
local frame_time = 0

function OnWorldPostUpdate()
	frame_count = frame_count + 1
	local now = GameGetRealWorldTimeSinceStarted()
	local dt = now - last_time

	if dt >= 0.25 then -- recompute the rate 4 times a second
		fps = frame_count / dt
		frame_time = dt * 1000 / frame_count
		last_time = now
		frame_count = 0
		if noitaforge_telemetry then
			noitaforge_telemetry(string.format("fps %.1f, frame %.2f ms", fps, frame_time))
		end
	end

	if not gui then
		gui = GuiCreate()
	end
	GuiStartFrame(gui)
	GuiText(gui, 10, 10, string.format("%.1f fps (%.2f ms)", fps, frame_time), 1.0, "", false)
end

function OnModInit()
	last_time = GameGetRealWorldTimeSinceStarted()
end
