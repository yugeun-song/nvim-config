-- Neovim with the Korean input feature alone. Every value of the mark goes to $TEST_MARKS, one per line, and every
-- notification to $TEST_MESSAGES.
vim.opt.runtimepath:prepend("/cfg")
vim.opt.swapfile = false

local function append(path, text)
  local file = assert(io.open(path, "a"))

  file:write(text, "\n")
  file:close()
end

function _G.record_mark(change)
  append(assert(os.getenv("TEST_MARKS")), change.new or "")
end

vim.notify = function(message)
  append(assert(os.getenv("TEST_MESSAGES")), (message:gsub("\n", " ")))
end

-- dictwatcheradd() takes Vimscript's own g: only.
vim.cmd([[
  function! RecordMark(dict, key, change)
    call v:lua.record_mark(a:change)
  endfunction
  call dictwatcheradd(g:, "im_state", function("RecordMark"))
]])

local english_engine = os.getenv("TEST_ENGLISH_ENGINE")

if english_engine then
  vim.g.ibus_english_engine = english_engine
end

require("features.editor.korean_input").setup()
require("features.editor.korean_input.indicator").start()
