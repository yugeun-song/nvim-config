-- Blood has no formatter. Its style is what its own Neovim files set (editors/nvim of its repository, v0.0.30, MIT:
-- THIRD-PARTY-NOTICES): four spaces, // comments, and its indentation.
local indentation = require("features.lang.blood.indentation")

vim.bo.shiftwidth = 4
vim.bo.expandtab = true
-- With `//` alone, `gq` would turn all but the first line of a `///` comment into `//` comments.
vim.bo.comments = ":///,://"
vim.bo.commentstring = "// %s"
vim.bo.indentexpr = "v:lua.require'features.lang.blood.indentation'.get(v:lnum)"

-- A line moves to its place as soon as its start shows what it is: at a bracket, at the first letter of a `.method`,
-- and at the space after a word or operator that goes on with the line above.
local keys = { "0{", "0}", "0)", "0]", "!^F", "o", "O", "0=if ", "0=else ", "0=catch " }

for _, words in ipairs({ indentation.joins, indentation.clauses }) do
  for word in pairs(words) do
    table.insert(keys, "0=" .. word .. " ")
  end
end

for letter in ("_abcdefghijklmnopqrstuvwxyz"):gmatch(".") do
  table.insert(keys, "0=." .. letter)
end

vim.bo.indentkeys = table.concat(keys, ",")
vim.b.undo_ftplugin = "setlocal shiftwidth< expandtab< comments< commentstring< indentexpr< indentkeys<"
