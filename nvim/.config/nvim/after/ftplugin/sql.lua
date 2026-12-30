-- The built-in SQL ftplugin sets omnifunc=sqlcomplete#Complete, which needs
-- the dbext plugin and errors on every keystroke under 'autocomplete'
-- (lua/completion.lua puts the omnifunc in 'complete'). Replace it here, after
-- the built-in ftplugin has run, with lua/sql_complete.lua: live table and
-- column names when the buffer has a connection, keywords otherwise.
vim.bo.omnifunc = "v:lua.require'sql_complete'.omnifunc"

-- Run the statement under the cursor (up to blank lines or GO), the whole
-- buffer, or the visual selection, against the buffer's connection (picked
-- first if it has none). Results open in a float: q or <leader>rc closes it,
-- <leader>ro brings it back. Errors also mark their lines as diagnostics.
local sql = require("sql")
vim.keymap.set("n", "<leader>s", sql.run_statement, { buffer = true, desc = "run query (statement)" })
vim.keymap.set("n", "<leader>S", sql.run_buffer, { buffer = true, desc = "run query (buffer)" })
vim.keymap.set("x", "<leader>S", sql.run_selection, { buffer = true, desc = "run query (selection)" })

-- gd opens a procedure/view/function's source, K describes the object under
-- the cursor (columns, parameters, indexes, foreign keys).
vim.keymap.set("n", "gd", sql.goto_definition, { buffer = true, desc = "go to object source (SQL)" })
vim.keymap.set("n", "K", sql.describe, { buffer = true, desc = "describe object (SQL)" })
