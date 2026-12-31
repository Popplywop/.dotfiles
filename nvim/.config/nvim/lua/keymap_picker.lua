-- Floating keymap picker: every normal-mode mapping that has a description,
-- buffer-local ones (e.g. LSP maps from LspAttach) included, filtered fuzzily
-- by key and description. Selecting one runs it, as if you had typed it.
--
--   <CR>                run the selected mapping
--   <C-n>/<C-p>, <Down>/<Up>, <Tab>/<S-Tab>
--                       move the selection
--   <Esc>, <C-c>        close
--
-- The mapping is run from its rhs or callback rather than by feeding its lhs,
-- so a map that is also a prefix of others (<leader>w vs <leader>ww) runs at
-- once instead of waiting 'timeoutlen'. Counts and registers are not passed on.

local M = {}

local ns = vim.api.nvim_create_namespace("keymap_picker")

local function pretty(lhs)
	local keys = vim.fn.keytrans(vim.api.nvim_replace_termcodes(lhs, true, true, true))
	local leader = vim.fn.keytrans(vim.g.mapleader or "\\")
	if keys:sub(1, #leader) == leader then
		keys = "<leader>" .. keys:sub(#leader + 1)
	end
	return keys
end

local function entries(buf)
	local list, seen = {}, {}
	-- Buffer-local maps first: they shadow global maps with the same lhs.
	for _, src in ipairs({ vim.api.nvim_buf_get_keymap(buf, "n"), vim.api.nvim_get_keymap("n") }) do
		for _, m in ipairs(src) do
			if m.desc and m.desc ~= "" and not seen[m.lhs] and not m.lhs:find("<Plug>", 1, true) then
				seen[m.lhs] = true
				local keys = pretty(m.lhs)
				list[#list + 1] = { map = m, keys = keys, text = keys .. " " .. m.desc, buffer = m.buffer ~= 0 }
			end
		end
	end
	table.sort(list, function(a, b)
		return a.keys < b.keys
	end)
	return list
end

local function feed(keys, noremap)
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, true, true), noremap and "n" or "m", false)
end

-- Runs after the picker has closed and insert mode has ended (see open()).
local pending
function M._run()
	local m = pending
	pending = nil
	if not m then
		return
	end
	local noremap = m.noremap == 1
	if m.callback then
		local result = m.callback()
		if m.expr == 1 and type(result) == "string" then
			feed(result, noremap)
		end
	elseif m.expr == 1 then
		feed(vim.api.nvim_eval(m.rhs), noremap)
	elseif m.rhs and m.rhs ~= "" then
		feed(m.rhs, noremap)
	end
end

function M.open()
	local origin = vim.api.nvim_get_current_win()
	local all = entries(vim.api.nvim_get_current_buf())
	if #all == 0 then
		return
	end
	local shown, selected = all, 1

	local keys_width = 0
	for _, e in ipairs(all) do
		keys_width = math.max(keys_width, vim.fn.strdisplaywidth(e.keys))
	end
	local width = 50
	for _, e in ipairs(all) do
		width = math.max(width, keys_width + #e.map.desc + 14)
	end
	width = math.min(width, vim.o.columns - 6)
	local height = math.min(#all, math.max(vim.o.lines - 10, 3))
	local row = math.max(math.floor((vim.o.lines - height - 4) / 2) - 1, 0)
	local col = math.floor((vim.o.columns - width) / 2)

	local list_buf = vim.api.nvim_create_buf(false, true)
	local input_buf = vim.api.nvim_create_buf(false, true)
	for _, b in ipairs({ list_buf, input_buf }) do
		vim.bo[b].bufhidden = "wipe"
		vim.bo[b].swapfile = false
	end
	vim.bo[input_buf].autocomplete = false
	vim.bo[input_buf].complete = ""
	vim.bo[input_buf].omnifunc = ""
	vim.bo[input_buf].completefunc = ""

	local input_win = vim.api.nvim_open_win(input_buf, true, {
		relative = "editor",
		row = row,
		col = col,
		width = width,
		height = 1,
		style = "minimal",
		border = "rounded",
		title = " Keymaps ",
		title_pos = "center",
	})
	local list_win = vim.api.nvim_open_win(list_buf, false, {
		relative = "editor",
		row = row + 3,
		col = col,
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		focusable = false,
	})
	vim.wo[list_win].cursorline = true
	vim.wo[list_win].winhighlight = "CursorLine:PmenuSel"

	local function render()
		local lines = {}
		for i, e in ipairs(shown) do
			local pad = string.rep(" ", keys_width - vim.fn.strdisplaywidth(e.keys))
			lines[i] = string.format("  %s%s  %s%s", e.keys, pad, e.map.desc, e.buffer and "  (buffer)" or "")
		end
		if #lines == 0 then
			lines = { "  no matching keymaps" }
		end
		vim.bo[list_buf].modifiable = true
		vim.api.nvim_buf_set_lines(list_buf, 0, -1, false, lines)
		vim.bo[list_buf].modifiable = false
		vim.api.nvim_buf_clear_namespace(list_buf, ns, 0, -1)
		for i, e in ipairs(shown) do
			vim.api.nvim_buf_set_extmark(list_buf, ns, i - 1, 2, { end_col = 2 + #e.keys, hl_group = "Special" })
			if e.buffer then
				vim.api.nvim_buf_set_extmark(list_buf, ns, i - 1, #lines[i] - 10, { end_col = #lines[i], hl_group = "Comment" })
			end
		end
		if #shown == 0 then
			vim.api.nvim_buf_set_extmark(list_buf, ns, 0, 0, { end_col = #lines[1], hl_group = "Comment" })
		end
		selected = math.max(1, math.min(selected, #shown))
		vim.api.nvim_win_set_cursor(list_win, { selected, 0 })
	end

	local closed = false
	local function close()
		if closed then
			return
		end
		closed = true
		vim.cmd.stopinsert()
		for _, w in ipairs({ input_win, list_win }) do
			if vim.api.nvim_win_is_valid(w) then
				vim.api.nvim_win_close(w, true)
			end
		end
		if vim.api.nvim_win_is_valid(origin) then
			vim.api.nvim_set_current_win(origin)
		end
	end

	local last_query = ""
	local function filter()
		local query = vim.api.nvim_buf_get_lines(input_buf, 0, 1, false)[1] or ""
		last_query = query
		if query:match("^%s*$") then
			shown = all
		else
			shown = vim.fn.matchfuzzy(all, query, { key = "text" })
		end
		selected = 1
		render()
	end

	local function move(delta)
		if #shown > 0 then
			selected = (selected - 1 + delta) % #shown + 1
			vim.api.nvim_win_set_cursor(list_win, { selected, 0 })
		end
	end

	local function run()
		-- TextChangedI may not have fired yet if <CR> came in the same burst of
		-- typing as the query; refilter so the selection matches what is shown.
		local query = vim.api.nvim_buf_get_lines(input_buf, 0, 1, false)[1] or ""
		if query ~= last_query then
			filter()
		end
		local e = shown[selected]
		close()
		if e then
			-- stopinsert only takes effect once this mapping returns, so queue
			-- the mapping behind it rather than running it here in insert mode.
			pending = e.map
			feed("<Cmd>lua require('keymap_picker')._run()<CR>", true)
		end
	end

	local function map(lhs, fn)
		vim.keymap.set({ "i", "n" }, lhs, fn, { buffer = input_buf, nowait = true })
	end
	map("<CR>", run)
	map("<C-n>", function() move(1) end)
	map("<Down>", function() move(1) end)
	map("<Tab>", function() move(1) end)
	map("<C-p>", function() move(-1) end)
	map("<Up>", function() move(-1) end)
	map("<S-Tab>", function() move(-1) end)
	map("<C-c>", close)
	map("<Esc>", close)
	vim.keymap.set("n", "q", close, { buffer = input_buf, nowait = true })

	vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, { buffer = input_buf, callback = filter })
	vim.api.nvim_create_autocmd("WinLeave", { buffer = input_buf, once = true, callback = close })

	render()
	vim.cmd.startinsert()
end

return M
