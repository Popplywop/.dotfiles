-- SQL Server: connections, running queries and completion, in lua/sql.lua
-- and lua/sql_complete.lua (no plugins; needs sqlcmd on PATH).
--
-- Connections and SQL folders live in a machine-local lua/db_local.lua in
-- the live config directory (%LOCALAPPDATA%\nvim\lua, not in .dotfiles):
--   vim.g.dbs = {
--     { name = "dev", url = "sqlserver://DEVSQL01/AppDb" },     -- Windows auth
--     { name = "app", url = "sqlserver://appuser@SQL02/AppDb" }, -- SQL login
--   }
--   vim.g.sql_dirs = { "~/SQL" } -- searched by <leader>fs
pcall(require, "db_local")

local sql = require("sql")
sql.setup()

local map = function(lhs, rhs, desc)
	vim.keymap.set("n", lhs, rhs, { desc = desc })
end
-- The pick is remembered per file and reapplied when the file next opens.
map("<leader>B", function()
	sql.pick_connection()
end, "pick connection for buffer")
map("<leader>b", function()
	sql.pick_database()
end, "switch database")
map("<leader>rc", sql.close_results, "close query results")
map("<leader>ro", sql.reopen_results, "reopen query results")
map("<leader>rx", function()
	sql.cancel()
end, "cancel running query")
map("<leader>fs", sql.find_file, "find .sql file (vim.g.sql_dirs)")
-- <leader>s / <leader>S (run statement / buffer / selection), gd and K are
-- set for SQL buffers in after/ftplugin/sql.lua.
