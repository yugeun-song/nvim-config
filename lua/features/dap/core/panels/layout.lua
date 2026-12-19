local ui = require("features.dap.core.panels.highlight_groups")
local panel = require("features.dap.core.panels.buffers_and_windows")

local M = {}

M.preset = "auto"

-- Thresholds are in cells, re-measured on every resize, since font size changes `columns` and `lines`.
-- A narrower sidebar cuts the `<symbol + offset>` of kernel register rows.
M.sidebar_min = 44
M.sidebar_max = 110
M.sidebar_share = 0.38
M.min_editor_width = 84
M.min_lines = 20
-- A register panel is only useful when the whole general set fits; stack a
-- second panel only once that holds and rows are left over.
M.primary_rows = 28
M.extra_rows = 14

-- `weight` is the share of the side column when several panels stack. Registers
-- is the one you read continuously and has the most rows, so it takes the most.
local PANELS = {
  { name = "registers", title = "Registers", mod = "features.dap.core.panels.registers", weight = 5 },
  { name = "watch", title = "Watch", mod = "features.dap.core.panels.watch_expressions", weight = 4 },
  { name = "memory", title = "Memory", mod = "features.dap.core.panels.memory", weight = 3 },
  { name = "mappings", title = "Mappings", mod = "features.dap.core.panels.memory_mappings", weight = 2 },
  { name = "session", title = "Target", mod = "features.dap.core.sessions.target_session", weight = 2 },
}

-- An LLDB session gets only the panels that speak plain DAP.
local LLDB_PANELS = { registers = true, memory = true }

-- A window's width and height, nil for the one to keep. Neovim 0.13 sets both with one call and deprecates 0.12's two.
local function set_size(win, width, height)
  if vim.api.nvim_win_resize then
    pcall(vim.api.nvim_win_resize, win, width or -1, height or -1, {})
  elseif width then
    ---@diagnostic disable-next-line: deprecated
    pcall(vim.api.nvim_win_set_width, win, width)
  else
    ---@diagnostic disable-next-line: deprecated
    pcall(vim.api.nvim_win_set_height, win, height)
  end
end

local function ring()
  local ok, dap = pcall(require, "dap")
  local session = ok and dap.session() or nil

  if not (session and require("features.dap.core.sessions.session_profile").is_lldb(session)) then
    return PANELS
  end

  return vim.tbl_filter(function(p)
    return LLDB_PANELS[p.name] == true
  end, PANELS)
end

local MIN_PANEL_ROWS = 5

local index = 1

local function slot(i)
  return "sidebar" .. i
end

local function panel_by_name(name)
  for i, p in ipairs(ring()) do
    if p.name == name then
      return p, i
    end
  end

  return nil, nil
end

local function refresh(p)
  local ok, mod = pcall(require, p.mod)

  if not ok then
    return
  end

  if mod.probe then
    mod.probe()
  elseif mod.refresh then
    mod.refresh()
  elseif mod.render then
    mod.render()
  end
end

local function live_slots()
  local set, list = {}, {}

  for i = 1, #PANELS do
    local win = panel.win(slot(i))

    if win then
      set[win] = true
      list[#list + 1] = win
    end
  end

  return set, list
end

function M.sidebar_size()
  local want = math.floor(vim.o.columns * M.sidebar_share)

  return math.max(M.sidebar_min, math.min(M.sidebar_max, want))
end

function M.wide()
  if M.preset == "wide" then
    return true
  end

  if M.preset == "compact" then
    return false
  end

  return vim.o.columns - M.sidebar_size() >= M.min_editor_width and vim.o.lines >= M.min_lines
end

-- Rows the side column actually gets: the grid minus the bottom panel, status
-- line and tab line. Measured from the live windows when up, estimated otherwise.
local function column_rows()
  local win = panel.win(slot(1))

  if win and vim.api.nvim_win_is_valid(win) then
    local total = 0
    local _, list = live_slots()

    for _, w in ipairs(list) do
      total = total + vim.api.nvim_win_get_height(w)
    end

    if total > 0 then
      return total
    end
  end

  return math.max(0, math.floor(vim.o.lines * 0.66) - 2)
end

-- Cap is 1 by request: the side column carries one panel at full height and
-- everything else lives in the bottom bar. ]p / [p cycle which one it is.
M.side_max = 1

function M.slots()
  if not M.wide() then
    return 0
  end

  local rows = column_rows()
  local by_height = 1 + math.floor((rows - M.primary_rows) / M.extra_rows)
  local by_width = math.floor((vim.o.columns - M.min_editor_width) / M.sidebar_min)

  return math.max(1, math.min(#PANELS, M.side_max, by_height, by_width))
end

function M.describe()
  local n = M.slots()

  return ("%dx%d cells, %s, %d side panel%s"):format(
    vim.o.columns,
    vim.o.lines,
    M.wide() and "wide" or "compact",
    n,
    n == 1 and "" or "s"
  )
end

local function shown_outside(p, own)
  local ok, mod = pcall(require, p.mod)

  if not ok then
    return true
  end

  for _, win in ipairs(vim.fn.win_findbuf(mod.buffer())) do
    if vim.api.nvim_win_is_valid(win) and not own[win] then
      return true
    end
  end

  return false
end

-- Take the first `count` panels from the ring that no other window is showing.
local function selection(count)
  local own = live_slots()
  local out, taken = {}, {}
  local list = ring()
  local i = index

  for _ = 1, #list * 2 do
    if #out >= count then
      break
    end

    local p = list[((i - 1) % #list) + 1]

    if not taken[p.name] and not shown_outside(p, own) then
      taken[p.name] = true
      out[#out + 1] = p
    end

    i = i + 1
  end

  return out
end

local function bind_keys(buf)
  if vim.b[buf].dbg_panel_keys then
    return
  end

  vim.b[buf].dbg_panel_keys = true
  vim.keymap.set("n", "]p", function()
    M.sidebar_cycle(1)
  end, { buffer = buf, nowait = true, desc = "Debug panel: next" })

  vim.keymap.set("n", "[p", function()
    M.sidebar_cycle(-1)
  end, { buffer = buf, nowait = true, desc = "Debug panel: previous" })
end

local shown = {}

local function distribute()
  local _, list = live_slots()

  if #list < 2 then
    return
  end

  local total, weights, sum = 0, {}, 0

  for i, win in ipairs(list) do
    total = total + vim.api.nvim_win_get_height(win)
    local p = shown[i]

    weights[i] = (p and p.weight) or 1
    sum = sum + weights[i]
  end

  local used = 0

  for i = 1, #list - 1 do
    local rows = math.max(MIN_PANEL_ROWS, math.floor(total * weights[i] / sum))

    rows = math.min(rows, total - used - MIN_PANEL_ROWS * (#list - i))
    if rows < MIN_PANEL_ROWS then
      rows = MIN_PANEL_ROWS
    end

    set_size(list[i], nil, rows)
    used = used + rows
  end
end

function M.sidebar_close()
  for i = 1, #PANELS do
    local win = panel.win(slot(i))

    if win and #vim.api.nvim_list_wins() > 1 then
      pcall(vim.api.nvim_win_close, win, true)
    end

    panel.set_win(slot(i), nil)
  end
end

local opening = false

function M.sidebar_open()
  -- Opening the column moves buffers into windows, which fires the autocmds
  -- that ask for a rebuild; without this guard the two feed each other forever.
  if opening then
    return
  end

  opening = true
  local ok, err = pcall(M.sidebar_open_unguarded)

  opening = false
  if not ok then
    error(err)
  end
end

function M.sidebar_open_unguarded()
  local count = M.slots()

  if count == 0 then
    M.sidebar_close()

    return
  end

  local chosen = selection(count)

  if #chosen == 0 then
    M.sidebar_close()

    return
  end

  local prev = vim.api.nvim_get_current_win()

  if not panel.win(slot(1)) then
    vim.cmd("topleft vertical " .. M.sidebar_size() .. "vsplit")
    vim.cmd("wincmd L")
    panel.set_win(slot(1), vim.api.nvim_get_current_win())
  end

  for i = 2, #chosen do
    if not panel.win(slot(i)) then
      local above = panel.win(slot(i - 1))

      if not above then
        break
      end

      vim.api.nvim_set_current_win(above)
      vim.cmd("belowright split")
      panel.set_win(slot(i), vim.api.nvim_get_current_win())
    end
  end

  for i = #chosen + 1, #PANELS do
    local win = panel.win(slot(i))

    if win then
      pcall(vim.api.nvim_win_close, win, true)
    end

    panel.set_win(slot(i), nil)
  end

  shown = {}
  for i, p in ipairs(chosen) do
    local win = panel.win(slot(i))

    if win then
      shown[i] = p
      local buf = require(p.mod).buffer()

      pcall(vim.api.nvim_win_set_buf, win, buf)
      vim.w[win].dbg_owned = "sidebar"
      ui.style_window(win, p.title .. (i == 1 and "   ]p / [p to switch" or ""))
      vim.wo[win].winfixwidth = true
      bind_keys(buf)
      refresh(p)
    end
  end

  distribute()
  -- dap-view resizes its own window when a new one appears, which reflows the
  -- column; settle the shares again once that has happened.
  vim.schedule(M.resize)
  if vim.api.nvim_win_is_valid(prev) then
    pcall(vim.api.nvim_set_current_win, prev)
  end
end

-- dap-view reports a closed window or a missing section by vim.notify, not an error: ask first.
local function dapview_has(section)
  local ok, state = pcall(require, "dap-view.state")
  local okc, setup = pcall(require, "dap-view.setup")
  local cfg = okc and setup.config or nil

  return ok
    and state.winnr ~= nil
    and vim.api.nvim_win_is_valid(state.winnr)
    and state.bufnr ~= nil
    and vim.api.nvim_buf_is_valid(state.bufnr)
    and cfg ~= nil
    and cfg.winbar ~= nil
    and vim.tbl_contains(cfg.winbar.sections or {}, section)
end

-- With no line table, disassembly is the nearest thing to following the pc.
-- The console is left alone when visible: gdb echoes there and you type in it.
function M.show_disassembly()
  local ok, state = pcall(require, "dap-view.state")

  if not ok or not dapview_has("disassembly") then
    return
  end

  local current = state.current_section

  if current == "repl" or current == "console" or current == "disassembly" then
    return
  end

  pcall(function()
    require("dap-view").show_view("disassembly")
  end)
end

function M.sidebar_cycle(delta)
  index = ((index - 1 + (delta or 1)) % #ring()) + 1
  M.sidebar_open()
end

-- Called when a panel turns up in a window the sidebar does not own; rebuild
-- around whatever is still free.
function M.sidebar_next_free()
  M.sidebar_open()
end

function M.focus(name)
  local p, idx = panel_by_name(name)

  if not p then
    return
  end

  local _, list = live_slots()

  for _, win in ipairs(list) do
    if vim.api.nvim_win_get_buf(win) == require(p.mod).buffer() then
      vim.api.nvim_set_current_win(win)

      return
    end
  end

  if #list > 0 then
    index = idx or index
    M.sidebar_open()
    local win = panel.win(slot(1))

    if win then
      vim.api.nvim_set_current_win(win)

      return
    end
  end

  local ok = dapview_has(name) and pcall(function()
    require("dap-view").jump_to_view(name)
  end)

  if not ok then
    require(p.mod).open()
  end
end

function M.pick()
  vim.ui.select(ring(), {
    prompt = "Show panel",
    format_item = function(p)
      return p.title
    end,
  }, function(p)
    if p then
      M.focus(p.name)
    end
  end)
end

function M.apply()
  if M.wide() then
    M.sidebar_open()
  else
    M.sidebar_close()
  end

  M.fit()
end

-- Sizing only, so it is cheap enough to run whenever a window appears or the
-- target stops, which is when dap-view reflows the column out from under us.
function M.resize()
  local win = panel.win(slot(1))

  if win then
    set_size(win, M.sidebar_size(), nil)
  end

  distribute()
  pcall(function()
    require("dap-view.options.winbar").refresh_winbar()
  end)
end

function M.fit()
  M.resize()
  if not require("dap").session() then
    return
  end

  -- ring(): LLDB gets only the panels that speak plain DAP.
  for _, p in ipairs(ring()) do
    local ok, mod = pcall(require, p.mod)

    if ok and #vim.fn.win_findbuf(mod.buffer()) > 0 then
      refresh(p)
    end
  end
end

local restore = nil

local function is_debug_buf(buf)
  return vim.api.nvim_buf_is_valid(buf) and panel.is_debug_ft(vim.bo[buf].filetype)
end

local function debug_windows()
  local out = {}

  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if is_debug_buf(vim.api.nvim_win_get_buf(win)) then
      out[#out + 1] = win
    end
  end

  return out
end

-- Snapshot of the layout from before the session, for :DbgClose to restore.
function M.snapshot()
  -- Once the debug windows are gone, the saved layout is stale.
  if restore and #debug_windows() > 0 then
    return
  end

  local kept = 0

  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if not is_debug_buf(vim.api.nvim_win_get_buf(win)) then
      kept = kept + 1
    end
  end

  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  local listed = {}

  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[b].buflisted then
      listed[b] = true
    end
  end

  restore = {
    tab = vim.api.nvim_get_current_tabpage(),
    sizes = vim.fn.winrestcmd(),
    count = kept,
    win = win,
    buf = not is_debug_buf(buf) and buf or nil,
    listed = listed,
  }
end

local function holds_breakpoints(buf)
  local ok, bps = pcall(function()
    return require("dap.breakpoints").get(buf)
  end)

  return ok and bps[buf] ~= nil and #bps[buf] > 0
end

-- A buffer listed between sessions is the user's: :DbgClose keeps it.
vim.api.nvim_create_autocmd("BufAdd", {
  group = vim.api.nvim_create_augroup("dbg_layout_listed", { clear = true }),
  callback = function(ev)
    local dap = package.loaded["dap"]

    if restore and not (dap and next(dap.sessions())) then
      restore.listed[ev.buf] = true
    end
  end,
  desc = "Keep buffers opened between debug sessions out of :DbgClose's cleanup",
})

-- The debugger lists whatever source it jumped into, which is how a glibc
-- header ends up in the tabline; drop what it brought in and nobody touched.
local function drop_borrowed(listed)
  if not listed then
    return
  end

  local candidates, survivors = {}, 0

  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buflisted then
      local borrowed = not listed[buf]
        and not vim.bo[buf].modified
        and vim.bo[buf].buftype == ""
        and #vim.fn.win_findbuf(buf) == 0
        and not holds_breakpoints(buf)

      if borrowed then
        candidates[#candidates + 1] = buf
      else
        survivors = survivors + 1
      end
    end
  end

  for _, buf in ipairs(candidates) do
    if survivors == 0 and buf == candidates[#candidates] then
      break
    end

    pcall(vim.api.nvim_buf_delete, buf, { force = false })
  end
end

-- Where the debugger may show source; otherwise nvim-dap falls back to the previous window, a winfixbuf panel
-- when stepping from the console, and E1513 inside its coroutine drops the step.
function M.source_window()
  local function usable(win)
    if not (win and vim.api.nvim_win_is_valid(win)) then
      return false
    end

    local ok, fixed = pcall(function()
      return vim.wo[win].winfixbuf
    end)

    if ok and fixed then
      return false
    end

    local buf = vim.api.nvim_win_get_buf(win)

    return not is_debug_buf(buf) and vim.bo[buf].buftype == ""
  end

  if restore and usable(restore.win) then
    return restore.win
  end

  local current = vim.api.nvim_get_current_win()

  if usable(current) then
    return current
  end

  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if usable(win) then
      return win
    end
  end

  -- From the start screen no window holds a file; take that window over rather
  -- than splitting beside it.
  local START = {
    snacks_dashboard = true,
    alpha = true,
    dashboard = true,
    starter = true,
    ministarter = true,
    startify = true,
  }

  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative == "" then
      local ok, fixed = pcall(function()
        return vim.wo[win].winfixbuf
      end)

      local buf = vim.api.nvim_win_get_buf(win)

      if not (ok and fixed) and not is_debug_buf(buf) and START[vim.bo[buf].filetype] then
        return win
      end
    end
  end

  return nil
end

-- True while the editor window is showing the graph rather than a file.
local function cfg_tab_showing()
  local ok, cfg = pcall(require, "features.dap.core.panels.control_flow_graph")

  if not ok then
    return false
  end

  local host = cfg.host()

  return host ~= nil and panel.key_of(vim.api.nvim_win_get_buf(host)) == "cfg"
end

function M.jump(bufnr, line, column)
  local win = M.source_window()

  if not win then
    -- With the graph up, stepping only updates it; taking its window back would
    -- mean switching back by hand after every step.
    if cfg_tab_showing() then
      -- Remember where the source would have gone so the file tab lands on it.
      M.pending_jump = { buf = bufnr, line = line, column = column }

      return
    end

    local prev = vim.api.nvim_get_current_win()

    vim.cmd("topleft split")
    win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_is_valid(prev) then
      pcall(vim.api.nvim_set_current_win, prev)
    end
  end

  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end

  pcall(vim.api.nvim_win_set_buf, win, bufnr)
  pcall(vim.api.nvim_win_set_cursor, win, { line, math.max(0, (column or 1) - 1) })
  pcall(vim.api.nvim_win_call, win, function()
    vim.cmd("normal! zz")
  end)
end

function M.enter()
  -- Every session starts with Registers on the right; ]p / [p move from there.
  index = 1
  M.snapshot()
  M.apply()
end

-- Gives a window back the file the graph took (w:dbg_cfg_prev) and says whether it was one: the graph has a
-- dbg- filetype in an ordinary window, and closing that window loses the source view.
local function release_cfg_host(win)
  local prev = vim.w[win].dbg_cfg_prev

  vim.w[win].dbg_cfg_prev = nil
  if not (prev and vim.api.nvim_buf_is_valid(prev)) then
    return false
  end

  -- Only a real file goes back: the marker holds a panel when the graph was
  -- opened over one, and restoring that pins a debugger buffer in the window.
  if is_debug_buf(prev) then
    return false
  end

  return (pcall(vim.api.nvim_win_set_buf, win, prev))
end

-- Rebuild the windows without touching the session: gdb, breakpoints and panel
-- contents stay.
function M.rebuild()
  local ok, dap = pcall(require, "dap")
  local session = ok and dap.session() or nil

  -- Close what the debugger owns, leaving the user's own windows alone.
  M.sidebar_close()
  pcall(function()
    require("dap-view").close()
  end)

  for _, win in ipairs(debug_windows()) do
    if vim.api.nvim_win_is_valid(win) and not release_cfg_host(win) then
      if #vim.api.nvim_list_wins() > 1 then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end

  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.w[win].dbg_cfg_prev ~= nil then
      vim.w[win].dbg_cfg_prev = nil
    end
  end

  -- An empty unnamed buffer left over from a closed window is not a source
  -- window; drop it so the layout does not build around it.
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and #vim.api.nvim_list_wins() > 1 then
      local buf = vim.api.nvim_win_get_buf(win)

      if
        vim.api.nvim_buf_get_name(buf) == ""
        and vim.bo[buf].buftype == ""
        and not vim.bo[buf].modified
        and vim.api.nvim_buf_line_count(buf) <= 1
        and (vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or "") == ""
      then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end

  -- One window always survives, so give the last one a file back; otherwise the
  -- layout builds around a leftover panel with nowhere to show source.
  local left = vim.api.nvim_list_wins()

  if #left == 1 and is_debug_buf(vim.api.nvim_win_get_buf(left[1])) then
    local win = left[1]

    ui.unstyle_window(win)
    local target
    local frame = session and session.current_frame

    if frame and frame.source and frame.source.path then
      target = vim.fn.bufadd(frame.source.path)
      pcall(vim.fn.bufload, target)
    end

    if not (target and vim.api.nvim_buf_is_valid(target)) then
      target = vim.api.nvim_create_buf(true, false)
    end

    pcall(vim.api.nvim_win_set_buf, win, target)
  end

  if not session then
    require("features.dap.core.sessions.notifications").info("Windows reset. No debug session is running.")

    return
  end

  index = 1
  pcall(function()
    require("dap-view").open()
  end)

  M.apply()
  M.resize()
  for _, p in ipairs(ring()) do
    refresh(p)
  end

  local frame = session.current_frame

  if frame and frame.source and frame.source.path and frame.line then
    local bufnr = vim.fn.bufadd(frame.source.path)

    pcall(vim.fn.bufload, bufnr)
    M.jump(bufnr, frame.line, frame.column)
  end

  require("features.dap.core.sessions.notifications").info(
    "Windows reset. The session, breakpoints and gdb state are untouched."
  )
end

-- Close the gdb panels but not dap-view: a managed session must not inherit
-- windows a gdb session or DbgLayout left up. The snapshot stays for :DbgClose.
function M.drop_panels()
  M.sidebar_close()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local ft = vim.bo[vim.api.nvim_win_get_buf(win)].filetype

      if type(ft) == "string" and ft:match("^dbg%-") then
        -- No count guard here: restoring a file never removes a window, and gating
        -- it left the graph on screen when it was the last window.
        if not release_cfg_host(win) and #vim.api.nvim_list_wins() > 1 then
          pcall(vim.api.nvim_win_close, win, true)
        end
      end
    end
  end
end

function M.leave()
  M.sidebar_close()
  pcall(function()
    require("dap-view").close()
  end)

  pcall(function()
    -- "toggle" closes the window but keeps the buffer; a plain close deletes it
    -- and the console history with it.
    require("dap").repl.close({ mode = "toggle" })
  end)

  for _, win in ipairs(debug_windows()) do
    if vim.api.nvim_win_is_valid(win) and not release_cfg_host(win) then
      if #vim.api.nvim_list_wins() > 1 then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
  end

  local saved = restore

  restore = nil
  if not saved then
    return
  end

  if saved.tab == vim.api.nvim_get_current_tabpage() then
    if #vim.api.nvim_list_wins() == saved.count then
      pcall(vim.api.nvim_command, saved.sizes)
    end

    if saved.win and vim.api.nvim_win_is_valid(saved.win) then
      pcall(vim.api.nvim_set_current_win, saved.win)
      if saved.buf and vim.api.nvim_buf_is_valid(saved.buf) then
        pcall(vim.api.nvim_win_set_buf, saved.win, saved.buf)
      end
    end
  end

  drop_borrowed(saved.listed)
end

-- Panels are winfixbuf, so bufferline's keys raise E1513 from inside one. Move
-- to a window that can take a buffer first.
function M.unfix_for_buffer_switch()
  local ok, fixed = pcall(function()
    return vim.wo.winfixbuf
  end)

  if not (ok and fixed) then
    return
  end

  local target = M.source_window()

  if target and vim.api.nvim_win_is_valid(target) then
    pcall(vim.api.nvim_set_current_win, target)

    return
  end

  -- No editor window at all: make one rather than letting the key fail.
  local prev = vim.api.nvim_get_current_win()

  pcall(vim.api.nvim_command, "topleft split")
  if vim.api.nvim_get_current_win() == prev then
    return
  end

  pcall(function()
    vim.wo.winfixbuf = false
  end)
end

-- Applies a jump that was skipped while the graph had the window.
vim.api.nvim_create_autocmd("BufWinEnter", {
  group = vim.api.nvim_create_augroup("dbg_layout_jump", { clear = true }),
  callback = function(ev)
    local p = M.pending_jump

    if not p or ev.buf ~= p.buf then
      return
    end

    M.pending_jump = nil
    local win = vim.fn.bufwinid(ev.buf)

    if win == -1 then
      return
    end

    pcall(vim.api.nvim_win_set_cursor, win, { p.line, math.max(0, (p.column or 1) - 1) })
    pcall(vim.api.nvim_win_call, win, function()
      vim.cmd("normal! zz")
    end)
  end,
})

return M
