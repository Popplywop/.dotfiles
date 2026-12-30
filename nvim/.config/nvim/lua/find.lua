local M = {}

-- Folders and file patterns never listed. rg also skips what .gitignore
-- does, inside a git repository.
local ignore_dirs = { ".git", "node_modules", ".cache", "bin", "obj", "dist", "build" }
local ignore_files = { "*.tmp", "*.log" }

-- Files under the current directory, hidden ones (.config/...) included,
-- with / separators.
function M.files()
	local cmd = { "rg", "--files", "--hidden" }
	for _, d in ipairs(ignore_dirs) do
		vim.list_extend(cmd, { "--glob", "!**/" .. d .. "/**" })
	end
	for _, f in ipairs(ignore_files) do
		vim.list_extend(cmd, { "--glob", "!" .. f })
	end
	table.insert(cmd, ".")
	local ok, job = pcall(vim.system, cmd, { text = true })
	local r = ok and job:wait(10000)
	if not (r and (r.code == 0 or r.code == 1)) then
		vim.notify("find: rg --files failed" .. (r and r.stderr and ("\n" .. r.stderr) or ""), vim.log.levels.WARN)
		return {}
	end
	local result = {}
	for line in (r.stdout or ""):gmatch("[^\r\n]+") do
		result[#result + 1] = (line:gsub("\\", "/"):gsub("^%./", ""))
	end
	table.sort(result)
	return result
end

-- :find still matches fuzzily too.
function _G.native_find(text, _)
	return vim.fn.matchfuzzy(M.files(), text)
end
vim.opt.findfunc = "v:lua.native_find"

vim.keymap.set("n", "<leader>ff", function()
	local items = {}
	for _, f in ipairs(M.files()) do
		items[#items + 1] = { text = f, path = f }
	end
	require("picker").open({ title = "Files", items = items })
end, { desc = "find file" })

return M
