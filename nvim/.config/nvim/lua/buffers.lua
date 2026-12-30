-- <leader>fb: the listed buffers in the picker (lua/picker.lua), most
-- recently used first with the alternate buffer at the top, so <CR> right
-- away flips back to it. <C-x> deletes the selected buffer (:bdelete).

local M = {}

local function items()
	local current = vim.api.nvim_get_current_buf()
	local alternate = vim.fn.bufnr("#")
	local list = {}
	for _, info in ipairs(vim.fn.getbufinfo({ buflisted = 1 })) do
		local name = info.name ~= "" and vim.fn.fnamemodify(info.name, ":~:."):gsub("\\", "/") or "[No Name]"
		local modified = info.changed == 1
		local is_current = info.bufnr == current
		local suffix = (modified and " [+]" or "") .. (is_current and "  (current)" or "")
		local prefix = ("%4d  "):format(info.bufnr)
		local hls = {}
		if modified then
			local s = #prefix + #name + 1
			table.insert(hls, { s, s + 3, "WarningMsg" })
		end
		if is_current then
			local s = #prefix + #name + (modified and 4 or 0)
			table.insert(hls, { s, s + 11, "Comment" })
		end
		table.insert(list, {
			text = name,
			prefix = prefix,
			suffix = suffix,
			hls = hls,
			buf = info.bufnr,
			lnum = info.lnum > 0 and info.lnum or nil,
			modified = modified,
			current = is_current,
			rank = info.bufnr == alternate and 0 or is_current and 2 or 1,
			lastused = info.lastused,
		})
	end
	-- Alternate first, current last (it is where you already are), the rest by
	-- last use. lastused is in seconds, so ties go to the newer buffer.
	table.sort(list, function(a, b)
		if a.rank ~= b.rank then
			return a.rank < b.rank
		end
		if a.lastused ~= b.lastused then
			return a.lastused > b.lastused
		end
		return a.buf > b.buf
	end)
	return list
end

function M.open()
	local list = items()
	if #list == 0 then
		return
	end
	local origin = vim.api.nvim_get_current_win()
	require("picker").open({
		title = "Buffers",
		items = list,
		actions = {
			["<C-x>"] = function(item, picker)
				if not item then
					return
				end
				if item.modified then
					vim.notify("buffer " .. item.buf .. " has unsaved changes", vim.log.levels.WARN)
					return
				end
				-- Deleting the buffer the picker came from: show another there first.
				if item.current then
					local other = list[1] ~= item and list[1] or nil
					if other and vim.api.nvim_win_is_valid(origin) then
						vim.api.nvim_win_set_buf(origin, other.buf)
					end
				end
				pcall(vim.cmd.bdelete, item.buf)
				list = vim.tbl_filter(function(x)
					return x.buf ~= item.buf and vim.api.nvim_buf_is_valid(x.buf) and vim.bo[x.buf].buflisted
				end, list)
				if #list == 0 then
					picker.close()
				else
					picker.set_items(list)
				end
			end,
		},
	})
end

return M
