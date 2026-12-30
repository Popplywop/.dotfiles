-- A centered floating picker: a prompt, the matches under it and a preview
-- of the selected one on the right (dropped when the screen is narrow).
-- Used by <leader>ff (files), <leader>fg (grep), <leader>fs (SQL files) and
-- <leader>fb (buffers).
--
--   <CR>                     open      <C-v> / <C-s>   open in a vsplit / split
--   <C-n>/<C-p>, <Down>/<Up>, <Tab>/<S-Tab>             move
--   <C-d> / <C-u>            scroll the preview
--   <C-q>                    matches to the quickfix list
--   <Esc>, <C-c>             close
--
-- The prompt has 'autocomplete', 'complete' and 'omnifunc' off, so no
-- completion popup covers the list.
--
-- M.open(opts):
--   title      prompt title
--   items      list of { text, path?, lnum?, col?, buf?, prefix?, suffix?,
--              hls? } filtered fuzzily on `text`; prefix/suffix are shown
--              around it, hls = { { start_byte, end_byte, group } } on the
--              whole line
--   source     instead of items, for live results: source(query, done)
--              starts a search and calls done(items[, message]), again
--              with a longer list as more turn up; it may return a function
--              that cancels it
--   actions    { [lhs] = function(item, picker) }, picker has set_items()
--              and close()
--   on_select  function(item), default: open its buffer, or path at lnum

local M = {}

local ns = vim.api.nvim_create_namespace("picker")
local max_shown = 1000

for name, link in pairs({
	PickerMatch = "Special",
	PickerDim = "Comment",
	PickerSelection = "PmenuSel",
	PickerPreviewLine = "Visual",
}) do
	vim.api.nvim_set_hl(0, name, { link = link, default = true })
end

local function scratch()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	return buf
end

-- Window positions; widths and heights leave room for the borders.
local function layout(with_preview)
	local cols = vim.o.columns
	local lines = vim.o.lines - vim.o.cmdheight - 1
	local W = math.min(cols - 4, math.max(60, math.floor(cols * 0.85)))
	local H = math.min(lines - 2, math.max(10, math.floor(lines * 0.75)))
	local row = math.floor((lines - H) / 2)
	local col = math.floor((cols - W) / 2)
	local preview = with_preview and W >= 100
	local lw = preview and math.floor(W * 0.45) or W
	return {
		input = { row = row, col = col, width = lw - 2, height = 1 },
		list = { row = row + 3, col = col, width = lw - 2, height = H - 5 },
		preview = preview and { row = row, col = col + lw, width = W - lw - 2, height = H - 2 } or nil,
	}
end

-- A file's first lines, or why it can't be shown.
local function read_file(path)
	local stat = vim.uv.fs_stat(path)
	if not stat then
		return { "(cannot read " .. path .. ")" }
	end
	if stat.size > 2 * 1024 * 1024 then
		return { "(too large to preview)" }
	end
	local ok, lines = pcall(vim.fn.readfile, path, "", 5000)
	return ok and lines or { "(cannot read " .. path .. ")" }
end

local function highlight(buf, ft)
	local lang = ft and ft ~= "" and vim.treesitter.language.get_lang(ft)
	if not (lang and pcall(vim.treesitter.start, buf, lang)) and ft and ft ~= "" then
		vim.bo[buf].syntax = ft
	end
end

-- The file icon for an item with a path or buffer, from mini.icons when it
-- is set up (lua/explorer.lua); cached on the item. Returns icon, highlight.
local function icon_of(item)
	if item.icon == nil then
		item.icon = false
		local icons = rawget(_G, "MiniIcons")
		if icons and (item.path or item.buf) then
			local name = item.path
			if not name and vim.api.nvim_buf_is_valid(item.buf) then
				name = vim.api.nvim_buf_get_name(item.buf)
			end
			local ok, icon, hl
			if name and name ~= "" then
				ok, icon, hl = pcall(icons.get, "file", name)
			else
				ok, icon, hl = pcall(icons.get, "default", "file")
			end
			if ok then
				item.icon, item.icon_hl = icon, hl
			end
		end
	end
	return item.icon or nil, item.icon_hl
end

local function default_open(item)
	if item.buf and vim.api.nvim_buf_is_valid(item.buf) then
		vim.cmd("normal! m'")
		vim.api.nvim_set_current_buf(item.buf)
	elseif item.path then
		vim.cmd.edit(vim.fn.fnameescape(item.path))
	else
		return
	end
	if item.lnum then
		local last = vim.api.nvim_buf_line_count(0)
		pcall(vim.api.nvim_win_set_cursor, 0, { math.min(item.lnum, last), math.max((item.col or 1) - 1, 0) })
		vim.cmd("normal! zz")
	end
end

function M.open(opts)
	local origin = vim.api.nvim_get_current_win()
	local L = layout(opts.preview ~= false)
	local state = {
		all = opts.items or {},
		shown = {},
		positions = {},
		selected = 1,
		closed = false,
		previews = {}, -- key -> scratch buffer
		message = nil,
	}

	local input_buf, list_buf = scratch(), scratch()
	vim.bo[input_buf].autocomplete = false
	vim.bo[input_buf].complete = ""
	vim.bo[input_buf].omnifunc = ""
	vim.bo[input_buf].completefunc = ""

	local function float(buf, cfg, enter, extra)
		local config = vim.tbl_extend("force", { relative = "editor", style = "minimal", border = "rounded" }, cfg, extra or {})
		return vim.api.nvim_open_win(buf, enter, config)
	end
	local input_win = float(input_buf, L.input, true, { title = " " .. opts.title .. " ", title_pos = "center" })
	local list_win = float(list_buf, L.list, false, { focusable = false })
	vim.wo[list_win].cursorline = true
	vim.wo[list_win].winhighlight = "CursorLine:PickerSelection"
	local preview_win
	if L.preview then
		preview_win = float(scratch(), L.preview, false, { focusable = false, title = " Preview ", title_pos = "center" })
	end

	-- Preview --------------------------------------------------------------

	local function preview_buffer(item)
		local key = item.buf and ("buf:" .. item.buf) or item.path
		if not key then
			return nil
		end
		if state.previews[key] and vim.api.nvim_buf_is_valid(state.previews[key]) then
			return state.previews[key]
		end
		local buf = scratch()
		local lines, ft
		if item.buf and vim.api.nvim_buf_is_valid(item.buf) then
			if vim.api.nvim_buf_is_loaded(item.buf) then
				lines = vim.api.nvim_buf_get_lines(item.buf, 0, -1, false)
				ft = vim.bo[item.buf].filetype
			else
				local name = vim.api.nvim_buf_get_name(item.buf)
				lines = name ~= "" and read_file(name) or { "" }
				ft = vim.filetype.match({ filename = name })
			end
		else
			lines = read_file(item.path)
			ft = vim.filetype.match({ filename = item.path })
		end
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		highlight(buf, ft)
		state.previews[key] = buf
		return buf
	end

	local function update_preview()
		if not (preview_win and vim.api.nvim_win_is_valid(preview_win)) then
			return
		end
		local item = state.shown[state.selected]
		if item and item == state.previewed then
			return -- more live results came in; keep the preview's scroll
		end
		state.previewed = item
		local buf = item and preview_buffer(item)
		if not buf then
			buf = scratch()
			state.previews["empty:" .. buf] = buf
		end
		vim.api.nvim_win_set_buf(preview_win, buf)
		local wo = vim.wo[preview_win]
		wo.number = true
		wo.wrap = false
		wo.cursorline = item ~= nil and item.lnum ~= nil
		wo.winhighlight = "CursorLine:PickerPreviewLine"
		local title = item and (item.path and vim.fn.fnamemodify(item.path, ":~:."):gsub("\\", "/") or item.text) or "Preview"
		vim.api.nvim_win_set_config(preview_win, { title = " " .. title .. " ", title_pos = "center" })
		local lnum = item and item.lnum or 1
		lnum = math.max(1, math.min(lnum, vim.api.nvim_buf_line_count(buf)))
		vim.api.nvim_win_set_cursor(preview_win, { lnum, math.max(((item and item.col) or 1) - 1, 0) })
		vim.api.nvim_win_call(preview_win, function()
			vim.cmd("normal! zz")
		end)
	end

	-- List -----------------------------------------------------------------

	local function render()
		local lines, leads = {}, {}
		local count = math.min(#state.shown, max_shown)
		for i = 1, count do
			local it = state.shown[i]
			local icon = icon_of(it)
			leads[i] = icon and (icon .. " ") or ""
			lines[i] = (it.prefix or "") .. leads[i] .. it.text .. (it.suffix or "")
		end
		if count == 0 then
			lines = { state.message or "  no matches" }
		end
		vim.bo[list_buf].modifiable = true
		vim.api.nvim_buf_set_lines(list_buf, 0, -1, false, lines)
		vim.bo[list_buf].modifiable = false
		vim.api.nvim_buf_clear_namespace(list_buf, ns, 0, -1)
		local function hl(row, s, e, group)
			pcall(vim.api.nvim_buf_set_extmark, list_buf, ns, row, s, { end_col = e, hl_group = group })
		end
		if count == 0 then
			hl(0, 0, #lines[1], "PickerDim")
		end
		for i = 1, count do
			local it = state.shown[i]
			-- The icon goes between the prefix and the text; item highlights
			-- past the prefix move right by its width.
			local pre, lead = #(it.prefix or ""), #leads[i]
			if pre > 0 then
				hl(i - 1, 0, pre, "PickerDim")
			end
			if lead > 0 and it.icon_hl then
				hl(i - 1, pre, pre + lead - 1, it.icon_hl)
			end
			for _, h in ipairs(it.hls or {}) do
				local shift = h[1] >= pre and lead or 0
				hl(i - 1, h[1] + shift, h[2] + shift, h[3])
			end
			local off = pre + lead
			for _, p in ipairs(state.positions[i] or {}) do
				local s = vim.fn.byteidx(it.text, p)
				local e = vim.fn.byteidx(it.text, p + 1)
				if s >= 0 then
					hl(i - 1, off + s, off + (e >= 0 and e or s + 1), "PickerMatch")
				end
			end
		end
		local total = opts.source and #state.shown or #state.all
		vim.api.nvim_win_set_config(list_win, {
			title = (" %d / %d "):format(#state.shown, total),
			title_pos = "right",
		})
		state.selected = math.max(1, math.min(state.selected, math.max(count, 1)))
		vim.api.nvim_win_set_cursor(list_win, { state.selected, 0 })
		update_preview()
	end

	local function query()
		return vim.api.nvim_buf_get_lines(input_buf, 0, 1, false)[1] or ""
	end

	-- Static lists: fuzzy match on the texts, mapping matches back to items.
	local function filter_static(q)
		if q:match("^%s*$") then
			state.shown, state.positions = state.all, {}
			return
		end
		local texts, by_text = {}, {}
		for _, it in ipairs(state.all) do
			table.insert(texts, it.text)
			by_text[it.text] = by_text[it.text] or {}
			table.insert(by_text[it.text], it)
		end
		local r = vim.fn.matchfuzzypos(texts, q, { limit = max_shown })
		local shown, used = {}, {}
		for i, text in ipairs(r[1]) do
			used[text] = (used[text] or 0) + 1
			shown[i] = by_text[text][used[text]]
		end
		state.shown, state.positions = shown, r[2]
	end

	local timer = vim.uv.new_timer()
	local function filter()
		if state.closed then
			return
		end
		state.selected = 1
		if not opts.source then
			filter_static(query())
			render()
			return
		end
		-- Live: wait for a pause in typing, then search; a newer search
		-- cancels the one before.
		timer:stop()
		timer:start(
			120,
			0,
			vim.schedule_wrap(function()
				if state.closed then
					return
				end
				if state.cancel then
					state.cancel()
				end
				local q = query()
				state.cancel = opts.source(q, function(items, message)
					if state.closed or q ~= query() then
						return
					end
					state.shown, state.positions, state.message = items, {}, message
					render()
				end)
			end)
		)
	end

	-- Keys -----------------------------------------------------------------

	local function close()
		if state.closed then
			return
		end
		state.closed = true
		timer:stop()
		timer:close()
		if state.cancel then
			state.cancel()
		end
		vim.cmd.stopinsert()
		for _, w in ipairs({ input_win, list_win, preview_win }) do
			if w and vim.api.nvim_win_is_valid(w) then
				vim.api.nvim_win_close(w, true)
			end
		end
		for _, b in pairs(state.previews) do
			if vim.api.nvim_buf_is_valid(b) then
				vim.api.nvim_buf_delete(b, { force = true })
			end
		end
		if vim.api.nvim_win_is_valid(origin) then
			vim.api.nvim_set_current_win(origin)
		end
	end

	local function select(cmd)
		local item = state.shown[state.selected]
		close()
		if not item then
			return
		end
		if cmd then
			vim.cmd(cmd)
		end
		;(opts.on_select or default_open)(item)
	end

	local function move(delta)
		local count = math.min(#state.shown, max_shown)
		if count > 0 then
			state.selected = (state.selected - 1 + delta) % count + 1
			vim.api.nvim_win_set_cursor(list_win, { state.selected, 0 })
			update_preview()
		end
	end

	local function scroll(keys)
		if preview_win and vim.api.nvim_win_is_valid(preview_win) then
			vim.api.nvim_win_call(preview_win, function()
				vim.cmd("normal! " .. vim.keycode(keys))
			end)
		end
	end

	local function to_quickfix()
		local list = {}
		for _, it in ipairs(state.shown) do
			if it.path or it.buf then
				table.insert(list, {
					filename = it.path,
					bufnr = it.buf,
					lnum = it.lnum or 1,
					col = it.col or 1,
					text = it.match_text or it.text,
				})
			end
		end
		close()
		vim.fn.setqflist({}, " ", { title = opts.title, items = list })
		vim.cmd("copen")
	end

	local picker = {
		close = close,
		set_items = function(items)
			local keep = state.selected
			state.all = items
			filter()
			state.selected = keep
			render()
		end,
	}

	local function map(lhs, fn)
		vim.keymap.set({ "i", "n" }, lhs, fn, { buffer = input_buf, nowait = true })
	end
	map("<CR>", function()
		select()
	end)
	map("<C-v>", function()
		select("vsplit")
	end)
	map("<C-s>", function()
		select("split")
	end)
	for _, k in ipairs({ "<C-n>", "<Down>", "<Tab>" }) do
		map(k, function()
			move(1)
		end)
	end
	for _, k in ipairs({ "<C-p>", "<Up>", "<S-Tab>" }) do
		map(k, function()
			move(-1)
		end)
	end
	map("<C-d>", function()
		scroll("<C-d>")
	end)
	map("<C-u>", function()
		scroll("<C-u>")
	end)
	map("<C-q>", to_quickfix)
	for lhs, fn in pairs(opts.actions or {}) do
		map(lhs, function()
			fn(state.shown[state.selected], picker)
		end)
	end
	map("<Esc>", close)
	map("<C-c>", close)
	-- Brackets and quotes as typed: no auto-pairs (plugin/autoclose.lua) in a
	-- search pattern.
	for _, k in ipairs({ "(", ")", "[", "]", "{", "}", '"', "'", "`" }) do
		vim.keymap.set("i", k, k, { buffer = input_buf })
	end
	vim.keymap.set("n", "q", close, { buffer = input_buf, nowait = true })

	vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, { buffer = input_buf, callback = filter })
	vim.api.nvim_create_autocmd("WinLeave", { buffer = input_buf, once = true, callback = close })

	if opts.source then
		state.message = "  type to search"
		render()
	else
		filter_static("")
		state.selected = opts.selected or 1
		render()
	end
	vim.cmd.startinsert()
	return picker
end

return M
