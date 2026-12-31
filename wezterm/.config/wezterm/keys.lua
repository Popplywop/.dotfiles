local wezterm = require 'wezterm'
local act = wezterm.action
local utils = require 'utils'

local module = {}

function module.apply_to_config(config)
  -- Leader acts as the tmux prefix
  config.leader = { key = 'b', mods = 'CTRL', timeout_milliseconds = 1000 }

  config.keys = {
    -- ── General ────────────────────────────────────────────────────────────
    {
      key = 's',
      mods = 'CTRL|SHIFT',
      action = wezterm.action_callback(function(window, pane)
        window:perform_action(utils.project_switcher(), pane)
      end),
    },
    { key = 'v',      mods = 'CTRL|SHIFT', action = act.PasteFrom 'Clipboard' },
    { key = 'Insert', mods = 'SHIFT',      action = act.PasteFrom 'Clipboard' },
    { key = 'r',      mods = 'LEADER',     action = act.ReloadConfiguration },
    -- Press the leader twice to send a literal Ctrl+B to the shell
    { key = 'b',      mods = 'LEADER|CTRL', action = act.SendKey { key = 'b', mods = 'CTRL' } },

    -- ── Copy mode (tmux: M-[ / prefix v) ───────────────────────────────────
    { key = '[', mods = 'ALT',    action = act.ActivateCopyMode },
    { key = 'v', mods = 'LEADER', action = act.PasteFrom 'Clipboard' },

    -- ── Panes ──────────────────────────────────────────────────────────────
    -- tmux `split-window -v` (top/bottom) is WezTerm's SplitVertical
    { key = '-',  mods = 'LEADER', action = act.SplitVertical { domain = 'CurrentPaneDomain' } },
    { key = '\\', mods = 'LEADER', action = act.SplitHorizontal { domain = 'CurrentPaneDomain' } },
    { key = 'h',  mods = 'LEADER', action = act.ActivatePaneDirection 'Left' },
    { key = 'j',  mods = 'LEADER', action = act.ActivatePaneDirection 'Down' },
    { key = 'k',  mods = 'LEADER', action = act.ActivatePaneDirection 'Up' },
    { key = 'l',  mods = 'LEADER', action = act.ActivatePaneDirection 'Right' },
    { key = 'x',  mods = 'LEADER', action = act.CloseCurrentPane { confirm = true } },
    { key = 'z',  mods = 'LEADER', action = act.TogglePaneZoomState },

    -- ── Tabs (tmux windows) ────────────────────────────────────────────────
    { key = 'c',   mods = 'LEADER', action = act.SpawnTab 'CurrentPaneDomain' },
    { key = 'n',   mods = 'LEADER', action = act.ActivateTabRelative(1) },
    { key = 'p',   mods = 'LEADER', action = act.ActivateTabRelative(-1) },
    { key = 'Tab', mods = 'LEADER', action = act.ActivateLastTab },
    { key = 'w',   mods = 'LEADER', action = act.ShowTabNavigator },
    { key = 'X',   mods = 'LEADER|SHIFT', action = act.CloseCurrentTab { confirm = true } },
    {
      key = ',',
      mods = 'LEADER',
      action = act.PromptInputLine {
        description = 'Rename tab',
        action = wezterm.action_callback(function(window, pane, line)
          if line and #line > 0 then
            window:active_tab():set_title(line)
          end
        end),
      },
    },

    -- ── Workspaces (tmux sessions) / SSH ───────────────────────────────────
    { key = 's', mods = 'LEADER', action = act.ShowLauncherArgs { flags = 'FUZZY|WORKSPACES' } },
    -- Hosts from ~/.ssh/config show up here as SSH domains
    { key = 'S', mods = 'LEADER|SHIFT', action = act.ShowLauncherArgs { flags = 'FUZZY|DOMAINS' } },
    -- Leaves the mux server running; the next WezTerm window reattaches
    { key = 'd', mods = 'LEADER', action = act.DetachDomain 'CurrentPaneDomain' },
  }

  -- prefix 1-9 jumps to that tab
  for i = 1, 9 do
    table.insert(config.keys, {
      key = tostring(i),
      mods = 'LEADER',
      action = act.ActivateTab(i - 1),
    })
  end

  -- Copy mode is vi-style by default (v to select, y to yank). Add tmux's
  -- Enter = copy-and-exit on top of the defaults.
  if wezterm.gui then
    local copy_mode = {}
    for _, binding in ipairs(wezterm.gui.default_key_tables().copy_mode) do
      if not (binding.key == 'Enter' and binding.mods == 'NONE') then
        table.insert(copy_mode, binding)
      end
    end
    table.insert(copy_mode, {
      key = 'Enter',
      mods = 'NONE',
      action = act.Multiple {
        { CopyTo = 'ClipboardAndPrimarySelection' },
        { CopyMode = 'Close' },
      },
    })
    config.key_tables = { copy_mode = copy_mode }
  end
end

return module
