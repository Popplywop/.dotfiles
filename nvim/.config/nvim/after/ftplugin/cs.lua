-- C# uses 4-space indents (the .NET default) instead of the global 2 in
-- lua/options.lua. LSP formatting sends these as tabSize/insertSpaces, so
-- Roslyn's format on save (lua/formatting.lua) indents with 4 as well,
-- unless an .editorconfig in the project says otherwise.
vim.bo.tabstop = 4
vim.bo.shiftwidth = 4
vim.bo.expandtab = true
