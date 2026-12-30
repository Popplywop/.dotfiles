-- SQL Server from Neovim, without plugins: pick a connection for a buffer,
-- run queries through sqlcmd, read results in a floating window.
--
-- Connections come from a machine-local lua/db_local.lua in the live config
-- directory (%LOCALAPPDATA%\nvim\lua, kept out of the dotfiles), as URLs:
--   vim.g.dbs = {
--     { name = "dev", url = "sqlserver://DEVSQL01/AppDb" },     -- Windows auth
--     { name = "app", url = "sqlserver://appuser@SQL02/AppDb" }, -- SQL login
--   }
-- A file gets the connection last picked for it when it opens; one never
-- picked for asks when it first runs something. Passwords are never saved;
-- a SQL login asks once per session, when it first runs something.
--
-- Queries run in a new sqlcmd process each time (like SSMS's "new query"
-- per execution): temp tables, SET options and open transactions do not
-- carry over between runs. Results are aligned into tables, but values are
-- shown as sqlcmd returns them (long text, JSON and XML are not reformatted),
-- at most max_rows rows per result set.

local M = {}

M.max_rows = 1000

local SEP = "\31" -- unit separator: never in ordinary data, so `|` etc. are safe
local ns = vim.api.nvim_create_namespace("sql_results")
local remembered_path = vim.fs.joinpath(vim.fn.stdpath("data"), "sql_file_connections.json")

-- Passwords entered this session, keyed by "server\0user".
local passwords = {}
-- The results window: one buffer, reused.
local results = { buf = nil, win = nil, title = nil }
-- Running queries, keyed by buffer number.
local jobs = {}

for name, link in pairs({
	SqlResultHeader = "Title",
	SqlResultBorder = "FloatBorder",
	SqlResultNull = "Comment",
	SqlResultInfo = "Comment",
	SqlResultError = "DiagnosticError",
}) do
	vim.api.nvim_set_hl(0, name, { link = link, default = true })
end

---------------------------------------------------------------------------
-- Connections
---------------------------------------------------------------------------

local function key_of(conn)
	return (conn.server .. "\0" .. (conn.user or "")):lower()
end

function M.label(conn)
	return ("%s/%s"):format(conn.server, conn.database or "default")
end

local function url_decode(s)
	return (s:gsub("%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end))
end

-- sqlserver://[user[:password]@]server[:port][/database]
local function parse_url(name, url)
	local rest = url:match("^sqlserver://(.+)$")
	if not rest then
		return nil
	end
	local auth, hostpart = rest:match("^(.-)@(.+)$")
	hostpart = hostpart or rest
	local host, db = hostpart:match("^([^/?]+)/?([^?]*)")
	if not host then
		return nil
	end
	local server = host:gsub(":(%d+)$", ",%1")
	local conn = { source = name, server = server, database = db ~= "" and url_decode(db) or nil }
	if auth and auth ~= "" then
		local user, pw = auth:match("^([^:]*):?(.*)$")
		conn.user = url_decode(user)
		if pw ~= "" then
			passwords[key_of(conn)] = url_decode(pw)
		end
	end
	return conn
end

-- Every connection in db_local.lua's vim.g.dbs.
function M.connections()
	local list = {}
	local dbs = vim.g.dbs or {}
	if not vim.islist(dbs) then
		local l = {}
		for name, url in pairs(dbs) do
			table.insert(l, { name = name, url = url })
		end
		dbs = l
	end
	for _, db in ipairs(dbs) do
		local c = type(db.url) == "string" and parse_url(db.name, db.url)
		if c then
			table.insert(list, c)
		end
	end
	return list
end

-- Key for a file in the remembered connections: full path, / separators,
-- lower case (Windows paths are case-insensitive).
local function norm(path)
	return vim.fs.normalize(vim.fn.fnamemodify(path, ":p")):lower()
end

local function read_remembered()
	local f = io.open(remembered_path, "r")
	if not f then
		return {}
	end
	local ok, data = pcall(vim.json.decode, f:read("*a"))
	f:close()
	return ok and type(data) == "table" and data or {}
end

local function remember(buf, conn)
	local name = vim.api.nvim_buf_get_name(buf)
	if name == "" then
		return
	end
	local data = read_remembered()
	data[norm(name)] = conn
	local f = io.open(remembered_path, "w")
	if f then
		f:write(vim.json.encode(data))
		f:close()
	end
end

local function clean(conn)
	return {
		source = conn.source,
		server = conn.server,
		database = conn.database,
		user = conn.user,
		encrypt = conn.encrypt,
		trust_cert = conn.trust_cert,
	}
end

function M.set_connection(buf, conn, opts)
	conn = clean(conn)
	vim.b[buf].sql_conn = conn
	if opts and opts.remember then
		remember(buf, conn)
	end
	require("sql_complete").load(conn)
	vim.cmd("redrawstatus")
end

function M.pick_connection(buf, on_done)
	buf = buf or vim.api.nvim_get_current_buf()
	local list = M.connections()
	if #list == 0 then
		vim.notify("sql: no connections (add vim.g.dbs in db_local.lua)", vim.log.levels.WARN)
		return
	end
	vim.ui.select(list, {
		prompt = "Connection",
		format_item = function(c)
			return ("%-12s %s%s"):format(c.source or "", M.label(c), c.user and ("  (" .. c.user .. ")") or "")
		end,
	}, function(conn)
		if conn then
			M.set_connection(buf, conn, { remember = true })
			if on_done then
				on_done(vim.b[buf].sql_conn)
			end
		end
	end)
end

---------------------------------------------------------------------------
-- sqlcmd
---------------------------------------------------------------------------

local function password_for(conn)
	if not conn.user then
		return true
	end
	local key = key_of(conn)
	if not passwords[key] then
		local pw = vim.fn.inputsecret(("Password for %s@%s: "):format(conn.user, conn.server))
		if pw == "" then
			return nil
		end
		passwords[key] = pw
	end
	return passwords[key]
end

-- Runs `sql` (fed through stdin: sqlcmd's -i can't open 8.3 short paths)
-- and calls on_exit(result) on the main loop. Returns the vim.SystemObj.
function M.exec(conn, sql, opts, on_exit)
	opts = opts or {}
	local pw = password_for(conn)
	if not pw then
		return nil
	end
	local args = { "sqlcmd", "-S", conn.server, "-f", "65001", "-I" }
	if opts.raw then
		-- One long value as is (OBJECT_DEFINITION): -y 0 lifts the width cap
		-- and prints no header. It can't go with -W or -h.
		vim.list_extend(args, { "-y", "0" })
	else
		vim.list_extend(args, { "-W", "-s", SEP, "-w", "65535" })
	end
	if conn.database then
		vim.list_extend(args, { "-d", conn.database })
	end
	local env
	if conn.user then
		vim.list_extend(args, { "-U", conn.user })
		-- Through the environment, so it isn't visible in the process list.
		env = { SQLCMDPASSWORD = pw }
	else
		table.insert(args, "-E")
	end
	if conn.encrypt then
		table.insert(args, "-N")
	end
	if conn.trust_cert then
		table.insert(args, "-C")
	end
	if opts.no_headers and not opts.raw then
		vim.list_extend(args, { "-h", "-1" })
	end
	local ok, job = pcall(vim.system, args, { text = true, stdin = sql .. "\n", env = env }, function(r)
		vim.schedule(function()
			on_exit(r)
		end)
	end)
	if not ok then
		vim.notify("sql: could not start sqlcmd: " .. tostring(job), vim.log.levels.ERROR)
		return nil
	end
	return job
end

-- Splits sqlcmd output into lines without carriage returns.
function M.lines(text)
	local lines = vim.split((text or ""):gsub("\r", ""), "\n", { plain = true })
	if lines[#lines] == "" then
		table.remove(lines)
	end
	return lines
end

---------------------------------------------------------------------------
-- Results
---------------------------------------------------------------------------

local function fields(line)
	return vim.split(line, SEP, { plain = true })
end

-- sqlcmd's underline below a header: dashes, separated like the header.
local function is_rule(line, ncols)
	return line ~= nil and line:find("^[-" .. SEP .. "]+$") ~= nil and line:find("-", 1, true) ~= nil and #fields(line) == ncols
end

-- Output → blocks: { kind = "table", header, rows } or { kind = "msg", text, error }.
local function parse(lines)
	local blocks = {}
	local i = 1
	-- Lines left of the current error: its "Msg ..." line and the text after.
	local error_lines = 0
	while i <= #lines do
		local line = lines[i]
		local ncols = #fields(line)
		if is_rule(lines[i + 1], ncols) then
			local t = { kind = "table", header = fields(line), rows = {}, total = 0 }
			i = i + 2
			while i <= #lines and lines[i] ~= "" do
				-- A result set straight after another (SET NOCOUNT ON).
				if is_rule(lines[i + 1], #fields(lines[i])) then
					break
				end
				t.total = t.total + 1
				if #t.rows < M.max_rows then
					local f = fields(lines[i])
					-- A value with a line break splits a row; keep the pieces raw.
					table.insert(t.rows, #f == #t.header and f or { raw = lines[i] })
				end
				i = i + 1
			end
			table.insert(blocks, t)
			error_lines = 0
		elseif line == "" then
			i = i + 1
			error_lines = 0
		else
			local level = tonumber(line:match("^Msg %d+, Level (%d+),") or line:match("^HResult 0x%x+, Level (%d+),") or "")
			if level then
				error_lines = level > 10 and 2 or 0
			end
			table.insert(blocks, {
				kind = "msg",
				text = line,
				error = error_lines > 0,
				info = line:match("^%(%d+ rows? affected%)$") ~= nil,
			})
			error_lines = math.max(0, error_lines - 1)
			i = i + 1
		end
	end
	return blocks
end

local function pad(s, width)
	return s .. string.rep(" ", width - vim.fn.strdisplaywidth(s))
end

-- Blocks → buffer lines plus highlights { line, col_start, col_end, group }.
local function render(blocks)
	local out, hls = {}, {}
	local function add(text, group)
		table.insert(out, text)
		if group then
			table.insert(hls, { #out - 1, 0, #text, group })
		end
	end
	for _, b in ipairs(blocks) do
		if b.kind == "table" then
			if #out > 0 and out[#out] ~= "" then
				add("")
			end
			local widths = {}
			for c, h in ipairs(b.header) do
				widths[c] = vim.fn.strdisplaywidth(h)
			end
			for _, row in ipairs(b.rows) do
				if not row.raw then
					for c, v in ipairs(row) do
						widths[c] = math.max(widths[c], vim.fn.strdisplaywidth(v))
					end
				end
			end
			local head, rule = {}, {}
			for c, h in ipairs(b.header) do
				head[c] = pad(h, widths[c])
				rule[c] = string.rep("─", widths[c])
			end
			add(table.concat(head, " │ "), "SqlResultHeader")
			add(table.concat(rule, "─┼─"), "SqlResultBorder")
			for _, row in ipairs(b.rows) do
				if row.raw then
					add(row.raw)
				else
					local cells, line_hls, col = {}, {}, 0
					for c, v in ipairs(row) do
						cells[c] = pad(v, widths[c])
						if v == "NULL" then
							table.insert(line_hls, { col, col + 4 })
						end
						col = col + #cells[c] + #" │ "
					end
					add(table.concat(cells, " │ "))
					for _, h in ipairs(line_hls) do
						table.insert(hls, { #out - 1, h[1], h[2], "SqlResultNull" })
					end
				end
			end
			if b.total > #b.rows then
				add(("… %d more rows not shown (max_rows = %d)"):format(b.total - #b.rows, M.max_rows), "SqlResultInfo")
			end
		else
			add(b.text, b.error and "SqlResultError" or (b.info and "SqlResultInfo" or nil))
		end
	end
	if #out == 0 then
		add("Commands completed successfully.", "SqlResultInfo")
	end
	return out, hls
end

function M.close_results()
	if results.win and vim.api.nvim_win_is_valid(results.win) then
		vim.api.nvim_win_close(results.win, true)
	end
	results.win = nil
end

local function show(lines, hls, title)
	if not (results.buf and vim.api.nvim_buf_is_valid(results.buf)) then
		results.buf = vim.api.nvim_create_buf(false, true)
		vim.bo[results.buf].bufhidden = "hide"
		vim.bo[results.buf].filetype = "sqlresult"
		for _, lhs in ipairs({ "q", "<Esc>" }) do
			vim.keymap.set("n", lhs, M.close_results, { buffer = results.buf, nowait = true, desc = "close results" })
		end
	end
	local buf = results.buf
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, h in ipairs(hls) do
		vim.api.nvim_buf_set_extmark(buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
	end
	results.title = title

	local widest = 0
	for _, l in ipairs(lines) do
		widest = math.max(widest, vim.fn.strdisplaywidth(l))
	end
	local width = math.max(40, math.min(widest + 1, vim.o.columns - 6))
	local height = math.max(3, math.min(#lines, math.floor((vim.o.lines - 4) * 0.6)))
	local config = {
		relative = "editor",
		width = width,
		height = height,
		row = math.floor((vim.o.lines - height) / 2) - 1,
		col = math.floor((vim.o.columns - width) / 2),
		border = "rounded",
		style = "minimal",
		title = " " .. title .. " ",
		title_pos = "center",
	}
	if results.win and vim.api.nvim_win_is_valid(results.win) then
		vim.api.nvim_win_set_config(results.win, config)
		vim.api.nvim_set_current_win(results.win)
	else
		results.win = vim.api.nvim_open_win(buf, true, config)
	end
	vim.wo[results.win].wrap = false
	vim.wo[results.win].cursorline = true
	vim.api.nvim_win_set_cursor(results.win, { 1, 0 })
end

function M.reopen_results()
	if results.buf and vim.api.nvim_buf_is_valid(results.buf) then
		local lines = vim.api.nvim_buf_get_lines(results.buf, 0, -1, false)
		local hls = {}
		for _, m in ipairs(vim.api.nvim_buf_get_extmarks(results.buf, ns, 0, -1, { details = true })) do
			table.insert(hls, { m[2], m[3], m[4].end_col, m[4].hl_group })
		end
		show(lines, hls, results.title or "results")
	else
		vim.notify("sql: no results yet")
	end
end

---------------------------------------------------------------------------
-- Running
---------------------------------------------------------------------------

-- Server errors become diagnostics on the lines they name. sqlcmd reports
-- "Msg 207, Level 16, State 1, Server S, Line 3", where Line counts from the
-- start of the batch (the text after the last GO), and nothing says which
-- batch. So before each batch a separate one-line batch PRINTs a marker; the
-- markers are taken out of the output again. Being batches of their own, they
-- don't shift the line numbers or get in the way of CREATE PROCEDURE.
local diag_ns = vim.api.nvim_create_namespace("sql_errors")
local MARK = "\30" -- record separator: PRINTed as is, never in real output

local function is_go(line)
	return line:match("^%s*[Gg][Oo]%s*%d*%s*$") ~= nil
end

-- sql with a marker batch before each batch, and the line (0-based, within
-- sql) where each batch starts.
local function mark_batches(sql)
	local out, starts = {}, {}
	local function begin(at)
		table.insert(starts, at)
		vim.list_extend(out, { ("PRINT N'%s%d'"):format(MARK, #starts), "GO" })
	end
	local lines = vim.split(sql, "\n", { plain = true })
	begin(0)
	for i, line in ipairs(lines) do
		table.insert(out, line)
		if is_go(line) and i < #lines then
			begin(i)
		end
	end
	return table.concat(out, "\n"), starts, lines
end

-- Takes the markers out of `lines`; returns diagnostics for the errors in
-- them, placed relative to `first` (0-based buffer line of sql's line 1).
local function collect_errors(lines, starts, sql_lines, first)
	local kept, diags, batch = {}, {}, 1
	for i, line in ipairs(lines) do
		local n = line:match("^" .. MARK .. "(%d+)$")
		if n then
			batch = tonumber(n)
		else
			table.insert(kept, line)
			local level, where, lnum = line:match("^Msg %d+, Level (%d+), State %d+, (.-)Line (%d+)$")
			if not level then
				-- ODBC's form (a missing parameter, say) has no line: put it on
				-- the batch's first line.
				level = line:match("^HResult 0x%x+, Level (%d+), State %d+$")
				where, lnum = "", "1"
			end
			level, lnum = tonumber(level), tonumber(lnum)
			if level and level > 10 and starts[batch] then
				-- "Procedure p, " means the error is in p. Place it only when this
				-- batch defines p (a CREATE PROCEDURE compile error); otherwise it
				-- happened inside some other module, at a line of its own.
				local proc = where:match("Procedure (.-), ")
				local start = starts[batch]
				local here = true
				if proc then
					local stop = starts[batch + 1] or #sql_lines
					local text = table.concat(sql_lines, "\n", start + 1, math.max(start + 1, stop)):lower()
					here = text:find(proc:lower(), 1, true) ~= nil
				end
				-- Line 0: about the call itself (a missing parameter, say).
				local row = start + math.max(lnum, 1) - 1
				if here and row < #sql_lines then
					table.insert(diags, {
						lnum = first + row,
						col = 0,
						end_col = #sql_lines[row + 1],
						severity = vim.diagnostic.severity.ERROR,
						message = lines[i + 1] or line,
						source = "sqlcmd",
					})
				end
			end
		end
	end
	return kept, diags
end

-- Replaces the diagnostics between first and last (0-based, inclusive).
local function set_errors(buf, first, last, diags)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	for _, d in ipairs(vim.diagnostic.get(buf, { namespace = diag_ns })) do
		if d.lnum < first or d.lnum > last then
			table.insert(diags, d)
		end
	end
	vim.diagnostic.set(diag_ns, buf, diags)
end

-- Runs sql for buffer `buf`. `first` is the 1-based buffer line sql starts
-- at, for placing errors (default 1).
function M.run(sql, buf, first)
	buf = buf or vim.api.nvim_get_current_buf()
	first = (first or 1) - 1
	local conn = vim.b[buf].sql_conn
	if not conn then
		return M.pick_connection(buf, function()
			M.run(sql, buf, first + 1)
		end)
	end
	if jobs[buf] then
		vim.notify("sql: a query is already running for this buffer (<leader>rx cancels it)", vim.log.levels.WARN)
		return
	end
	if vim.trim(sql) == "" then
		return
	end
	local label = M.label(conn)
	local started = vim.uv.hrtime()
	local marked, starts, sql_lines = mark_batches(sql)
	local job = M.exec(conn, marked, {}, function(r)
		local cancelled = jobs[buf] and jobs[buf].cancelled
		jobs[buf] = nil
		vim.cmd("redrawstatus")
		local secs = (vim.uv.hrtime() - started) / 1e9
		local out, diags = collect_errors(M.lines(r.stdout), starts, sql_lines, first)
		set_errors(buf, first, first + #sql_lines - 1, diags)
		local lines, hls = render(parse(out))
		for _, l in ipairs(M.lines(r.stderr)) do
			table.insert(lines, l)
			table.insert(hls, { #lines - 1, 0, #l, "SqlResultError" })
		end
		if cancelled then
			table.insert(lines, "Cancelled.")
			table.insert(hls, { #lines - 1, 0, 10, "SqlResultError" })
		end
		show(lines, hls, ("%s · %.2fs"):format(label, secs))
	end)
	if job then
		jobs[buf] = { job = job }
		vim.cmd("redrawstatus")
		vim.notify("sql: running on " .. label .. "…")
	end
end

function M.run_buffer()
	M.run(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"))
end

function M.run_selection()
	local v, cur = vim.fn.getpos("v"), vim.fn.getpos(".")
	local lines = vim.fn.getregion(v, cur, { type = vim.fn.mode() })
	vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
	M.run(table.concat(lines, "\n"), nil, math.min(v[2], cur[2]))
end

local flash_ns = vim.api.nvim_create_namespace("sql_flash")

-- The statement around the cursor: the lines up to a blank line or GO each
-- way (the same rule completion uses). A procedure body with blank lines in
-- it is more than one of these; select it, or run the buffer.
function M.run_statement()
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local count = vim.api.nvim_buf_line_count(0)
	local function stop(n)
		local l = vim.fn.getline(n)
		return l:match("^%s*$") or is_go(l)
	end
	if stop(row) then
		vim.notify("sql: no statement under the cursor")
		return
	end
	local first, last = row, row
	while first > 1 and not stop(first - 1) do
		first = first - 1
	end
	while last < count and not stop(last + 1) do
		last = last + 1
	end
	vim.hl.range(0, flash_ns, "IncSearch", { first - 1, 0 }, { last - 1, -1 }, { timeout = 200 })
	M.run(table.concat(vim.api.nvim_buf_get_lines(0, first - 1, last, false), "\n"), nil, first)
end

function M.cancel(buf)
	buf = buf or vim.api.nvim_get_current_buf()
	local j = jobs[buf]
	if not j then
		vim.notify("sql: nothing running for this buffer")
		return
	end
	j.cancelled = true
	j.job:kill("sigterm")
end

function M.pick_database(buf)
	buf = buf or vim.api.nvim_get_current_buf()
	local conn = vim.b[buf].sql_conn
	if not conn then
		return M.pick_connection(buf)
	end
	local server_conn = vim.tbl_extend("force", {}, conn, { database = "master" })
	M.exec(server_conn, "SET NOCOUNT ON; SELECT name FROM sys.databases WHERE state = 0 ORDER BY name;", { no_headers = true }, function(r)
		local names = vim.tbl_filter(function(l)
			return l ~= ""
		end, M.lines(r.stdout))
		if r.code ~= 0 or #names == 0 then
			vim.notify("sql: could not list databases\n" .. (r.stdout or "") .. (r.stderr or ""), vim.log.levels.ERROR)
			return
		end
		vim.ui.select(names, { prompt = "Database on " .. conn.server }, function(name)
			if name then
				M.set_connection(buf, vim.tbl_extend("force", {}, conn, { database = name }), { remember = true })
			end
		end)
	end)
end

---------------------------------------------------------------------------
-- Objects: gd opens a module's source, K describes an object
---------------------------------------------------------------------------

-- The names on a line, each a list of parts { text, s, e } (s..e: 1-based
-- columns, brackets included). [FS3S-GP19].SFRD.dbo.GL10000 is one name of
-- four parts; db..t has an empty schema part. Strings and -- comments are
-- skipped.
local function names_in(line)
	local found, i, n = {}, 1, #line
	local function part()
		local c = line:sub(i, i)
		if c == "[" or c == '"' then
			local close = c == "[" and "]" or '"'
			local j = i + 1
			while true do
				local k = line:find(close, j, true)
				if not k then
					return nil
				end
				if line:sub(k + 1, k + 1) == close then
					j = k + 2 -- ]] stands for ]
				else
					local p = { text = (line:sub(i + 1, k - 1):gsub(close .. close, close)), s = i, e = k }
					i = k + 1
					return p
				end
			end
		end
		local s, e = line:find("^[%w_@#$]+", i)
		if s then
			i = e + 1
			return { text = line:sub(s, e), s = s, e = e }
		end
	end
	while i <= n do
		local p = part()
		if p then
			local parts = { p }
			while line:sub(i, i) == "." do
				i = i + 1
				table.insert(parts, part() or { text = "", s = i, e = i - 1 })
			end
			table.insert(found, parts)
		elseif line:sub(i, i + 1) == "--" then
			break
		elseif line:sub(i, i) == "'" then
			local k = line:find("'", i + 1, true)
			i = k and k + 1 or n + 1
		else
			i = i + 1
		end
	end
	return found
end

local function texts(parts)
	return vim.tbl_map(function(p)
		return p.text
	end, parts)
end

-- The name under the cursor, as its parts' text. Variables and temp tables
-- give nil.
local function ident_at_cursor()
	local col = vim.api.nvim_win_get_cursor(0)[2] + 1
	for _, parts in ipairs(names_in(vim.api.nvim_get_current_line())) do
		if col >= parts[1].s and col <= parts[#parts].e then
			local t = texts(parts)
			return not t[1]:match("^[@#]") and t or nil
		end
	end
end

local alias_keywords = { from = true, join = true, update = true, into = true, apply = true }

-- The parts of the name `word` is an alias for (FROM x word, JOIN x AS word,
-- or `, a.b word` in an old-style join), looked for in the batch around the
-- cursor; the definition nearest the cursor wins. Works for any name, linked
-- servers' included, without completion data.
local function alias_target(word)
	word = word:lower()
	local row = vim.api.nvim_win_get_cursor(0)[1]
	local count = vim.api.nvim_buf_line_count(0)
	local first, last = row, row
	while first > 1 and row - first < 3000 and not is_go(vim.fn.getline(first - 1)) do
		first = first - 1
	end
	while last < count and last - row < 3000 and not is_go(vim.fn.getline(last + 1)) do
		last = last + 1
	end
	local tokens = {}
	for l, line in ipairs(vim.api.nvim_buf_get_lines(0, first - 1, last, false)) do
		for _, parts in ipairs(names_in(line)) do
			table.insert(tokens, { parts = parts, row = first + l - 1 })
		end
	end
	local function word_of(t)
		return t and #t.parts == 1 and t.parts[1].text:lower()
	end
	local best, best_dist
	for i, t in ipairs(tokens) do
		local a = tokens[i + 1]
		if word_of(a) == "as" then
			a = tokens[i + 2]
		end
		if word_of(a) == word and not alias_keywords[word_of(t) or ""] then
			local before = word_of(tokens[i - 1])
			if (before and alias_keywords[before]) or #t.parts >= 2 then
				local d = math.abs(a.row - row)
				if not best or d < best_dist then
					best, best_dist = t, d
				end
			end
		end
	end
	return best and texts(best.parts)
end

local function quote(s)
	return "N'" .. s:gsub("'", "''") .. "'"
end

local function bracket(s)
	return "[" .. s:gsub("%]", "]]") .. "]"
end

-- Where the object named by `parts` lives:
--   { conn, id = T-SQL for its object_id, at = "" or "[linked].[db]." }
-- An alias stands for its object. server.db.schema.name on another server
-- goes to that server directly when it is one of your connections (which
-- can read procedure source), else through the linked server's catalog.
-- db.schema.name looks in db. For a.b that isn't an object, a is tried (b
-- being a column of it).
local function locate(conn, parts)
	parts = vim.list_slice(parts, 1, 4)
	if #parts == 4 then
		local server, db, schema, name = parts[1], parts[2], parts[3], parts[4]
		schema = schema ~= "" and schema or "dbo"
		if server:lower() == conn.server:lower() then
			parts = { db, schema, name }
		else
			for _, c in ipairs(M.connections()) do
				if c.server:lower() == server:lower() then
					return {
						conn = vim.tbl_extend("force", {}, c, { database = db }),
						id = ("OBJECT_ID(%s)"):format(quote(schema .. "." .. name)),
						at = "",
					}
				end
			end
			local at = bracket(server) .. "." .. bracket(db) .. "."
			return {
				conn = conn,
				at = at,
				linked = server,
				db = db,
				id = ("(SELECT o.object_id FROM %ssys.all_objects o JOIN %ssys.schemas s ON s.schema_id = o.schema_id"
					.. " WHERE o.name = %s AND s.name = %s)"):format(at, at, quote(name), quote(schema)),
			}
		end
	end
	if #parts == 3 then
		conn = vim.tbl_extend("force", {}, conn, { database = parts[1] })
		parts = parts[2] ~= "" and { parts[2], parts[3] } or { parts[3] }
	end
	local tries = { ("OBJECT_ID(%s)"):format(quote(table.concat(parts, "."))) }
	if #parts == 2 then
		table.insert(tries, ("OBJECT_ID(%s)"):format(quote(parts[1])))
	end
	return { conn = conn, at = "", id = ("COALESCE(%s, NULL)"):format(table.concat(tries, ", ")) }
end

local function target(conn, parts)
	local real = #parts <= 2 and alias_target(parts[1])
	local spec = locate(conn, real or parts)
	-- For messages: "MOAI (dbo.master_oa_account_info)".
	spec.name = table.concat(parts, ".") .. (real and (" (" .. table.concat(real, ".") .. ")") or "")
	return spec
end

-- A type as it would be declared (nvarchar(50), decimal(18,2), int), for a
-- row `a` of sys.all_columns or sys.all_parameters joined to sys.types `t`.
local function type_sql(a, t)
	return (
		[[{t}.name + CASE
		WHEN {t}.name IN ('varchar', 'char', 'varbinary', 'binary')
			THEN '(' + IIF({a}.max_length = -1, 'max', CAST({a}.max_length AS varchar(10))) + ')'
		WHEN {t}.name IN ('nvarchar', 'nchar')
			THEN '(' + IIF({a}.max_length = -1, 'max', CAST({a}.max_length / 2 AS varchar(10))) + ')'
		WHEN {t}.name IN ('decimal', 'numeric')
			THEN '(' + CAST({a}.precision AS varchar(10)) + ',' + CAST({a}.scale AS varchar(10)) + ')'
		WHEN {t}.name IN ('datetime2', 'time', 'datetimeoffset')
			THEN '(' + CAST({a}.scale AS varchar(10)) + ')'
		ELSE '' END]]
	):gsub("{a}", a):gsub("{t}", t)
end

-- Comma-separated names from a correlated subquery.
local function list_sql(select)
	return ("ISNULL(STUFF((%s FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, ''), '')"):format(select)
end

-- Catalog views only, joined rather than read through OBJECT_NAME(),
-- TYPE_NAME() and the like, which only see the local server: through a
-- linked server every view is {at}sys.x.
local function describe_sql(spec)
	local sql = table.concat({
		"SET NOCOUNT ON;",
		"DECLARE @id INT = " .. spec.id .. ";",
		"IF @id IS NULL",
		"\tPRINT N'not found';",
		"ELSE",
		"BEGIN",
		"\tSELECT s.name + N'.' + o.name AS [object], LOWER(REPLACE(o.type_desc, '_', ' ')) AS [type]",
		"\tFROM {at}sys.all_objects o JOIN {at}sys.schemas s ON s.schema_id = o.schema_id WHERE o.object_id = @id;",
		"\tIF EXISTS (SELECT 1 FROM {at}sys.all_columns WHERE object_id = @id)",
		"\tSELECT c.name AS [column], " .. type_sql("c", "tc") .. " AS [type],",
		"\t\tIIF(c.is_nullable = 1, 'null', 'not null') AS [nullable],",
		"\t\tLTRIM(IIF(pk.column_id IS NULL, '', 'PK ') + IIF(c.is_identity = 1, 'IDENTITY ', '')",
		"\t\t\t+ IIF(c.is_computed = 1, 'computed ', '') + ISNULL('DEFAULT ' + dc.definition, '')) AS [notes]",
		"\tFROM {at}sys.all_columns c",
		"\tJOIN {at}sys.types tc ON tc.user_type_id = c.user_type_id",
		"\tLEFT JOIN {at}sys.default_constraints dc ON dc.object_id = c.default_object_id",
		"\tLEFT JOIN (SELECT ic.column_id FROM {at}sys.indexes i JOIN {at}sys.index_columns ic",
		"\t\tON ic.object_id = i.object_id AND ic.index_id = i.index_id",
		"\t\tWHERE i.object_id = @id AND i.is_primary_key = 1) pk ON pk.column_id = c.column_id",
		"\tWHERE c.object_id = @id ORDER BY c.column_id;",
		"\tIF EXISTS (SELECT 1 FROM {at}sys.all_parameters WHERE object_id = @id)",
		"\tSELECT IIF(p.parameter_id = 0, '(returns)', p.name) AS [parameter], " .. type_sql("p", "tp") .. " AS [type],",
		"\t\tIIF(p.is_output = 1 AND p.parameter_id > 0, 'OUTPUT', '') AS [notes]",
		"\tFROM {at}sys.all_parameters p JOIN {at}sys.types tp ON tp.user_type_id = p.user_type_id",
		"\tWHERE p.object_id = @id ORDER BY p.parameter_id;",
		"\tIF EXISTS (SELECT 1 FROM {at}sys.indexes WHERE object_id = @id AND index_id > 0)",
		"\tSELECT i.name AS [index], LOWER(i.type_desc) + IIF(i.is_unique = 1, ' unique', '') AS [kind],",
		"\t\t"
			.. list_sql(
				"SELECT N', ' + c.name + IIF(ic.is_descending_key = 1, ' DESC', '') FROM {at}sys.index_columns ic "
					.. "JOIN {at}sys.all_columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id "
					.. "WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0 "
					.. "ORDER BY ic.key_ordinal"
			)
			.. " AS [columns],",
		"\t\t"
			.. list_sql(
				"SELECT N', ' + c.name FROM {at}sys.index_columns ic "
					.. "JOIN {at}sys.all_columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id "
					.. "WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1 "
					.. "ORDER BY c.name"
			)
			.. " AS [include]",
		"\tFROM {at}sys.indexes i WHERE i.object_id = @id AND i.index_id > 0 ORDER BY i.index_id;",
		"\tIF EXISTS (SELECT 1 FROM {at}sys.foreign_keys WHERE parent_object_id = @id OR referenced_object_id = @id)",
		"\tSELECT fk.name AS [foreign key],",
		"\t\tps.name + N'.' + po.name + N' ('",
		"\t\t\t+ "
			.. list_sql(
				"SELECT N', ' + c.name FROM {at}sys.foreign_key_columns fkc "
					.. "JOIN {at}sys.all_columns c ON c.object_id = fkc.parent_object_id AND c.column_id = fkc.parent_column_id "
					.. "WHERE fkc.constraint_object_id = fk.object_id ORDER BY fkc.constraint_column_id"
			)
			.. " + N')' AS [from],",
		"\t\trs.name + N'.' + ro.name + N' ('",
		"\t\t\t+ "
			.. list_sql(
				"SELECT N', ' + c.name FROM {at}sys.foreign_key_columns fkc "
					.. "JOIN {at}sys.all_columns c ON c.object_id = fkc.referenced_object_id AND c.column_id = fkc.referenced_column_id "
					.. "WHERE fkc.constraint_object_id = fk.object_id ORDER BY fkc.constraint_column_id"
			)
			.. " + N')' AS [references]",
		"\tFROM {at}sys.foreign_keys fk",
		"\tJOIN {at}sys.all_objects po ON po.object_id = fk.parent_object_id",
		"\tJOIN {at}sys.schemas ps ON ps.schema_id = po.schema_id",
		"\tJOIN {at}sys.all_objects ro ON ro.object_id = fk.referenced_object_id",
		"\tJOIN {at}sys.schemas rs ON rs.schema_id = ro.schema_id",
		"\tWHERE fk.parent_object_id = @id OR fk.referenced_object_id = @id ORDER BY fk.name;",
		"END",
	}, "\n")
	return (sql:gsub("{at}", function()
		return spec.at
	end))
end

-- "server/db", or "linked server L (db) via server/db".
local function where(spec)
	if spec.linked then
		return ("linked server %s (%s) via %s"):format(spec.linked, spec.db, M.label(spec.conn))
	end
	return M.label(spec.conn)
end

local function not_found(parts, spec, detail)
	local msg = ("sql: %s not found on %s"):format(spec.name or table.concat(parts, "."), where(spec))
	detail = vim.trim((detail or ""):gsub("^not found\n?", ""))
	if detail ~= "" then
		msg = msg .. "\n" .. detail
	end
	vim.notify(msg, vim.log.levels.WARN)
end

-- Results of the describe query in a float at the cursor (K again enters it).
local function show_description(parts, spec)
	local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
	local pos = vim.api.nvim_win_get_cursor(win)
	M.exec(spec.conn, describe_sql(spec), {}, function(r)
		local out = M.lines(r.stdout)
		local blocks = parse(out)
		local head = blocks[1]
		if not (head and head.kind == "table" and head.rows[1] and not head.rows[1].raw) then
			return not_found(parts, spec, table.concat(out, "\n") .. (r.stderr or ""))
		end
		-- Only if still where K was pressed.
		local cur = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_cursor(win)
		if vim.api.nvim_get_current_win() ~= win or vim.api.nvim_get_current_buf() ~= buf or not cur or cur[1] ~= pos[1] then
			return
		end
		local name = head.rows[1][1]
		if spec.linked then
			name = ("%s.%s.%s"):format(spec.linked, spec.db, name)
		end
		local lines, hls = render(vim.list_slice(blocks, 2))
		local fbuf = vim.lsp.util.open_floating_preview(lines, "", {
			border = "rounded",
			title = (" %s · %s "):format(name, head.rows[1][2]),
			title_pos = "center",
			focus_id = "sql_describe",
			wrap = false,
			max_width = vim.o.columns - 4,
			max_height = math.floor(vim.o.lines * 0.6),
		})
		for _, h in ipairs(hls) do
			pcall(vim.api.nvim_buf_set_extmark, fbuf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
		end
	end)
end

local function need_conn(buf)
	local conn = vim.b[buf].sql_conn
	if not conn then
		vim.notify("sql: this buffer has no connection (<leader>B picks one)", vim.log.levels.WARN)
	end
	return conn
end

-- K: columns, parameters, indexes and foreign keys of the object under the
-- cursor (a table, view, procedure or function; an alias means its object;
-- linked servers' objects too).
function M.describe()
	local conn = need_conn(0)
	local parts = ident_at_cursor()
	if conn and parts then
		show_description(parts, target(conn, parts))
	end
end

-- Opens `def`, the source of `name`, in a scratch SQL buffer. <C-o> goes
-- back. The buffer is reused, and refreshed unless edited. It gets the
-- connection it came from, except through a linked server (running it on
-- the local server would be wrong).
local function open_definition(spec, name, def)
	local server = spec.linked or spec.conn.server
	local db = spec.db or spec.conn.database or "default"
	local bufname = ("sql://%s/%s/%s.sql"):format(server, db, name)
	local target_buf
	for _, b in ipairs(vim.api.nvim_list_bufs()) do
		if vim.api.nvim_buf_get_name(b) == bufname then
			target_buf = b
		end
	end
	if not target_buf then
		target_buf = vim.api.nvim_create_buf(true, false)
		vim.api.nvim_buf_set_name(target_buf, bufname)
		vim.bo[target_buf].buftype = "nofile"
		vim.bo[target_buf].bufhidden = "hide"
		vim.bo[target_buf].swapfile = false
	end
	if not vim.bo[target_buf].modified then
		local lines = vim.split(def, "\n", { plain = true })
		while #lines > 0 and vim.trim(lines[1]) == "" do
			table.remove(lines, 1)
		end
		while #lines > 0 and vim.trim(lines[#lines]) == "" do
			table.remove(lines)
		end
		vim.api.nvim_buf_set_lines(target_buf, 0, -1, false, lines)
		vim.bo[target_buf].modified = false
	end
	if not spec.linked then
		M.set_connection(target_buf, spec.conn)
	end
	if vim.bo[target_buf].filetype ~= "sql" then
		vim.bo[target_buf].filetype = "sql"
	end
	vim.cmd("normal! m'")
	vim.api.nvim_set_current_buf(target_buf)
end

-- gd: the source of the procedure, view, function or trigger under the
-- cursor. A table has no source; it is described instead.
function M.goto_definition()
	local conn = need_conn(0)
	local parts = ident_at_cursor()
	if not (conn and parts) then
		return
	end
	local spec = target(conn, parts)
	-- Catalog collations can differ from the database's.
	local sql = (
		"SET NOCOUNT ON;\nDECLARE @id INT = "
		.. spec.id
		.. ";\nSELECT RTRIM(o.type) COLLATE DATABASE_DEFAULT + NCHAR(30)"
		.. " + s.name COLLATE DATABASE_DEFAULT + N'.' + o.name COLLATE DATABASE_DEFAULT + NCHAR(30)"
		.. " + ISNULL(m.definition, N'') COLLATE DATABASE_DEFAULT"
		.. " FROM {at}sys.all_objects o JOIN {at}sys.schemas s ON s.schema_id = o.schema_id"
		.. " LEFT JOIN {at}sys.all_sql_modules m ON m.object_id = o.object_id WHERE o.object_id = @id;"
	):gsub("{at}", function()
		return spec.at
	end)
	M.exec(spec.conn, sql, { raw = true }, function(r)
		local text = (r.stdout or ""):gsub("\r", "")
		local typ, name, def = text:match("^(%w+)\30([^\30]*)\30(.*)$")
		if not typ then
			return not_found(parts, spec, text .. (r.stderr or ""))
		end
		if vim.trim(def) ~= "" then
			open_definition(spec, name, def)
		elseif typ == "U" or typ == "S" or typ == "IT" then
			show_description(parts, spec)
		elseif spec.linked then
			vim.notify(
				("sql: %s's source can't be read through linked server %s (its login lacks VIEW DEFINITION)"):format(name, spec.linked),
				vim.log.levels.WARN
			)
		else
			vim.notify(("sql: %s has no source to show (encrypted?)"):format(name), vim.log.levels.WARN)
		end
	end)
end

-- For the statusline: "server/db" (with " running" while a query runs).
function M.status(buf)
	buf = buf or vim.api.nvim_get_current_buf()
	local conn = vim.b[buf].sql_conn
	if not conn then
		return ""
	end
	return M.label(conn) .. (jobs[buf] and " running" or "")
end

-- .sql files under the folders in vim.g.sql_dirs (db_local.lua), as names
-- like "SQLDEV/x.sql" or "dev/FrgFSC/db/x.sql" (from the home folder when
-- under it) with their full paths. Listed again at most every 5 seconds:
-- completion asks on every key.
local sql_files = { at = -math.huge }
local function find_files()
	if vim.uv.now() - sql_files.at < 5000 then
		return sql_files
	end
	local list, paths = {}, {}
	for _, dir in ipairs(vim.g.sql_dirs or {}) do
		local root = vim.fs.normalize(vim.fn.expand(dir))
		local home = vim.fs.normalize(vim.uv.os_homedir()) .. "/"
		local label = root:lower():sub(1, #home) == home:lower() and root:sub(#home + 1) or root
		for _, p in ipairs(vim.fn.globpath(root, "**/*.sql", false, true)) do
			p = vim.fs.normalize(p)
			local name = label .. p:sub(#root + 1)
			if not paths[name] then
				table.insert(list, name)
				paths[name] = p
			end
		end
	end
	sql_files = { at = vim.uv.now(), list = list, paths = paths }
	return sql_files
end

-- <leader>fs: the .sql files in vim.g.sql_dirs in the picker (lua/picker.lua).
function M.find_file()
	local files = find_files()
	local items = {}
	for _, name in ipairs(files.list) do
		table.insert(items, { text = name, path = files.paths[name] })
	end
	require("picker").open({ title = "SQL files", items = items })
end

function M.setup()
	-- Give a .sql file its connection when it opens.
	vim.api.nvim_create_autocmd("FileType", {
		group = vim.api.nvim_create_augroup("sql_connect", { clear = true }),
		pattern = "sql",
		callback = function(ev)
			local name = vim.api.nvim_buf_get_name(ev.buf)
			-- sql://… buffers (gd) are not files: they come with theirs or none.
			if name == "" or name:match("^%a+://") or vim.b[ev.buf].sql_conn then
				return
			end
			local conn = read_remembered()[norm(name)]
			if conn then
				M.set_connection(ev.buf, conn)
			end
		end,
	})

	local cmd = vim.api.nvim_create_user_command
	cmd("SqlConnect", function()
		M.pick_connection()
	end, { desc = "pick this buffer's connection" })
	cmd("SqlDatabase", function()
		M.pick_database()
	end, { desc = "switch this buffer's database" })
	cmd("SqlRun", function(o)
		M.run(table.concat(vim.api.nvim_buf_get_lines(0, o.line1 - 1, o.line2, false), "\n"), nil, o.line1)
	end, { range = "%", desc = "run lines (default: whole buffer)" })
	cmd("SqlCancel", function()
		M.cancel()
	end, { desc = "cancel this buffer's running query" })
	cmd("SqlResults", function()
		M.reopen_results()
	end, { desc = "reopen the last results" })
	-- :SqlFind fuzzy-name: opens the best match if no exact name was picked.
	cmd("SqlFind", function(o)
		local files = find_files()
		local name = files.paths[o.args] and o.args or vim.fn.matchfuzzy(files.list, o.args)[1]
		if name then
			vim.cmd.edit(vim.fn.fnameescape(files.paths[name]))
		else
			vim.notify("sql: no .sql file matches " .. o.args .. " in vim.g.sql_dirs", vim.log.levels.WARN)
		end
	end, {
		nargs = 1,
		desc = "open a .sql file from vim.g.sql_dirs",
		complete = function(arg)
			local files = find_files()
			return arg == "" and files.list or vim.fn.matchfuzzy(files.list, arg)
		end,
	})
end

return M
