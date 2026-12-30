local wezterm = require 'wezterm'
local module = {}

-- Normalise Windows paths to forward slashes so matching/labels are consistent
local function normalize(path)
  return (path:gsub("\\", "/"):gsub("/+$", ""))
end

-- Escape Lua pattern magic chars (home dirs like C:/Users/first.last contain '.')
local function escape_pattern(s)
  return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

function module.project_switcher()
  local home = normalize(wezterm.home_dir)

  local search_paths = {
    home,
    home .. "/dev",
    home .. "/source/repos",
    home .. "/.dotfiles",
  }

  -- Always listed, git repo or not (skipped if the folder doesn't exist)
  local pinned_paths = {
    home .. "/.dotfiles",
  }

  return wezterm.action.InputSelector {
    title = "Select Project",
    fuzzy = true,
    choices = (function()
      local choices = {}
      local seen_projects = {}

      local function add_project(project_path)
        if not seen_projects[project_path:lower()] then
          seen_projects[project_path:lower()] = true

          local label = project_path:gsub("^" .. escape_pattern(home), "~")

          table.insert(choices, {
            label = label,
            id = project_path,
          })
        end
      end

      -- Takes a ".../.git" path from fd/glob and adds its parent folder
      local function add(match)
        local project_path = normalize(match):match("(.+)/%.git$")
        if project_path then
          add_project(project_path)
        end
      end

      for _, path in ipairs(pinned_paths) do
        local ok, matches = pcall(wezterm.glob, path)
        if ok and #matches > 0 then
          add_project(normalize(path))
        end
      end

      for _, path in ipairs(search_paths) do
        local ok, success, stdout = pcall(wezterm.run_child_process, {
          "fd", "-a", "-t", "d", "-d", "3", "-H", "-g", ".git", path,
        })

        if ok and success then
          for line in stdout:gmatch("[^\r\n]+") do
            add(line)
          end
        else
          -- fd not on WezTerm's PATH: same search via the built-in glob
          for _, pattern in ipairs({ "/.git", "/*/.git", "/*/*/.git" }) do
            local glob_ok, matches = pcall(wezterm.glob, path .. pattern)
            if glob_ok then
              for _, match in ipairs(matches) do
                add(match)
              end
            end
          end
        end
      end

      -- Sort choices alphabetically
      table.sort(choices, function(a, b)
        return a.label < b.label
      end)

      return choices
    end)(),

    action = wezterm.action_callback(function(window, pane, id, label)
      if id then
        -- Extract project name from the path
        local project_name = id:match("([^/]+)$")

        -- Spawn a new tab with the selected directory
        local spawn_opts = { cwd = id }

        window:perform_action(
          wezterm.action.SpawnCommandInNewTab(spawn_opts),
          pane
        )

        -- Set the tab title to the project name after a brief delay
        if project_name then
          wezterm.time.call_after(0.1, function()
            local active_tab = window:active_tab()
            if active_tab then
              active_tab:set_title(project_name)
            end
          end)
        end
      end
    end),
  }
end

return module
