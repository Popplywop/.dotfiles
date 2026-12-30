vim.opt.grepprg = "rg --vimgrep --smart-case --hidden"
vim.opt.grepformat = "%f:%l:%c:%m"

-- Live grep in the picker (lua/picker.lua): rg runs again as you type (after
-- a short pause). Matches are shown as rg finds them, since a whole search can
-- take seconds, and rg is stopped at max_results. <C-q> sends them to the
-- quickfix list.
local max_results = 2000
local refresh_ms = 100 -- at most one list update per this long

local function parse(line)
	local path, lnum, col, text = line:match("^(.-):(%d+):(%d+):(.*)$")
	if not path then
		return nil
	end
	path = path:gsub("\\", "/"):gsub("^%./", "")
	text = vim.trim(text)
	local loc = ("%s:%s: "):format(path, lnum)
	return {
		text = loc .. text,
		match_text = text,
		path = path,
		lnum = tonumber(lnum),
		col = tonumber(col),
		hls = { { 0, #path, "Directory" }, { #path + 1, #loc - 2, "Number" } },
	}
end

local function search(query, done)
	if query == "" then
		done({}, "  type to search")
		return
	end
	local items, partial = {}, ""
	local stopped = false -- cancelled, or finished
	local last_show, pending = 0, false
	local job

	local function add(line)
		local item = #items < max_results and parse(line)
		if item then
			items[#items + 1] = item
		end
	end

	-- The picker gets a copy: items keeps growing while it is on screen.
	local show = vim.schedule_wrap(function()
		pending = false
		if not stopped then
			last_show = vim.uv.now()
			done(vim.list_slice(items), "  no matches")
		end
	end)

	local function on_stdout(_, data)
		if stopped or not data then
			return
		end
		-- A chunk can end in the middle of a line.
		local lines = vim.split(partial .. data, "\n", { plain = true })
		partial = table.remove(lines)
		for _, line in ipairs(lines) do
			add((line:gsub("\r$", "")))
		end
		if #items >= max_results then
			job:kill(9) -- on_exit shows them
		elseif #items > 0 and not pending and vim.uv.now() - last_show >= refresh_ms then
			pending = true
			show()
		end
	end

	local function on_exit(r)
		if stopped then
			return
		end
		if partial ~= "" then
			add((partial:gsub("\r$", "")))
		end
		if r.code == 2 and #items == 0 then
			-- "rg: regex parse error:" ... "error: unclosed group"
			local lines = vim.split(vim.trim((r.stderr or ""):gsub("\r", "")), "\n")
			local first, last = vim.trim(lines[1] or "rg: error"), vim.trim(lines[#lines] or "")
			done({}, "  " .. first .. (last ~= first and (" " .. last) or ""))
		else
			done(items, "  no matches")
		end
		stopped = true
	end

	local ok
	ok, job = pcall(
		vim.system,
		{ "rg", "--vimgrep", "--smart-case", "--hidden", "--glob", "!.git", "--max-columns", "300", "--", query, "." },
		{ stdout = on_stdout },
		vim.schedule_wrap(on_exit)
	)
	if not ok then
		done({}, "  could not start rg")
		return
	end
	return function()
		stopped = true
		job:kill(9)
	end
end

vim.keymap.set("n", "<leader>fg", function()
	require("picker").open({ title = "Grep", source = search })
end, { silent = true, desc = "live grep (rg)" })
