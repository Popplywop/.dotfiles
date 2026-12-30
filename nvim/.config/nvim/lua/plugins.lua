-- Deliberate exceptions to "no plugins": roslyn.nvim, oil.nvim and mini.icons.
--
-- The Roslyn language server needs client-side logic that isn't reasonable
-- to hand-roll into a static lsp/roslyn.lua: solution/project target
-- selection, the project-init handshake, source-generated file support.
-- roslyn.nvim's own plugin/roslyn.lua registers the "roslyn" LSP config and
-- calls vim.lsp.enable("roslyn") itself once loaded — nothing else to do
-- here.
--
-- oil.nvim replaces netrw as the file explorer: a directory is an ordinary
-- editable buffer, so renaming, creating and deleting files are normal text
-- edits plus `:w`. netrw is disabled in init.lua. Configured in lua/explorer.lua.
--
-- mini.icons gives oil's icon column its file and folder icons (oil looks
-- for it, or nvim-web-devicons). An icon table is data that needs keeping up
-- with new file types, so it isn't hand-rolled. Set up in lua/explorer.lua.
--
-- SQL Server (connections, queries, completion) is plugin-free: lua/sql.lua,
-- lua/sql_complete.lua, configured in lua/database.lua.
--
-- Installed with Neovim's built-in package manager (vim.pack), not a
-- plugin-manager framework.
vim.pack.add({
	"https://github.com/seblyng/roslyn.nvim",
	"https://github.com/stevearc/oil.nvim",
	"https://github.com/echasnovski/mini.icons",
})

-- Roslyn only analyzes open buffers by default. Widen to the whole solution so
-- unopened files' errors reach vim.diagnostic and <leader>dq (quickfix).
--
-- In .cshtml/.razor files Roslyn asks the client for HTML completions, which
-- roslyn.nvim forwards to the "html" server. When that yields nothing it
-- answers `{}`, which Lua encodes as the JSON array `[]`, and Roslyn fails to
-- read it as a completion list (JsonException ... RazorVSInternalCompletionList
-- in lsp.log, once per keystroke). Normalise the answer to a CompletionList.
local razor_forward = require("roslyn.razor.handlers").forward

vim.lsp.config("roslyn", {
	handlers = {
		["textDocument/completion"] = function(err, res, ctx, config)
			local result = razor_forward(err, res, ctx, config)
			if type(result) ~= "table" or result.items then
				return result
			end
			return { isIncomplete = false, items = result }
		end,
	},
	settings = {
		["csharp|background_analysis"] = {
			dotnet_analyzer_diagnostics_scope = "fullSolution",
			dotnet_compiler_diagnostics_scope = "fullSolution",
		},
	},
})
