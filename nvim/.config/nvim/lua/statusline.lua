local pms = vim.api.nvim_get_hl(0, { name = "PmenuSel", link = false })
local dir = vim.api.nvim_get_hl(0, { name = "Directory", link = false })
local vis = vim.api.nvim_get_hl(0, { name = "Visual", link = false })
vim.api.nvim_set_hl(0, "StlMode", { fg = pms.fg, bg = vis.bg })
vim.api.nvim_set_hl(0, "StlGit", { fg = dir.fg, bg = pms.bg })

local modes = {
  n = "NORMAL",
  i = "INSERT",
  v = "VISUAL",
  V = "V-LINE",
  ["\22"] = "V-BLOCK",
  c = "COMMAND",
  t = "TERMINAL",
  R = "REPLACE",
  s = "SELECT",
  S = "S-LINE",
  ["\19"] = "S-BLOCK",
}

function _G._statusline()
  local mode = modes[vim.fn.mode()] or vim.fn.mode():upper()
  local branch = vim.b.git_branch and "%#StlGit# " .. vim.b.git_branch .. " %*" or ""
  local path = vim.b.rel_path or "%f"

  local diag = ""
  local counts = vim.diagnostic.count(0) or {}
  local labels = { " ", " ", " ", " " }
  local hls = { "DiagnosticError", "DiagnosticWarn", "DiagnosticInfo", "DiagnosticHint" }
  for i = 1, 4 do
    if counts[i] and counts[i] > 0 then
      diag = diag .. "%#" .. hls[i] .. "#" .. labels[i] .. counts[i] .. "%* "
    end
  end

  local db = ""
  if vim.bo.filetype == "sql" then
    local status = require("sql").status()
    db = status ~= "" and ("%#StlGit# " .. status:gsub("%%", "%%%%") .. " %* ") or ""
  end

  return "%#StlMode# " .. mode .. " %*" .. branch .. " " .. path .. "%=" .. diag .. db .. vim.bo.filetype .. " %l:%c"
end

-- The repository root above dir and its branch, read from .git directly:
-- starting git takes 80ms or more here, and BufEnter fires on every buffer
-- switch and picker. In worktrees and submodules .git is a file naming the
-- real git folder. The branch is nil on a detached HEAD.
local function git_info(dir)
  local dotgit = vim.fs.find(".git", { path = dir, upward = true })[1]
  if not dotgit then
    return nil
  end
  local function first_line(path)
    local f = io.open(path, "r")
    local line = f and f:read("*l")
    if f then
      f:close()
    end
    return line and vim.trim(line) or ""
  end
  local root, git_dir = vim.fs.dirname(dotgit), dotgit
  if vim.fn.isdirectory(dotgit) == 0 then
    git_dir = first_line(dotgit):match("^gitdir: (.+)$")
    if not git_dir then
      return nil
    end
    if not git_dir:match("^%a:[/\\]") and not git_dir:match("^/") then
      git_dir = vim.fs.joinpath(root, git_dir)
    end
  end
  return root, first_line(vim.fs.joinpath(git_dir, "HEAD")):match("^ref: refs/heads/(.+)$")
end

vim.api.nvim_create_autocmd("BufEnter", {
  callback = function()
    local directory = vim.fn.expand("%:p:h")
    local root, branch
    if not directory:match("^%a[%w+.-]+://") then -- oil:// and the like
      root, branch = git_info(directory)
    end

    vim.b.git_branch = branch
    if root then
      vim.b.rel_path = vim.fn.expand("%:p"):sub(#root + (root:sub(-1) == "/" and 1 or 2))
    else
      vim.b.rel_path = vim.fn.expand("%:p:~")
    end
  end,
})

vim.api.nvim_create_autocmd("DiagnosticChanged", {
  callback = function()
    vim.cmd("redrawstatus!")
  end,
})

vim.o.statusline = "%!v:lua._statusline()"
