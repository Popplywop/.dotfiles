-- Config for these lives in lsp/clangd.lua, lsp/lua_ls.lua, lsp/tsgo.lua and lsp/html.lua
-- (html is required by roslyn.nvim's Razor support), picked up
-- automatically from the `lsp/` folder on runtimepath.
-- roslyn enables itself (see lua/plugins.lua).
vim.lsp.enable({ "lua_ls", "html", "tsgo" })

-- Workaround for file watching on Windows (seen on Neovim 0.12.6). For watchers
-- given as a base folder + pattern, which is what Roslyn registers, Neovim
-- builds its match from "c:\dir/" but the watcher reports "C:/dir/...", so every
-- event is dropped. Roslyn then never hears about files created, changed or
-- deleted outside the current buffer (git, builds, other editors) and
-- completion goes stale until a restart. Normalise the base folder while the
-- watchers are being registered. _watchfiles is private, so re-check this
-- after Neovim upgrades and delete it once it is fixed upstream.
if vim.fn.has("win32") == 1 then
	local ok, watchfiles = pcall(require, "vim.lsp._watchfiles")
	if ok and watchfiles.register then
		local register = watchfiles.register
		watchfiles.register = function(...)
			local uri_to_fname = vim.uri_to_fname
			vim.uri_to_fname = function(uri)
				return vim.fs.normalize(uri_to_fname(uri))
			end
			local registered, err = pcall(register, ...)
			vim.uri_to_fname = uri_to_fname
			if not registered then
				error(err, 0)
			end
		end
	end
end

vim.diagnostic.config({
	virtual_text = true,
	severity_sort = true,
})

-- Diagnostics are pushed by the server (textDocument/publishDiagnostics) and
-- cached by vim.diagnostic, so navigating them is a local lookup -- no
-- request round-trip. These are global, not buffer-local on LspAttach:
-- vim.diagnostic is the shared sink for every producer, LSP or not.
--
-- Nvim already maps ]d/[d (any severity), ]D/[D (first/last) and <C-w>d
-- (float for the diagnostic under the cursor). Added here: the same motions
-- restricted to warnings and errors, and the two list views.
local at_least_warn = { severity = { min = vim.diagnostic.severity.WARN } }

vim.keymap.set("n", "]e", function()
	vim.diagnostic.jump(vim.tbl_extend("error", at_least_warn, { count = vim.v.count1 }))
end, { desc = "next warning/error" })

vim.keymap.set("n", "[e", function()
	vim.diagnostic.jump(vim.tbl_extend("error", at_least_warn, { count = -vim.v.count1 }))
end, { desc = "previous warning/error" })

-- Current buffer to the location list, every buffer to the quickfix list.
vim.keymap.set("n", "<leader>dd", function()
	vim.diagnostic.setloclist({ open = true })
end, { desc = "buffer diagnostics (loclist)" })

vim.keymap.set("n", "<leader>dq", function()
	vim.diagnostic.setqflist({ open = true })
end, { desc = "all diagnostics (quickfix)" })

-- Order of the completion popup. Neovim only ranks by match quality when a
-- server's list is complete; Roslyn's never is, so its items would come out in
-- the server's order whatever was typed. Best match first:
--   1. starts with what was typed, same case     2. same, ignoring case
--   3. contains it                               4. any other fuzzy match
-- and within each, the item the server preselects, fuzzy score (3 and 4 only),
-- LSP before buffer words, then the server's own order.
local function completion_key(item, prefix)
	local lsp_item = vim.tbl_get(item, "user_data", "nvim", "lsp", "completion_item")
	-- A server may send JSON null (vim.NIL, which is truthy) for filterText.
	local filter = lsp_item and lsp_item.filterText
	local text = type(filter) == "string" and filter or (lsp_item and lsp_item.label) or item.word or ""
	local tier, score = 4, 0
	if vim.startswith(text, prefix) then
		tier = 1
	elseif vim.startswith(text:lower(), prefix:lower()) then
		tier = 2
	else
		tier = text:lower():find(prefix:lower(), 1, true) and 3 or 4
		score = vim.fn.matchfuzzypos({ text }, prefix)[3][1] or 0
	end
	return {
		tier = tier,
		preselect = lsp_item and lsp_item.preselect and 0 or 1,
		score = -score,
		source = lsp_item and 0 or 1,
		sort = lsp_item and type(lsp_item.sortText) == "string" and lsp_item.sortText or text,
		text = text,
		-- A snippet goes ahead of the keyword it is named after.
		snippet = lsp_item and lsp_item.kind == vim.lsp.protocol.CompletionItemKind.Snippet and 0 or 1,
	}
end

local key_fields = { "tier", "preselect", "score", "source", "sort", "text", "snippet" }

-- Keys are kept for one prefix at a time: a sort compares each item many times.
local keys, keys_prefix = setmetatable({}, { __mode = "k" }), nil

local function compare_completions(a, b)
	local col = vim.api.nvim_win_get_cursor(0)[2]
	local prefix = vim.fn.matchstr(vim.api.nvim_get_current_line():sub(1, col), "\\k*$")
	if prefix ~= keys_prefix then
		keys, keys_prefix = setmetatable({}, { __mode = "k" }), prefix
	end
	keys[a] = keys[a] or completion_key(a, prefix)
	keys[b] = keys[b] or completion_key(b, prefix)
	local ka, kb = keys[a], keys[b]
	for _, field in ipairs(key_fields) do
		if ka[field] ~= kb[field] then
			return ka[field] < kb[field]
		end
	end
	return false
end

vim.api.nvim_create_autocmd("LspAttach", {
	group = vim.api.nvim_create_augroup("UserLspConfig", { clear = true }),
	callback = function(ev)
		local client = vim.lsp.get_client_by_id(ev.data.client_id)

		if client and client:supports_method("textDocument/completion") then
			-- autotrigger also makes Neovim ask again as you type when a list was
			-- cut short. Roslyn caps every answer at 1000 items, so without it
			-- the popup is stuck with whatever fitted after the first letter.
			vim.lsp.completion.enable(true, client.id, ev.buf, {
				autotrigger = true,
				cmp = compare_completions,
			})
		end

		if client and client:supports_method("textDocument/foldingRange") then
			local win = vim.api.nvim_get_current_win()
			vim.wo[win][0].foldmethod = "expr"
			vim.wo[win][0].foldexpr = "v:lua.vim.lsp.foldexpr()"
		end

		-- The in-process snippets server (plugin/snippets.lua) only completes;
		-- LSP keymaps on its buffers would replace their own gd/K (SQL's, say).
		if client and client.name == "snippets" then
			return
		end

		local keymap = function(mode, key, action, desc)
			vim.keymap.set(mode, key, action, { buffer = ev.buf, remap = false, desc = desc })
		end

		keymap("n", "gd", vim.lsp.buf.definition, "go to definition (LSP)")
		keymap("n", "gD", vim.lsp.buf.declaration, "go to declaration (LSP)")
		keymap("n", "gr", vim.lsp.buf.references, "go to [r]eferences (LSP)")
		keymap("n", "gi", vim.lsp.buf.implementation, "go to implementation (LSP)")
		keymap("n", "gK", vim.lsp.buf.hover, "show info (LSP)")
		keymap("n", "R", vim.lsp.buf.rename, "rename symbol (LSP)")
		keymap("n", "g=", vim.lsp.buf.format, "reformat (LSP)")
		keymap("v", "g=", function()
			local start_row = vim.api.nvim_buf_get_mark(0, "<")[1]
			local end_row = vim.api.nvim_buf_get_mark(0, ">")[1]
			vim.lsp.buf.format({
				range = { ["start"] = { start_row, 0 }, ["end"] = { end_row, 0 } },
				async = true,
			})
		end, "reformat range (LSP)")
		keymap("n", "<C-k>", vim.lsp.buf.signature_help, "signature help (LSP)")
		keymap("n", "<space>D", vim.lsp.buf.type_definition, "type definition (LSP)")
		keymap({ "n", "v" }, "<space>ca", function()
			vim.lsp.buf.code_action({ apply = true })
		end, "code action (LSP)")
	end,
})
