local M = {}

local uv = vim.uv

local config = {
  enabled = false,
  timeout = 1600,
  maxkeys = 5,
  separator = "   ",
  pad_x = 3,
  margin_right = 2,
  margin_bottom = 2,
  zindex = 250,
  border = "rounded",
  per_key_window = false,
  per_key_gap = 1,
  excluded_modes = { "t" },
  hide_cmdtypes = { "@", "-" },
  color_sources = {
    "String",
    "Function",
    "Keyword",
    "Type",
    "Number",
    "Constant",
    "Special",
    "Identifier",
    "DiagnosticInfo",
    "DiagnosticWarn",
  },
  bold = true,
  im_indicator = true,
}

local MOD_NAME = {
  C = "Ctrl",
  A = "Alt",
  M = "Alt",
  S = "Shift",
  D = "Cmd",
  T = "Ctrl+Alt",
}

local SPECIAL_LABEL = {
  Esc = "Esc",
  CR = "Enter",
  Enter = "Enter",
  Tab = "Tab",
  BS = "Back",
  Space = "Space",
  Up = "↑",
  Down = "↓",
  Left = "←",
  Right = "→",
  Del = "Del",
  Home = "Home",
  End = "End",
  PageUp = "PgUp",
  PageDown = "PgDn",
  Insert = "Ins",
  F1 = "F1",
  F2 = "F2",
  F3 = "F3",
  F4 = "F4",
  F5 = "F5",
  F6 = "F6",
  F7 = "F7",
  F8 = "F8",
  F9 = "F9",
  F10 = "F10",
  F11 = "F11",
  F12 = "F12",
}

local state = {
  ns = nil,
  buf = nil,
  win = nil,
  per_bufs = {},
  per_wins = {},
  keys = {},
  ---@type uv.uv_timer_t?
  timer = nil,
  last_color = 0,
  esc_pending = false,
  ---@type uv.uv_timer_t?
  esc_timer = nil,
}

local color_count = 0

local function parse_key(seq)
  local mods = {}
  local main = seq

  if seq:sub(1, 1) == "<" and seq:sub(-1) == ">" then
    local inner = seq:sub(2, -2)

    while true do
      local m, rest = inner:match("^([CASMD])%-(.+)$")

      if not m then
        break
      end

      table.insert(mods, m)
      inner = rest
    end

    main = inner
  end

  main = SPECIAL_LABEL[main] or main
  if #main == 1 then
    main = main:upper()
  end

  return mods, main
end

local function build_label(mods, main)
  if #mods == 0 then
    return main
  end

  local parts = {}

  for _, m in ipairs(mods) do
    table.insert(parts, MOD_NAME[m] or m)
  end

  return table.concat(parts, " + ") .. " + " .. main
end

local MODIFIER_PATTERNS = {
  { "Shift", "Shift" },
  { "Control", "Ctrl" },
  { "Alt", "Alt" },
  { "Super", "Super" },
  { "Meta", "Meta" },
  { "Hyper", "Hyper" },
}

local function standalone_modifier(main)
  for _, pair in ipairs(MODIFIER_PATTERNS) do
    if main:find(pair[1]) then
      return pair[2]
    end
  end

  return nil
end

local function is_internal_keycode(s)
  if #s <= 1 then
    return false
  end

  for i = 1, #s do
    local b = s:byte(i)

    if b < 0x61 or b > 0x7A then
      return false
    end
  end

  return true
end

local function pick_color()
  if color_count <= 1 then
    return 1
  end

  local idx = math.random(color_count)

  if idx == state.last_color then
    idx = (idx % color_count) + 1
  end

  state.last_color = idx

  return idx
end

local function stop_timer()
  if state.timer then
    state.timer:stop()
  end
end

local function arm_timer()
  state.timer = state.timer or assert(uv.new_timer())
  state.timer:stop()
  state.timer:start(
    config.timeout,
    0,
    vim.schedule_wrap(function()
      M._wipe()
    end)
  )
end

-- The shown keys leave the buffer before it goes, so no line of them outlives the float.
local function clear_and_delete(buf)
  if buf and vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_set_lines, buf, 0, -1, false, {})
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

local function close_per_key_windows()
  for _, w in ipairs(state.per_wins) do
    if vim.api.nvim_win_is_valid(w) then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end

  for _, b in ipairs(state.per_bufs) do
    clear_and_delete(b)
  end

  state.per_wins = {}
  state.per_bufs = {}
end

local function close_window()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    pcall(vim.api.nvim_win_close, state.win, true)
  end

  clear_and_delete(state.buf)

  state.win = nil
  state.buf = nil
  close_per_key_windows()
end

local function cancel_esc_timer()
  if state.esc_timer then
    state.esc_timer:stop()
  end
end

-- Every reference to a shown key is dropped in place, not left in a replaced table until the collector runs.
-- Lua strings cannot be overwritten; dropping them at once is as close as Lua gets.
function M._wipe()
  for i = #state.keys, 1, -1 do
    state.keys[i].label = nil
    state.keys[i] = nil
  end

  state.esc_pending = false
  cancel_esc_timer()
  close_window()
  stop_timer()
end

local function ensure_buf()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return
  end

  state.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[state.buf].bufhidden = "wipe"
end

local function place_window(inner_w)
  local inner_h = 1
  local outer_w = inner_w + 2
  local outer_h = inner_h + 2
  local col = math.max(0, vim.o.columns - config.margin_right - outer_w)
  local row = math.max(0, vim.o.lines - config.margin_bottom - outer_h)

  if state.win and vim.api.nvim_win_is_valid(state.win) then
    pcall(vim.api.nvim_win_set_config, state.win, {
      relative = "editor",
      row = row,
      col = col,
      width = inner_w,
      height = inner_h,
    })
  else
    ensure_buf()
    state.win = vim.api.nvim_open_win(state.buf, false, {
      relative = "editor",
      row = row,
      col = col,
      width = inner_w,
      height = inner_h,
      focusable = false,
      style = "minimal",
      border = config.border,
      noautocmd = true,
      zindex = config.zindex,
    })

    pcall(
      vim.api.nvim_set_option_value,
      "winhighlight",
      "NormalFloat:ChKeysCap,FloatBorder:ChKeysCapBorder",
      { win = state.win }
    )
  end
end

local function render_per_key()
  local n = #state.keys

  if n == 0 then
    close_per_key_windows()

    return
  end

  local pad = string.rep(" ", config.pad_x)
  local outer_h = 3
  local row = math.max(0, vim.o.lines - config.margin_bottom - outer_h)
  local col_cursor = vim.o.columns - config.margin_right
  local slot = 0

  for i = n, 1, -1 do
    local k = state.keys[i]
    local label = k.label
    local has_indicator = i == n and config.im_indicator and vim.g.im_state == "한"

    if has_indicator then
      label = label .. " 한"
    end

    local text = pad .. label .. pad
    local inner_w = vim.fn.strdisplaywidth(text)

    if inner_w < 3 then
      inner_w = 3
    end

    local outer_w = inner_w + 2

    col_cursor = col_cursor - outer_w
    if col_cursor < 0 then
      break
    end

    slot = slot + 1
    local buf = state.per_bufs[slot]
    local win = state.per_wins[slot]
    local buf_valid = buf and vim.api.nvim_buf_is_valid(buf)
    local win_valid = win and vim.api.nvim_win_is_valid(win)

    if not buf_valid then
      buf = vim.api.nvim_create_buf(false, true)
      vim.bo[buf].bufhidden = "wipe"
      state.per_bufs[slot] = buf
    end

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, state.ns, 0, -1)

    if win_valid then
      pcall(vim.api.nvim_win_set_config, win, {
        relative = "editor",
        row = row,
        col = col_cursor,
        width = inner_w,
        height = 1,
      })
    else
      local ok, w = pcall(vim.api.nvim_open_win, buf, false, {
        relative = "editor",
        row = row,
        col = col_cursor,
        width = inner_w,
        height = 1,
        focusable = false,
        style = "minimal",
        border = config.border,
        noautocmd = true,
        zindex = config.zindex,
      })

      if not ok then
        break
      end

      win = w
      state.per_wins[slot] = win
      pcall(
        vim.api.nvim_set_option_value,
        "winhighlight",
        "NormalFloat:ChKeysCap,FloatBorder:ChKeysCapBorder",
        { win = win }
      )
    end

    pcall(vim.api.nvim_buf_set_extmark, buf, state.ns, 0, config.pad_x, {
      end_row = 0,
      end_col = config.pad_x + #k.label,
      hl_group = "ChKeysColor" .. k.color,
      priority = 200,
    })

    if has_indicator then
      local ind_start = config.pad_x + #k.label

      pcall(vim.api.nvim_buf_set_extmark, buf, state.ns, 0, ind_start, {
        end_row = 0,
        end_col = ind_start + #" 한",
        hl_group = "ChKeysMod",
        priority = 100,
      })
    end

    col_cursor = col_cursor - config.per_key_gap
  end

  for j = slot + 1, #state.per_wins do
    local w = state.per_wins[j]

    if w and vim.api.nvim_win_is_valid(w) then
      pcall(vim.api.nvim_win_close, w, true)
    end

    local b = state.per_bufs[j]

    clear_and_delete(b)

    state.per_wins[j] = nil
    state.per_bufs[j] = nil
  end
end

local function render()
  if config.per_key_window then
    if #state.keys == 0 then
      close_per_key_windows()
    else
      render_per_key()
    end

    return
  end

  if #state.keys == 0 then
    close_window()

    return
  end

  ensure_buf()

  local labels, spans = {}, {}
  local pos = 0

  for i, k in ipairs(state.keys) do
    if i > 1 then
      pos = pos + #config.separator
    end

    local s = pos

    pos = pos + #k.label
    table.insert(labels, k.label)
    table.insert(spans, { s = s, e = pos, color = k.color })
  end

  local text = table.concat(labels, config.separator)
  local pad = string.rep(" ", config.pad_x)

  local indicator = ""

  if config.im_indicator and vim.g.im_state == "한" then
    indicator = " 한"
  end

  local indicator_bytes = #indicator

  local line = pad .. text .. indicator .. pad

  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, { line })
  vim.bo[state.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(state.buf, state.ns, 0, -1)

  local off = config.pad_x

  for _, sp in ipairs(spans) do
    pcall(vim.api.nvim_buf_set_extmark, state.buf, state.ns, 0, off + sp.s, {
      end_row = 0,
      end_col = off + sp.e,
      hl_group = "ChKeysColor" .. sp.color,
      priority = 200,
    })
  end

  if indicator_bytes > 0 then
    local ind_start = config.pad_x + #text

    pcall(vim.api.nvim_buf_set_extmark, state.buf, state.ns, 0, ind_start, {
      end_row = 0,
      end_col = ind_start + indicator_bytes,
      hl_group = "ChKeysMod",
      priority = 100,
    })
  end

  local inner_w = vim.fn.strdisplaywidth(line)

  if inner_w < 3 then
    inner_w = 3
  end

  place_window(inner_w)
end

local function push_key(label)
  table.insert(state.keys, { label = label, color = pick_color() })
  while #state.keys > config.maxkeys do
    table.remove(state.keys, 1)
  end

  render()
  arm_timer()
end

local function mode_excluded()
  local m = vim.api.nvim_get_mode().mode:sub(1, 1)

  for _, x in ipairs(config.excluded_modes) do
    if m == x then
      return true
    end
  end

  return false
end

local function should_skip(seq)
  if seq == "" then
    return true
  end

  if seq:match("Mouse") then
    return true
  end

  if seq:match("^<Scroll") then
    return true
  end

  if seq:match("^<Cursor") then
    return true
  end

  if seq:match("^<Drag") then
    return true
  end

  if seq:match("^<Focus") then
    return true
  end

  return false
end

local ESC_MERGE_MS = 50

local function on_key(_, typed)
  if not config.enabled then
    return
  end

  if not typed or typed == "" then
    return
  end

  if mode_excluded() or vim.list_contains(config.hide_cmdtypes, vim.fn.getcmdtype()) then
    return
  end

  if vim.bo.buftype == "prompt" or vim.bo.filetype == "snacks_input" then
    return
  end

  local seq = vim.fn.keytrans(typed)

  if should_skip(seq) then
    return
  end

  if seq == "<Esc>" then
    if state.esc_pending then
      cancel_esc_timer()
      vim.schedule(function()
        push_key("Esc")
      end)
    end

    state.esc_pending = true
    state.esc_timer = state.esc_timer or assert(uv.new_timer())
    state.esc_timer:stop()
    state.esc_timer:start(
      ESC_MERGE_MS,
      0,
      vim.schedule_wrap(function()
        state.esc_pending = false
        push_key("Esc")
      end)
    )

    return
  end

  local alt_prefix = state.esc_pending

  if alt_prefix then
    state.esc_pending = false
    cancel_esc_timer()
  end

  vim.schedule(function()
    if not config.enabled then
      return
    end

    local mods, main = parse_key(seq)

    local mod_label = standalone_modifier(main)

    if mod_label then
      push_key(mod_label)

      return
    end

    if alt_prefix and not vim.tbl_contains(mods, "A") and not vim.tbl_contains(mods, "M") then
      table.insert(mods, 1, "A")
    end

    if is_internal_keycode(main) then
      if #mods > 0 then
        local parts = {}

        for _, m in ipairs(mods) do
          table.insert(parts, MOD_NAME[m] or m)
        end

        push_key(table.concat(parts, " + "))
      end

      return
    end

    push_key(build_label(mods, main))
  end)
end

-- From 0.13 on, vim.on_key() hears no key that getchar() or getcharstr() takes, and which-key and flash read theirs
-- so. While ChKeys is on, what these two return is shown as well.
local KEY_READERS = vim.fn.has("nvim-0.13") == 1 and { "getchar", "getcharstr" } or {}

local original_readers = {}

local function watch_key_readers()
  for _, name in ipairs(KEY_READERS) do
    if not original_readers[name] then
      local read = vim.fn[name]

      original_readers[name] = read
      vim.fn[name] = function(...)
        local key = read(...)
        local typed = type(key) == "number" and (key > 0 and vim.fn.nr2char(key) or "") or key

        -- With 1 they only look whether a key waits; a macro's keys were not typed.
        if (...) ~= 1 and vim.fn.reg_executing() == "" then
          on_key(nil, typed)
        end

        return key
      end
    end
  end
end

local function leave_key_readers()
  for name, read in pairs(original_readers) do
    vim.fn[name] = read
  end

  original_readers = {}
end

local function get_fg(name)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })

  if ok and hl and hl.fg then
    return hl.fg
  end

  return nil
end

local function setup_highlights()
  vim.api.nvim_set_hl(0, "ChKeysCap", { link = "Normal", default = true })
  vim.api.nvim_set_hl(0, "ChKeysCapBorder", { link = "Comment", default = true })
  vim.api.nvim_set_hl(0, "ChKeysMod", { link = "Comment", default = true })

  color_count = 0
  local seen = {}

  for _, src in ipairs(config.color_sources) do
    local fg = get_fg(src)

    if fg and not seen[fg] then
      seen[fg] = true
      color_count = color_count + 1
      vim.api.nvim_set_hl(0, "ChKeysColor" .. color_count, { fg = fg, bold = config.bold })
    end
  end

  if color_count == 0 then
    vim.api.nvim_set_hl(0, "ChKeysColor1", { bold = config.bold, default = true })
    color_count = 1
  end
end

function M.enable()
  config.enabled = true
  vim.on_key(on_key, state.ns)
  watch_key_readers()
end

function M.disable()
  config.enabled = false
  vim.on_key(nil, state.ns)
  leave_key_readers()
  M._wipe()
end

function M.toggle()
  if config.enabled then
    M.disable()
  else
    M.enable()
  end

  vim.notify("ChKeys: " .. (config.enabled and "on" or "off"))
end

function M.setup(opts)
  config = vim.tbl_deep_extend("force", config, opts or {})
  if state.ns then
    return
  end

  math.randomseed(os.time())
  state.ns = vim.api.nvim_create_namespace("keystroke_display")
  setup_highlights()
  if config.enabled then
    M.enable()
  end

  vim.api.nvim_create_autocmd("ColorScheme", {
    callback = function()
      setup_highlights()
    end,
    desc = "ChKeys: re-link highlights after colorscheme change",
  })
end

return M
