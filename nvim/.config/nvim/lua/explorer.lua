-- Module is named "explorer", not "oil": a lua/oil.lua here shadows
-- oil.nvim's own module on the runtimepath, so `require("oil")` below would
-- re-enter this file instead of the plugin.
-- Icons first: oil's icon column (on by default) uses mini.icons when it is
-- set up, and is blank without it.
require("mini.icons").setup()

require("oil").setup({
	view_options = {
		show_hidden = true,
		delete_to_trash = true,
	},
})

vim.keymap.set("n", "-", "<cmd>Oil<CR>", { silent = true, desc = "Open parent directory" })
