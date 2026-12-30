local wezterm = require("wezterm")
local module = {}

function module.apply_to_config(config)
	config.font = wezterm.font("Iosevka Nerd Font", { weight = "Bold", italic = false })
	config.font_size = 12

	-- Classic (retro) tab bar at the bottom, tmux-style
	config.enable_tab_bar = true
	config.use_fancy_tab_bar = false
	config.tab_bar_at_bottom = true
	config.show_new_tab_button_in_tab_bar = false
	config.tab_max_width = 32

	config.disable_default_key_bindings = true

	-- PowerShell 7 as the default shell
	config.default_prog = { "pwsh.exe", "-NoLogo" }

	-- Dim inactive panes so the focused split stands out
	config.inactive_pane_hsb = { saturation = 0.8, brightness = 0.6 }

	-- 'NONE' on Windows leaves the window unmovable/unresizable; RESIZE keeps
	-- the border-less look but still lets you drag the edges
	config.window_decorations = "RESIZE"
	config.adjust_window_size_when_changing_font_size = false

	config.front_end = "OpenGL"
end

return module
