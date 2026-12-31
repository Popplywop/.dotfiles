-- Snippets, hand-rolled on top of vim.snippet.
--
-- Definitions live in lua/snippets/<filetype>.lua, each returning
--   { snippets = { trigger = { desc =, body = } }, context = fn, body = fn }
-- (context and body are optional; see lua/snippets/cs.lua). Adding a file
-- there is all it takes to support another filetype.
--
-- A trigger only counts at the start of a line, so `public class` or a word
-- inside an expression never expands. Two ways to use one:
--   <Tab>   right after the full trigger
--   <C-y>   on its [snip] entry in the completion popup
-- <Tab>/<S-Tab> then move between the placeholders.

local modules = {}

local function module_for(filetype)
	if modules[filetype] == nil then
		modules[filetype] = false
		local name = "snippets." .. filetype
		-- Only a missing file is fine; a broken one should say so.
		if filetype:match("^[%w_]+$") and #vim.api.nvim_get_runtime_file("lua/snippets/" .. filetype .. ".lua", false) > 0 then
			modules[filetype] = require(name)
		end
	end
	return modules[filetype] or nil
end

-- The word before the cursor when it is the only thing before it on the line:
-- returns the word and its 0-based start column.
local function trigger_word()
	local col = vim.api.nvim_win_get_cursor(0)[2]
	local indent, word = vim.api.nvim_get_current_line():sub(1, col):match("^(%s*)([%a_][%w_]*)$")
	if word then
		return word, #indent
	end
end

local function build(module, snippet, row)
	local ctx = module.context and module.context(row) or {}
	if module.body then
		return module.body(snippet, ctx)
	end
	return type(snippet.body) == "function" and snippet.body(ctx) or snippet.body
end

-- Replace the text from start_col to the cursor with the snippet.
local function expand(module, snippet, start_col)
	local row, col = unpack(vim.api.nvim_win_get_cursor(0))
	local body = build(module, snippet, row)
	vim.api.nvim_buf_set_text(0, row - 1, start_col, row - 1, col, {})
	vim.snippet.expand(body)
end

-- Preview for the popup: the body without its placeholder syntax.
local function preview(body)
	return (body:gsub("%${%d+:([^}]*)}", "%1"):gsub("%$%d", ""):gsub("\\([\\$}])", "%1"))
end

-- Snippets matching what is typed at the cursor, as LSP completion items.
local function completion_items()
	local module = module_for(vim.bo.filetype)
	local word = trigger_word()
	local items = {}
	if not module or not word then
		return items
	end
	local row = vim.api.nvim_win_get_cursor(0)[1]
	for trigger, snippet in pairs(module.snippets) do
		if vim.startswith(trigger, word) then
			local body = build(module, snippet, row)
			items[#items + 1] = {
				label = trigger,
				detail = "[snip] " .. snippet.desc,
				documentation = preview(body),
				kind = vim.lsp.protocol.CompletionItemKind.Snippet,
				insertText = body,
				insertTextFormat = vim.lsp.protocol.InsertTextFormat.Snippet,
				-- Roslyn's sortText is a rank, "0000" being its best match: sit
				-- level with that and let lua/lsp.lua break the tie.
				sortText = "0000",
			}
		end
	end
	return items
end

-- Completion goes through a language server that lives inside Neovim. As a
-- plain 'complete' source it would race the real server: whichever LSP answer
-- arrives first replaces the popup, often before other sources have run. As an
-- LSP client its items are merged with the others, and accepting one with
-- <C-y> expands it. lua/lsp.lua enables completion for it on LspAttach.
local function server(dispatchers)
	local closing, id = false, 0
	local function close()
		if not closing then
			closing = true
			dispatchers.on_exit(0, 0)
		end
	end
	local results = {
		initialize = function()
			return { capabilities = { completionProvider = vim.empty_dict() } }
		end,
		["textDocument/completion"] = function()
			return { isIncomplete = false, items = completion_items() }
		end,
	}
	return {
		-- Reply on the next loop iteration, like a real server. Replying inside
		-- request() runs the client's handler synchronously, and completion
		-- autotrigger sends requests from InsertCharPre, where opening the popup
		-- fails with E565 (textlock) whenever this is the last server to answer.
		request = function(method, _, callback, notify_reply)
			id = id + 1
			local request_id = id
			vim.schedule(function()
				if closing then
					return
				end
				callback(nil, results[method] and results[method]() or vim.NIL)
				if notify_reply then
					notify_reply(request_id)
				end
			end)
			return true, request_id
		end,
		notify = function(method)
			if method == "exit" then
				close()
			end
			return true
		end,
		is_closing = function()
			return closing
		end,
		terminate = close,
	}
end

vim.api.nvim_create_autocmd("FileType", {
	group = vim.api.nvim_create_augroup("snippets", { clear = true }),
	callback = function(args)
		if vim.bo[args.buf].buftype == "" and module_for(args.match) then
			vim.lsp.start({ name = "snippets", cmd = server }, { bufnr = args.buf })
		end
	end,
})

-- Nothing picked in the popup, whether or not it is open.
local function nothing_selected()
	return vim.fn.pumvisible() == 0 or vim.fn.complete_info({ "selected" }).selected == -1
end

-- The mappings defer to whatever <Tab>/<S-Tab> did before (walking the popup,
-- see lua/completion.lua). They are callbacks rather than expr mappings so
-- that they run only after everything typed so far is in the buffer.
local function map(lhs, fn)
	local previous = vim.fn.maparg(lhs, "i", false, true)
	vim.keymap.set("i", lhs, function()
		if fn() then
			return
		end
		local keys = previous.callback and previous.callback() or lhs
		-- "i" puts the keys ahead of any pending typeahead.
		vim.api.nvim_feedkeys(vim.keycode(keys), "ni", false)
	end, { silent = true, desc = "snippet jump/expand, otherwise " .. lhs })
end

map("<Tab>", function()
	if not nothing_selected() then
		return false
	end
	if vim.snippet.active({ direction = 1 }) then
		vim.snippet.jump(1)
		return true
	end
	local module = module_for(vim.bo.filetype)
	local word, start_col = trigger_word()
	local snippet = module and word and module.snippets[word]
	if not snippet then
		return false
	end
	if vim.fn.pumvisible() == 1 then
		vim.fn.complete(vim.fn.col("."), {}) -- close the popup
	end
	expand(module, snippet, start_col)
	return true
end)

map("<S-Tab>", function()
	if nothing_selected() and vim.snippet.active({ direction = -1 }) then
		vim.snippet.jump(-1)
		return true
	end
	return false
end)
