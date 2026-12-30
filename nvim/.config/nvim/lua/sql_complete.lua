-- Table, column and keyword completion for SQL Server buffers (lua/sql.lua).
--
-- When a buffer gets a connection, one background query loads that
-- database's schemas, tables, views, procedures, functions, synonyms and
-- their columns (plus the sys / INFORMATION_SCHEMA views and the server's
-- database names), cached per server and database. The omnifunc answers from
-- that cache without blocking, so 'autocomplete' can call it on every key:
--
--   FROM / JOIN / UPDATE / INTO / TABLE ...   schemas, tables, views, functions
--   EXEC ...                                  procedures
--   USE ...                                   databases
--   alias.   table.   schema.table.           that table's columns
--   schema.                                   that schema's objects
--   anywhere else                             columns of the statement's
--                                             tables, objects, keywords
--
-- Aliases come from FROM/JOIN/UPDATE/INTO clauses of the statement around
-- the cursor (between blank lines or GO). CTEs, subqueries and temp tables
-- are left to buffer-word completion. :SqlRefresh reloads the cache.

local M = {}

local SEP = "\31"

-- Cache: key "server\0database" -> { loading = true } or the loaded data.
local cache = {}

local function cache_key(conn)
	return (conn.server .. "\0" .. (conn.database or "")):lower()
end

local kinds = { U = "table", V = "view", P = "proc", FN = "func", IF = "func", TF = "func", SN = "synonym" }

local metadata_sql = [[
SET NOCOUNT ON;
SELECT 'O', s.name, o.name, RTRIM(o.type), ISNULL(c.name, ''), ISNULL(c.column_id, 0)
FROM sys.objects o
JOIN sys.schemas s ON s.schema_id = o.schema_id
LEFT JOIN sys.columns c ON c.object_id = o.object_id
WHERE o.type IN ('U', 'V', 'P', 'FN', 'IF', 'TF', 'SN')
UNION ALL
SELECT 'O', SCHEMA_NAME(v.schema_id), v.name, 'V', ISNULL(c.name, ''), ISNULL(c.column_id, 0)
FROM sys.system_views v
LEFT JOIN sys.all_columns c ON c.object_id = v.object_id
UNION ALL
SELECT 'D', name, '', '', '', 0 FROM sys.databases WHERE state = 0
ORDER BY 1, 2, 3, 6;
]]

local function build(lines)
	local data = { objects = {}, by_name = {}, by_qual = {}, schemas = {}, databases = {} }
	local current
	for _, line in ipairs(lines) do
		local f = vim.split(line, SEP, { plain = true })
		if f[1] == "O" and #f >= 5 then
			local schema, name, typ, col = f[2], f[3], f[4], f[5]
			local qual = (schema .. "." .. name):lower()
			if not (current and current.qual == qual) then
				current = data.by_qual[qual]
				if not current then
					current = { schema = schema, name = name, kind = kinds[typ] or typ, columns = {}, qual = qual }
					data.by_qual[qual] = current
					table.insert(data.objects, current)
					local lname = name:lower()
					data.by_name[lname] = data.by_name[lname] or {}
					table.insert(data.by_name[lname], current)
					data.schemas[schema:lower()] = schema
				end
			end
			if col ~= "" then
				table.insert(current.columns, col)
			end
		elseif f[1] == "D" and f[2] then
			table.insert(data.databases, f[2])
		end
	end
	return data
end

function M.load(conn, force)
	local key = cache_key(conn)
	if cache[key] and not force then
		return
	end
	cache[key] = { loading = true }
	local sql = require("sql")
	local job = sql.exec(conn, metadata_sql, { no_headers = true }, function(r)
		if r.code ~= 0 then
			cache[key] = nil
			vim.notify(
				("sql: could not load completion data for %s\n%s"):format(sql.label(conn), r.stdout .. (r.stderr or "")),
				vim.log.levels.WARN
			)
			return
		end
		cache[key] = build(sql.lines(r.stdout))
	end)
	if not job then
		cache[key] = nil
	end
end

function M.refresh()
	local conn = vim.b.sql_conn
	if conn then
		M.load(conn, true)
		vim.notify("sql: reloading completion data for " .. require("sql").label(conn))
	end
end

local keywords = vim.split(
	"SELECT FROM WHERE AND OR NOT IN IS NULL LIKE BETWEEN EXISTS JOIN INNER LEFT RIGHT FULL OUTER CROSS APPLY ON AS "
		.. "GROUP BY ORDER HAVING DISTINCT TOP PERCENT WITH TIES UNION ALL EXCEPT INTERSECT INSERT INTO VALUES UPDATE SET "
		.. "DELETE MERGE USING MATCHED THEN WHEN CASE ELSE END BEGIN COMMIT ROLLBACK TRANSACTION TRAN DECLARE EXEC EXECUTE "
		.. "PROCEDURE PROC FUNCTION RETURNS RETURN CREATE ALTER DROP TABLE VIEW INDEX TRIGGER IF WHILE BREAK CONTINUE "
		.. "PRINT RAISERROR THROW TRY CATCH GO USE OVER PARTITION ROW_NUMBER RANK DENSE_RANK COUNT SUM AVG MIN MAX "
		.. "CAST CONVERT COALESCE ISNULL NULLIF IIF GETDATE SYSDATETIME DATEADD DATEDIFF DATEPART EOMONTH FORMAT "
		.. "LEN SUBSTRING CHARINDEX REPLACE LTRIM RTRIM TRIM UPPER LOWER CONCAT STRING_AGG STRING_SPLIT NOLOCK OUTPUT "
		.. "ASC DESC OFFSET FETCH NEXT ROWS ONLY PIVOT UNPIVOT NOCOUNT TRUNCATE",
	" "
)

local table_context = { from = true, join = true, update = true, into = true, table = true, apply = true }
local proc_context = { exec = true, execute = true }
-- Words that end an alias position: `FROM t WHERE` has no alias.
local not_alias = {}
for _, w in ipairs(vim.split(
	"where on join inner left right full outer cross apply group order having union except intersect "
		.. "set select with as option for pivot unpivot when then else end go into values output",
	" "
)) do
	not_alias[w] = true
end

local function unquote(s)
	return (s:gsub('[%[%]"]', ""))
end

-- The object an identifier like dbo.orders / [dbo].[orders] / orders names.
local function resolve(data, ident)
	local parts = vim.split(unquote(ident), ".", { plain = true })
	local name = parts[#parts]:lower()
	if #parts >= 2 then
		local obj = data.by_qual[(parts[#parts - 1] .. "." .. parts[#parts]):lower()]
		if obj then
			return obj
		end
	end
	local list = data.by_name[name]
	return list and list[1]
end

-- The statement around the cursor: lines up to a blank line or GO each way.
local function statement_text()
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local count = vim.api.nvim_buf_line_count(0)
	local function stop(l)
		return l:match("^%s*$") or l:match("^%s*[Gg][Oo]%s*$")
	end
	local first, last = row, row
	while first > 1 and first > row - 300 and not stop(vim.fn.getline(first - 1)) do
		first = first - 1
	end
	while last < count and last < row + 300 and not stop(vim.fn.getline(last + 1)) do
		last = last + 1
	end
	-- Drop -- comments and string literals so they aren't read as names.
	local text = table.concat(vim.api.nvim_buf_get_lines(0, first - 1, last, false), "\n")
	return (text:gsub("%-%-[^\n]*", ""):gsub("'[^']*'", "''"))
end

-- alias (lowercase) -> object, and the list of objects the statement uses.
local function statement_objects(data)
	local tokens = {}
	for tok in statement_text():gmatch("[%w_@#$%.%[%]\"]+") do
		table.insert(tokens, tok)
	end
	local aliases, used, seen = {}, {}, {}
	for i, tok in ipairs(tokens) do
		local lt = tok:lower()
		if (table_context[lt] and lt ~= "table" and lt ~= "apply") and tokens[i + 1] then
			local obj = resolve(data, tokens[i + 1])
			if obj then
				if not seen[obj] then
					seen[obj] = true
					table.insert(used, obj)
				end
				local alias = tokens[i + 2]
				if alias and alias:lower() == "as" then
					alias = tokens[i + 3]
				end
				if alias and not not_alias[alias:lower()] then
					aliases[unquote(alias):lower()] = obj
				end
			end
		end
	end
	return aliases, used
end

local function column_items(obj, items)
	for _, col in ipairs(obj.columns) do
		table.insert(items, { word = col, kind = "col", menu = obj.name })
	end
end

local function object_items(data, items, filter)
	for _, obj in ipairs(data.objects) do
		if not filter or filter(obj) then
			table.insert(items, { word = obj.name, kind = obj.kind, menu = obj.schema })
		end
	end
end

local function keyword_items(base, items, skip)
	local lower = base ~= "" and base == base:lower()
	for _, kw in ipairs(keywords) do
		local word = lower and kw:lower() or kw
		if not skip[word] then
			table.insert(items, { word = word, kind = "kw" })
		end
	end
end

-- Snippets from lua/snippets/sql.lua. They only expand at the start of a
-- line (plugin/snippets.lua), so they're only offered there.
local function snippet_module()
	local ok, mod = pcall(require, "snippets.sql")
	return ok and mod or nil
end

-- Adds the snippets and returns their triggers as a set, so that a keyword
-- spelled the same (PROC, TABLE, ...) can be left out: the popup keeps only
-- one entry per word, and it should be the snippet.
local function snippet_items(prefix, items)
	local mod = snippet_module()
	local triggers = {}
	if not mod or not prefix:match("^%s*$") then
		return triggers
	end
	for trigger, snip in pairs(mod.snippets) do
		triggers[trigger] = true
		table.insert(items, { word = trigger, kind = "snip", menu = "[snip] " .. snip.desc, user_data = { sql_snippet = trigger } })
	end
	return triggers
end

-- Accepting a snippet entry (<C-y>) replaces the trigger with its body.
vim.api.nvim_create_autocmd("CompleteDone", {
	group = vim.api.nvim_create_augroup("sql_complete_snippets", { clear = true }),
	callback = function(ev)
		if vim.bo[ev.buf].filetype ~= "sql" or vim.v.event.reason ~= "accept" then
			return
		end
		local item = vim.v.completed_item
		local trigger = type(item.user_data) == "table" and item.user_data.sql_snippet
		local mod = trigger and snippet_module()
		local snip = mod and mod.snippets[trigger]
		if not snip then
			return
		end
		-- Where the accepted word ends, taken now: by the time the scheduled
		-- callback runs, the cursor may have moved (e.g. leaving insert mode).
		local buf = ev.buf
		local row, col = unpack(vim.api.nvim_win_get_cursor(0))
		vim.schedule(function()
			if vim.api.nvim_get_current_buf() ~= buf then
				return
			end
			local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
			local start = col - #trigger
			if start < 0 or line:sub(start + 1, col) ~= trigger then
				return
			end
			vim.api.nvim_win_set_cursor(0, { row, col })
			local ctx = mod.context and mod.context(row) or {}
			local body = type(snip.body) == "function" and snip.body(ctx) or snip.body
			vim.api.nvim_buf_set_text(0, row - 1, start, row - 1, col, {})
			vim.snippet.expand(body)
		end)
	end,
})

local function candidates(prefix, base)
	local conn = vim.b.sql_conn
	local data = conn and cache[cache_key(conn)]
	if data and data.loading then
		data = nil
	end
	local items = {}
	local snippet_words = snippet_items(prefix, items)

	-- Qualified: everything before the dot.
	local chain = prefix:match("([%w_@#$%.%[%]\"]*)%.$")
	if chain then
		if not data then
			return items
		end
		local parts = vim.split(unquote(chain), ".", { plain = true })
		local last = parts[#parts]:lower()
		local aliases = statement_objects(data)
		local obj = aliases[last]
		if not obj and #parts >= 2 then
			obj = data.by_qual[(parts[#parts - 1] .. "." .. parts[#parts]):lower()]
		end
		if obj then
			column_items(obj, items)
		elseif data.schemas[last] then
			object_items(data, items, function(o)
				return o.schema:lower() == last
			end)
		elseif data.by_name[last] then
			column_items(data.by_name[last][1], items)
		end
		return items
	end

	local kw = prefix:lower():match("([%a_]+)%s+$")
	if data and kw and table_context[kw] then
		for _, s in pairs(data.schemas) do
			table.insert(items, { word = s, kind = "schema" })
		end
		object_items(data, items, function(o)
			return o.kind ~= "proc"
		end)
	elseif data and kw and proc_context[kw] then
		object_items(data, items, function(o)
			return o.kind == "proc"
		end)
	elseif data and kw == "use" then
		for _, d in ipairs(data.databases) do
			table.insert(items, { word = d, kind = "db" })
		end
	else
		if data then
			local _, used = statement_objects(data)
			for _, obj in ipairs(used) do
				column_items(obj, items)
			end
			object_items(data, items)
		end
		keyword_items(base, items, snippet_words)
	end
	return items
end

local function complete(base)
	local col = vim.api.nvim_win_get_cursor(0)[2]
	local prefix = vim.api.nvim_get_current_line():sub(1, col)
	if base ~= "" and prefix:sub(-#base) == base then
		prefix = prefix:sub(1, -#base - 1)
	end
	local items = candidates(prefix, base)
	if base == "" then
		return vim.list_slice(items, 1, 300)
	end
	-- Everything that starts with what was typed, then the best fuzzy matches.
	local lbase = base:lower()
	local prefixed, others = {}, {}
	for _, it in ipairs(items) do
		table.insert(vim.startswith(it.word:lower(), lbase) and prefixed or others, it)
	end
	-- Shortest first; a snippet before a keyword or name of the same length
	-- (`proc` the snippet, then PROC the keyword).
	table.sort(prefixed, function(a, b)
		if #a.word ~= #b.word then
			return #a.word < #b.word
		end
		return a.kind == "snip" and b.kind ~= "snip"
	end)
	prefixed = vim.list_slice(prefixed, 1, 100)
	return vim.list_extend(prefixed, vim.fn.matchfuzzy(others, base, { key = "word", limit = 150 - #prefixed }))
end

-- 'omnifunc': v:lua.require'sql_complete'.omnifunc
function M.omnifunc(findstart, base)
	if findstart == 1 then
		local col = vim.api.nvim_win_get_cursor(0)[2]
		local before = vim.api.nvim_get_current_line():sub(1, col)
		return (before:find("[%w_@#$]*$") or (col + 1)) - 1
	end
	-- Never raise: 'autocomplete' calls this on every keystroke.
	local ok, items = pcall(complete, base)
	return ok and items or {}
end

vim.api.nvim_create_user_command("SqlRefresh", M.refresh, { desc = "reload table/column completion data" })

return M
