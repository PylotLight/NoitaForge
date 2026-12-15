-- NoitaForge Engines (Pass 56 B3 fallback surface): Options > Mod Settings
-- > NoitaForge > Engines. Readout truth comes from the host snapshot
-- (noitaforge_engines(), runtime/engine_settings.c - same source as
-- the window title); writes go through noitaforge_request_engine(),
-- which execs the fixed single-writer helper. Saved choices apply on
-- next launch only; env overrides lock the row.
-- Registration mirrors the bundled example mod's settings.lua shape:
-- plain dofile (not dofile_once), a GLOBAL mod_settings table,
-- mod_settings_version, scoped real settings with values lists, and the
-- example's ModSettingsUpdate/GetCount/Gui definition order at the tail.
-- Narrower variants (local table, all-not_setting rows, reordered tail)
-- loaded fine but never appeared in the Mod Settings list in live tests;
-- this exact shape does. The two example helper functions above the
-- table are kept for the same reason (dead code, kept deliberately).
dofile("data/scripts/lib/mod_settings.lua")

-- Trust registration happens at the END of this file (see bottom):
-- the host captures this chunk's ModSettingsGui function identity and
-- authorizes writes only inside its dynamic extent (re-review H4).

function mod_setting_bool_custom( mod_id, gui, in_main_menu, im_id, setting )
	local value = ModSettingGetNextValue( mod_setting_get_id(mod_id,setting) )
	local text = setting.ui_name .. " - " .. GameTextGet( value and "$option_on" or "$option_off" )

	if GuiButton( gui, im_id, mod_setting_group_x_offset, 0, text, 1, "data/fonts/font_pixel_runes.xml", true ) then
		ModSettingSetNextValue( mod_setting_get_id(mod_id,setting), not value, false )
	end

	mod_setting_tooltip( mod_id, gui, in_main_menu, setting )
end

function mod_setting_change_callback( mod_id, gui, in_main_menu, setting, old_value, new_value  )
	print( tostring(new_value) )
end


local mod_id = "noitaforge_engines"
mod_settings_version = 1

local function cap(s)
    if s == "native" then return "Native" end
    if s == "fmod" then return "FMOD" end
    if s == "metal" then return "Metal" end
    if s == "gl" then return "OpenGL" end
    if s == "stub" then return "Silent (stub)" end
    if s == nil or s == "" then return "default" end
    return s
end

local function src_text(src)
    if src == "env" then return "environment override" end
    if src == "saved" then return "saved choice" end
    if src == "fallback" then return "fallback" end
    if src == "pending" then return "resolving" end
    return "default"
end

-- Effective (post-resolver, what is running now) versus Saved (what the
-- settings file holds for next launch) are always shown distinctly.
local function title_text(eff, src, saved, fb)
    local t = cap(eff) .. " (" .. src_text(src) .. ")"
    t = t .. " | Saved: " .. cap(saved)
    if fb and fb ~= "" then t = t .. " | " .. fb end
    return t
end

local function request(kind, want, gui, im_id)
    if not noitaforge_request_engine then return end
    local ok, msg = noitaforge_request_engine(kind, want)
    if not ok then
        GuiText(gui, 0, 0, " (" .. tostring(msg) .. ")")
    end
end

local function engine_row(kind)
    return function(mod_id_, gui, in_main_menu, im_id, setting)
        local st = noitaforge_engines and noitaforge_engines() or nil
        if not st then
            GuiText(gui, mod_setting_group_x_offset, 0, setting.ui_name .. ": unavailable in this build")
            return
        end
        local is_audio = kind == "audio"
        local eff = is_audio and st.audio_effective or st.gfx_effective
        local src = is_audio and st.audio_source or st.gfx_source
        local saved = is_audio and st.audio_saved or st.gfx_saved
        local pending = is_audio and st.audio_pending or st.gfx_pending
        local fb = is_audio and st.audio_fallback or st.gfx_fallback
        local locked = src == "env"
        local fmod_gone = is_audio and not st.fmod_available
        -- In the FMOD-unavailable branch the reason is shown once (below);
        -- repeating the status fallback here pushed the buttons off-panel.
        local label_fb = fb
        if fmod_gone then label_fb = nil end
        local label = setting.ui_name .. ": " .. title_text(eff, src, saved, label_fb)
        local extra_line = nil
        GuiLayoutBeginHorizontal(gui, 0, 0)
        GuiText(gui, mod_setting_group_x_offset, 0, label)
        if locked then
            GuiText(gui, 0, 0, " (locked by environment override)")
        elseif pending and pending ~= "" then
            GuiText(gui, 0, 0, "Saved. Quit and relaunch Noita. Applies next launch; quit Noita first.")
        elseif fmod_gone then
            -- The FMOD option is disabled with its reason; Native stays
            -- selectable so a saved FMOD choice can be cleared in-game.
            -- Buttons come before the reason text: the horizontal layout
            -- does not wrap, and a long probe reason would otherwise push
            -- the recovery buttons past the panel edge.
            if GuiButton(gui, im_id + 100, 0, 0, "Re-check FMOD") then
                noitaforge_engines(true)
            end
            if saved == "fmod" then
                if GuiButton(gui, im_id, 0, 0, "Switch to Native") then
                    request("audio", "native", gui, im_id)
                end
            end
            extra_line = "FMOD unavailable: " .. tostring(st.fmod_reason or "probe failed")
        else
            local want
            if is_audio then
                want = (saved == "fmod") and "native" or "fmod"
            else
                want = (saved == "metal") and "gl" or "metal"
            end
            if GuiButton(gui, im_id, 0, 0, "Switch to " .. cap(want)) then
                request(kind, want, gui, im_id)
            end
        end
        GuiLayoutEnd(gui)
        if extra_line then
            GuiText(gui, mod_setting_group_x_offset, 0, extra_line)
        end
        if is_visible_string(setting.ui_description) then
            GuiTooltip(gui, setting.ui_description, "")
        end
    end
end

local function reset_row(mod_id_, gui, in_main_menu, im_id, setting)
    local st = noitaforge_engines and noitaforge_engines() or nil
    if not st then return end
    local audio_saved = st.audio_saved ~= nil and st.audio_saved ~= ""
    local gl_saved = st.gfx_saved ~= nil and st.gfx_saved ~= ""
    if not (audio_saved or gl_saved) then return end
    GuiLayoutBeginHorizontal(gui, 0, 0)
    GuiText(gui, mod_setting_group_x_offset, 0, "Saved engines: reset to defaults (next launch)")
    if GuiButton(gui, im_id, 0, 0, "Reset saved engines") then
        if audio_saved and st.audio_source ~= "env" then request("audio", "default", gui, im_id) end
        if gl_saved and st.gfx_source ~= "env" then request("graphics", "default", gui, im_id) end
    end
    GuiLayoutEnd(gui)
end

mod_settings = {
    {
        id = "_",
        ui_name = "NoitaForge engine selection (applies next launch)",
        not_setting = true,
    },
    {
        category_id = "engines",
        ui_name = "NoitaForge Engines",
        ui_description = "Effective backends (the window title shows the same). Saved choices apply on next launch; environment overrides win over saved choices and lock the row.",
        foldable = false,
        settings = {
            {
                id = "audio_engine",
                ui_name = "Audio engine",
                ui_description = "Native audio, or FMOD via the setup-probed library. FMOD is disabled when the probe fails; a saved FMOD choice falls back to audible Native at launch.",
                value_default = "native",
                values = { {"native","Native"}, {"fmod","FMOD"} },
                scope = MOD_SETTING_SCOPE_RUNTIME_RESTART,
                ui_fn = engine_row("audio"),
            },
            {
                id = "graphics_engine",
                ui_name = "Graphics",
                ui_description = "OpenGL host backend, or the Metal translation layer. Applies on next launch only.",
                value_default = "gl",
                values = { {"gl","OpenGL"}, {"metal","Metal"} },
                scope = MOD_SETTING_SCOPE_RUNTIME_RESTART,
                ui_fn = engine_row("graphics"),
            },
            {
                id = "reset_engines",
                ui_name = "Reset saved engines",
                ui_description = "Removes the saved audio/graphics choices; next launch uses the defaults (Native audio, OpenGL).",
                value_default = "",
                not_setting = true,
                ui_fn = reset_row,
            },
        },
    },
}

-- This function is called to ensure the correct setting values are visible to the game via ModSettingGet(). your mod's settings don't work if you don't have a function like this defined in settings.lua.
-- This function is called:
--		- when entering the mod settings menu (init_scope will be MOD_SETTINGS_SCOPE_ONLY_SET_DEFAULT)
-- 		- before mod initialization when starting a new game (init_scope will be MOD_SETTING_SCOPE_NEW_GAME)
--		- when entering the game after a restart (init_scope will be MOD_SETTING_SCOPE_RESTART)
--		- at the end of an update when mod settings have been changed via ModSettingsSetNextValue() and the game is unpaused (init_scope will be MOD_SETTINGS_SCOPE_RUNTIME)
function ModSettingsUpdate( init_scope )
	local old_version = mod_settings_get_version( mod_id ) -- This can be used to migrate some settings between mod versions.
	mod_settings_update( mod_id, mod_settings, init_scope )
end

-- This function should return the number of visible setting UI elements.
-- Your mod's settings wont be visible in the mod settings menu if this function isn't defined correctly.
-- If your mod changes the displayed settings dynamically, you might need to implement custom logic.
-- The value will be used to determine whether or not to display various UI elements that link to mod settings.
-- At the moment it is fine to simply return 0 or 1 in a custom implementation, but we don't guarantee that will be the case in the future.
-- This function is called every frame when in the settings menu.
function ModSettingsGuiCount()
	return mod_settings_gui_count( mod_id, mod_settings )
end

-- This function is called to display the settings UI for this mod. Your mod's settings wont be visible in the mod settings menu if this function isn't defined correctly.
function ModSettingsGui( gui, in_main_menu )
	mod_settings_gui( mod_id, mod_settings, gui, in_main_menu )

	--example usage:
	--[[
	local im_id = 124662 -- NOTE: ids should not be reused like we do below
	GuiLayoutBeginLayer( gui )

	GuiLayoutBeginHorizontal( gui, 10, 50 )
    GuiImage( gui, im_id + 12312535, 0, 0, "data/particles/shine_07.xml", 1, 1, 1, 0, GUI_RECT_ANIMATION_PLAYBACK.PlayToEndAndPause )
    GuiImage( gui, im_id + 123125351, 0, 0, "data/particles/shine_04.xml", 1, 1, 1, 0, GUI_RECT_ANIMATION_PLAYBACK.PlayToEndAndPause )
    GuiLayoutEnd( gui )

	GuiBeginAutoBox( gui )

	GuiZSet( gui, 10 )
	GuiZSetForNextWidget( gui, 11 )
	GuiText( gui, 50, 50, "Gui*AutoBox*")
	GuiImage( gui, im_id, 50, 60, "data/ui_gfx/game_over_menu/game_over.png", 1, 1, 0 )
	GuiZSetForNextWidget( gui, 13 )
	GuiImage( gui, im_id, 60, 150, "data/ui_gfx/game_over_menu/game_over.png", 1, 1, 0 )

	GuiZSetForNextWidget( gui, 12 )
	GuiEndAutoBoxNinePiece( gui )

	GuiZSetForNextWidget( gui, 11 )
	GuiImageNinePiece( gui, 12368912341, 10, 10, 80, 20 )
	GuiText( gui, 15, 15, "GuiImageNinePiece")

	GuiBeginScrollContainer( gui, 1233451, 500, 100, 100, 100 )
	GuiLayoutBeginVertical( gui, 0, 0 )
	GuiText( gui, 10, 0, "GuiScrollContainer")
	GuiImage( gui, im_id, 10, 0, "data/ui_gfx/game_over_menu/game_over.png", 1, 1, 0 )
	GuiImage( gui, im_id, 10, 0, "data/ui_gfx/game_over_menu/game_over.png", 1, 1, 0 )
	GuiImage( gui, im_id, 10, 0, "data/ui_gfx/game_over_menu/game_over.png", 1, 1, 0 )
	GuiImage( gui, im_id, 10, 0, "data/ui_gfx/game_over_menu/game_over.png", 1, 1, 0 )
	GuiLayoutEnd( gui )
	GuiEndScrollContainer( gui )

	local c,rc,hov,x,y,w,h = GuiGetPreviousWidgetInfo( gui )
	print( tostring(c) .. " " .. tostring(rc) .." " .. tostring(hov) .." " .. tostring(x) .." " .. tostring(y) .." " .. tostring(w) .." ".. tostring(h) )

	GuiLayoutEndLayer( gui )
	]]--
end

-- Register with the host NOW, after ModSettingsGui exists: the host
-- verifies this chunk's canonical deployed path, captures the
-- ModSettingsGui function identity, and authorizes engine writes only
-- inside that callback's dynamic extent (any state, any caller).
if noitaforge_engines_trust then noitaforge_engines_trust() end
