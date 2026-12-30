local module = {}
local gruber_darker_palette = {
  fg = "#e4e4ef",
  fgplus1 = "#f4f4ff",
  fgplus2 = "#f5f5f5",
  white = "#ffffff",
  black = "#000000",
  bgminus1 = "#101010",
  bg = "#181818",
  bgplus1 = "#282828",
  bgplus2 = "#453d41",
  bgplus3 = "#484848",
  bgplus4 = "#52494e",
  redminus1 = "#c73c3f",
  red = "#f43841",
  redplus1 = "#ff4f58",
  green = "#73c936",
  yellow = "#ffdd33",
  brown = "#cc8c3c",
  quartz = "#95a99f",
  niagaraminus1 = "#5f627f",
  niagara = "#96a6c8",
  wisteria = "#9e95c7"
}

-- Gruber Darker isn't one of WezTerm's built-in schemes, so it's defined
-- here (from iTerm2-Color-Schemes) instead of relying on a local checkout.
local gruber_darker_scheme = {
  foreground = "#e4e4ef",
  background = "#181818",
  cursor_bg = "#ffdd33",
  cursor_border = "#ffdd33",
  cursor_fg = "#a6a6a6",
  selection_bg = "#ffffff",
  selection_fg = "#52494e",
  ansi = { "#181818", "#f43841", "#73c936", "#ffdd33", "#96a6c8", "#9e95c7", "#95a99f", "#e4e4ef" },
  brights = { "#52494e", "#ff4f58", "#73c936", "#ffdd33", "#96a6c8", "#afafd7", "#95a99f", "#f5f5f5" },
}

function module.apply_to_config(config)
  config.color_schemes = { ['Gruber Darker'] = gruber_darker_scheme }
  config.color_scheme = 'Gruber Darker'
  config.colors = {
    tab_bar = {
      background = gruber_darker_palette.bg,
      active_tab = {
        bg_color = gruber_darker_palette.bg,
        fg_color = gruber_darker_palette.yellow,
      },
      inactive_tab = {
        bg_color = gruber_darker_palette.bg,
        fg_color = gruber_darker_palette.wisteria,
      },
      inactive_tab_hover = {
        bg_color = gruber_darker_palette.bgplus1,
        fg_color = gruber_darker_palette.fg,
      },
      new_tab = {
        bg_color = gruber_darker_palette.bg,
        fg_color = gruber_darker_palette.yellow,
      },
      new_tab_hover = {
        bg_color = gruber_darker_palette.bgplus1,
        fg_color = gruber_darker_palette.fg,
      }
    }
  }
end

return module
