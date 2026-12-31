local wezterm = require 'wezterm'
local module = {}

function module.apply_to_config(config)
  config.font = wezterm.font('Iosevka Nerd Font', { weight = 'Bold', italic = false })
  config.font_size = 13

  -- Classic (retro) tab bar at the bottom, tmux-style
  config.enable_tab_bar = true
  config.use_fancy_tab_bar = false
  config.tab_bar_at_bottom = true
  config.show_new_tab_button_in_tab_bar = false
  config.tab_max_width = 32

  -- Dim inactive panes so the focused split stands out
  config.inactive_pane_hsb = { saturation = 0.8, brightness = 0.6 }

  config.disable_default_key_bindings = true

  -- Tabs and panes live in a mux server, so they survive closing the window
  config.unix_domains = {
    {
      name = 'unix',
    },
  }
  config.default_gui_startup_args = { 'connect', 'unix' }

  config.window_decorations = 'NONE'
  config.adjust_window_size_when_changing_font_size = false

  config.front_end = 'OpenGL'
  config.enable_wayland = true
end

return module
