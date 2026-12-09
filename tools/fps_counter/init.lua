-- mina4mac on-screen fps/frame-time counter
-- Draws a live fps counter in the top-left corner of the screen.

local gui = nil
local frame_count = 0
local last_time = 0
local fps = 0
local frame_time = 0

function OnWorldPostUpdate()
	if not mina4mac_telemetry then return end
	
	frame_count = frame_count + 1
	local now = GameGetRealWorldTimeSinceStarted()
	local dt = now - last_time
	
	if dt >= 0.25 then  -- Update 4 times per second
		fps = frame_count / dt
		frame_time = dt * 1000 / frame_count
		last_time = now
		frame_count = 0
		
		-- Draw the fps counter on screen
		if not gui then
			gui = GuiCreate()
		end
		
		GuiStartFrame(gui)
		
		local text = string.format("%.1f fps (%.2f ms)", fps, frame_time)
		GuiText(gui, 10, 10, text, 1.0, "", false)
		
		-- Report to telemetry
		mina4mac_telemetry(string.format("fps %.1f, frame %.2f ms", fps, frame_time))
	end
end

function OnModInit()
	last_time = GameGetRealWorldTimeSinceStarted()
	print("[mina4mac_fps] fps counter initialized")
end