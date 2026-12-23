local M = {}

M.groups = {
  DbgPanelTitle = { link = "Title" },
  DbgPanelRule = { link = "WinSeparator" },
  DbgAddr = { link = "Constant" },
  DbgValue = { link = "Normal" },
  DbgChanged = { link = "DiagnosticWarn" },
  DbgSymbol = { link = "Function" },
  DbgAscii = { link = "String" },
  DbgKey = { link = "Identifier" },
  DbgWarn = { link = "DiagnosticWarn" },
  DbgError = { link = "DiagnosticError" },
  DbgMuted = { link = "Comment" },
  DbgStack = { link = "DiagnosticWarn" },
  DbgCode = { link = "DiagnosticError" },
  DbgData = { link = "Special" },
  -- The program counter line; CursorLine marks the cursor, not the stop.
  DbgStopLine = { link = "Visual", force = true },
  DbgStopSign = { link = "DiagnosticOk", force = true },
  DbgInlineValue = { link = "NvimDapViewVirtualText", force = false },
  -- nvim-dap-view links it to NonText, too faint for values that are meant to be read.
  NvimDapViewVirtualText = { link = "LspInlayHint", force = true },
}

-- Background only, so syntax colours on the line survive.
local function pc_background()
  for _, source in ipairs({ "DiffAdd", "Visual", "CursorLine" }) do
    local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = source, link = false })

    if ok and hl and hl.bg then
      return hl.bg
    end
  end

  return nil
end

function M.setup_highlights()
  for name, spec in pairs(M.groups) do
    -- default: a colorscheme's own definition wins, and `:hi clear` restores ours.
    vim.api.nvim_set_hl(0, name, spec.force and spec or vim.tbl_extend("force", spec, { default = true }))
  end

  local bg = pc_background()

  vim.api.nvim_set_hl(0, "DbgPcLine", bg and { bg = bg } or { link = "Visual" })
  vim.api.nvim_set_hl(0, "DbgBranchTaken", { link = "DiagnosticOk" })
  vim.api.nvim_set_hl(0, "DbgBranchUnknown", { link = "Comment" })
  -- Dimmed, not hidden: a missing branch reads as "no branch here".
  vim.api.nvim_set_hl(0, "DbgBranchNotTaken", { link = "NonText" })
end

function M.unstyle_window(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end

  for opt, value in pairs({
    winbar = "",
    winhighlight = "",
    signcolumn = "auto",
    wrap = true,
    winfixheight = false,
    winfixbuf = false,
    number = vim.o.number,
    relativenumber = vim.o.relativenumber,
    list = vim.o.list,
  }) do
    pcall(function()
      vim.wo[win][opt] = value
    end)
  end
end

function M.banner(title, width, right)
  width = math.max(24, width or 80)
  local label = ("[ %s ]"):format(title)
  local tail = right and (" " .. right .. " ") or ""
  local room = width - vim.fn.strdisplaywidth(label) - vim.fn.strdisplaywidth(tail) - 2
  local left = math.max(2, math.floor(room / 2))
  local rest = math.max(2, room - left)

  return ("%s%s%s%s"):format(string.rep("─", left), label, string.rep("─", rest), tail)
end

function M.banner_hl(lnum, line, title)
  local s, e = line:find("%[ " .. vim.pesc(title) .. " %]")
  local hls = { { lnum, 0, #line, "DbgPanelRule" } }

  if s then
    hls[#hls + 1] = { lnum, s - 1, e, "DbgPanelTitle" }
  end

  return hls
end

function M.style_window(win, name)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end

  vim.wo[win].list = false
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = true
  vim.wo[win].winfixheight = true
  vim.wo[win].winhighlight = "Normal:NormalFloat,CursorLine:Visual,WinSeparator:WinSeparator"
  if name then
    vim.wo[win].winbar = "%#DbgPanelTitle# " .. name .. " %*"
  end
end

-- string.format pads by bytes and to at most 99; this pads by display cells.
function M.pad(text, width)
  text = tostring(text or "")
  local short = width - vim.fn.strdisplaywidth(text)

  return short > 0 and (text .. string.rep(" ", short)) or text
end

function M.report(lines, title, max_width, min_height)
  local buf = vim.api.nvim_create_buf(false, true)

  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local width = math.min(vim.o.columns - 4, max_width)
  local height = math.min(vim.o.lines - 6, math.max(#lines, min_height))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " " .. title .. " ",
  })

  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, nowait = true })

  return win
end

return M
