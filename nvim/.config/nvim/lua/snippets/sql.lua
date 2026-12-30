-- T-SQL snippets, in the style of the FrgFSC db/ scripts: CREATE OR ALTER
-- procedures, re-runnable table scripts (IF OBJECT_ID / IF COL_LENGTH), and
-- constraints named pk_<table>, fk_<table>_<ref>, ix_<table>_<col>,
-- df_<table>_<col>. Bodies use LSP snippet syntax and tabs for indentation,
-- which vim.snippet converts to the buffer's shiftwidth.
--
-- Object names default to the file's name: in usp_ticket_get.sql, `proc`
-- starts as dbo.usp_ticket_get; in facilities_ticket.sql, `table` starts as
-- dbo.facilities_ticket. In the SQL completion popup (lua/sql_complete.lua)
-- they show at the start of a line, like here.

local M = {}

-- Text going into a snippet body literally.
local function escape(text)
	return (text:gsub("[\\$}]", "\\%0"))
end

function M.context()
	local path = vim.api.nvim_buf_get_name(0)
	local stem = path ~= "" and vim.fn.fnamemodify(path, ":t:r") or ""
	-- "GENAP.dbo.GasReconciliation" -> "GasReconciliation"
	stem = stem:match("([^.]+)$") or stem
	local is_name = stem:match("^[%a_][%w_]*$") ~= nil
	return {
		-- The file's name when it can be an object name, else `fallback`.
		name = function(fallback)
			return escape(is_name and stem or fallback)
		end,
	}
end

-- body(ctx) with `{name:fallback}` replaced by the file-derived name.
local function named(template)
	return function(ctx)
		return (template:gsub("{name:([%w_]+)}", function(fallback)
			return ctx.name(fallback)
		end))
	end
end

M.snippets = {
	-- Objects (one per file, as in db/procedures and db/tables) -------------
	proc = {
		desc = "CREATE OR ALTER PROCEDURE",
		body = named(
			"CREATE OR ALTER PROCEDURE dbo.${1:{name:usp_name}}\n\t${2:@id INT}\nAS\nBEGIN\n\tSET NOCOUNT ON\n\n\t$0\nEND\n\nGO"
		),
	},
	view = {
		desc = "CREATE OR ALTER VIEW",
		body = named("CREATE OR ALTER VIEW dbo.${1:{name:vw_name}}\nAS\nSELECT $0\n\nGO"),
	},
	func = {
		desc = "CREATE OR ALTER FUNCTION (scalar)",
		body = named(
			"CREATE OR ALTER FUNCTION dbo.${1:{name:fn_name}}\n(\n\t${2:@id INT}\n)\nRETURNS ${3:INT}\nAS\nBEGIN\n\t$0\n\n\tRETURN NULL\nEND\n\nGO"
		),
	},
	tvf = {
		desc = "CREATE OR ALTER FUNCTION (inline table-valued)",
		body = named(
			"CREATE OR ALTER FUNCTION dbo.${1:{name:fn_name}}\n(\n\t${2:@id INT}\n)\nRETURNS TABLE\nAS\nRETURN\n(\n\tSELECT $0\n)\n\nGO"
		),
	},
	table = {
		desc = "re-runnable CREATE TABLE with identity key",
		body = named(
			"IF OBJECT_ID(N'dbo.${1:{name:table_name}}', N'U') IS NULL\nBEGIN\n\tCREATE TABLE dbo.$1\n\t(\n"
				.. "\t\tid INT IDENTITY(1,1) NOT NULL,\n\t\t$0\n\n\t\tCONSTRAINT pk_$1 PRIMARY KEY (id)\n\t)\nEND\n\nGO"
		),
	},
	addcol = {
		desc = "re-runnable ALTER TABLE ADD column",
		body = named(
			"IF COL_LENGTH(N'dbo.${1:{name:table_name}}', N'${2:column}') IS NULL\nBEGIN\n\tALTER TABLE dbo.$1\n"
				.. "\t\tADD $2 ${3:INT} ${4:NULL}\nEND\n\nGO$0"
		),
	},

	-- Inside CREATE TABLE --------------------------------------------------
	dcol = {
		desc = "column with a named default (df_)",
		body = named("${1:column} ${2:BIT} NOT NULL CONSTRAINT df_${3:{name:table_name}}_$1 DEFAULT ${4:0},$0"),
	},
	fk = {
		desc = "named foreign key (fk_)",
		body = named(
			"CONSTRAINT fk_${1:{name:table_name}}_${2:other_table}\n\tFOREIGN KEY (${3:other_table_id}) REFERENCES dbo.$2 (${4:id})$0"
		),
	},
	ix = {
		desc = "named index (ix_)",
		body = named("CREATE INDEX ix_${1:{name:table_name}}_${2:column} ON dbo.$1 ($2)$0"),
	},

	-- Statements -----------------------------------------------------------
	sel = { desc = "SELECT TOP n * FROM", body = "SELECT TOP ${1:100} *\nFROM $0" },
	cte = { desc = "WITH ... AS (...) SELECT", body = "WITH ${1:cte} AS\n(\n\t$2\n)\nSELECT *\nFROM $1$0" },
	tmp = {
		desc = "#temp table from a SELECT",
		body = "DROP TABLE IF EXISTS #${1:tmp};\n\nSELECT $2\nINTO #$1\nFROM $0",
	},
	exists = { desc = "IF EXISTS (SELECT 1 ...)", body = "IF EXISTS (SELECT 1 FROM $1 WHERE $2)\nBEGIN\n\t$0\nEND" },
	decl = { desc = "DECLARE @var", body = "DECLARE @${1:name} ${2:INT} = $0;" },
	throw = { desc = "THROW 50001", body = "THROW ${1:50001}, N'$2', 1;$0" },
	tran = {
		desc = "transaction with TRY/CATCH rollback",
		body = "BEGIN TRY\n\tBEGIN TRAN\n\n\t$0\n\n\tCOMMIT\nEND TRY\nBEGIN CATCH\n\tIF @@TRANCOUNT > 0 ROLLBACK;\n\tTHROW;\nEND CATCH",
	},
	try = { desc = "TRY/CATCH", body = "BEGIN TRY\n\t$0\nEND TRY\nBEGIN CATCH\n\tTHROW;\nEND CATCH" },
}

return M
