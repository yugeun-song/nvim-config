-- The IME (한/EN) and Caps Lock indicators of the statusline, read the way each system allows
-- (lua/features/editor/korean_input/backends.lua) and paused while Neovim has no focus.
local M = {}

local uv = vim.uv

-- The LED has no change event an ordinary account may read, but reading it takes microseconds. fcitx5 is asked when it
-- signals a change; the timer, which starts a process each time, only catches what no signal announced, and runs fast
-- where none come (without a tray).
local CAPS_INTERVAL_MS = 50
local IME_INTERVAL_MS = 100
local IME_INTERVAL_WITH_SIGNALS_MS = 1000
local FIND_CAPS_INTERVAL_MS = 1000
-- An input method that hangs counts as one that does not answer: no mark, rather than the last one.
local IME_TIMEOUT_MS = 1000

local backends = require("features.editor.korean_input.backends")
local sources = backends.indicators()
local im, caps_path, watch_command = sources.im, sources.caps, sources.watch_command
local both = sources.watch

-- im is "" until the input method answers.
local state = { im = "", caps = "" }

-- lualine redraws by itself only once a second, or when the cursor moves.
local function redraw_statusline()
  local lualine = package.loaded["lualine"]

  if lualine then
    lualine.refresh({ place = { "statusline" } })
  end
end

local function set(key, value)
  if state[key] ~= value then
    state[key] = value
    vim.g[key == "im" and "im_state" or "caps_state"] = value
    redraw_statusline()
  end
end

local function set_im(hangul)
  if hangul == nil then
    set("im", "")
  elseif hangul then
    set("im", "한")
  else
    set("im", state.caps ~= "" and "EN" or "en")
  end
end

local function set_caps(on)
  set("caps", on and "󰬈 CAPS" or "")
  if state.im == "en" or state.im == "EN" then
    set_im(false)
  end
end

local caps_busy, im_busy, finding = false, false, false
local last_find = -FIND_CAPS_INTERVAL_MS

-- A replugged keyboard gets another LED node (inputN): look it up again.
local function find_caps()
  if finding or uv.now() - last_find < FIND_CAPS_INTERVAL_MS then
    return
  end

  finding = true
  last_find = uv.now()
  vim.schedule(function()
    finding = false
    caps_path = backends.caps_led()
    if not caps_path then
      set_caps(false)
    end
  end)
end

-- brightness is what the LED's file holds, nil when it could not be read. 0 is off; the value for on depends on the
-- driver.
local function show_caps(brightness)
  if not brightness then
    caps_path = nil

    return find_caps()
  end

  local on = (tonumber(brightness) or 0) > 0

  if on ~= (state.caps ~= "") then
    vim.schedule(function()
      set_caps(on)
    end)
  end
end

local function read_caps_at_once(path)
  local fd = uv.fs_open(path, "r", 438)
  local brightness = fd and uv.fs_read(fd, 8, 0)

  if fd then
    uv.fs_close(fd)
  end

  show_caps(brightness)
end

local function read_caps_in_background(path)
  if caps_busy then
    return
  end

  caps_busy = true
  uv.fs_open(path, "r", 438, function(_, fd)
    if not fd then
      caps_busy = false

      return show_caps(nil)
    end

    uv.fs_read(fd, 8, 0, function(_, brightness)
      uv.fs_close(fd)
      caps_busy = false
      show_caps(brightness)
    end)
  end)
end

-- Reading in the background wakes the processor five times, reading at once only once. So only an LED that may take long
-- to answer is read in the background.
local function read_caps()
  if not caps_path then
    find_caps()
  elseif backends.answers_from_memory(caps_path) then
    read_caps_at_once(caps_path)
  else
    read_caps_in_background(caps_path)
  end
end

-- A read overlapping a switch may report the old mode: none starts during one, and an overlapping one reruns.
local switching, generation = 0, 0

local im_timer = nil
local im_interval = im and im.signals and IME_INTERVAL_WITH_SIGNALS_MS or IME_INTERVAL_MS
local signalled = false
-- Whether the input method was read since Neovim got the focus.
local has_read = false

local read_im

local function poll_im()
  if im_timer then
    im_timer:start(im_interval, im_interval, vim.schedule_wrap(read_im))
  end
end

local function set_im_interval(interval)
  if interval ~= im_interval then
    im_interval = interval
    if im_timer and im_timer:is_active() then
      poll_im()
    end
  end
end

-- Without a tray no signal comes. The first change would show that as well, but it would be found late.
local function ask_for_tray()
  if not im or not im.has_tray then
    return
  end

  local function on_answer(res)
    if res.code == 0 and res.stdout:find("boolean false", 1, true) then
      set_im_interval(IME_INTERVAL_MS)
    end
  end

  pcall(vim.system, im.has_tray, { text = true, timeout = IME_TIMEOUT_MS }, vim.schedule_wrap(on_answer))
end

-- A change found after a signal shows that signals come; one found without, that they do not. The first reading after
-- FocusGained is no proof that they do not: the switch to English may have come before dbus-monitor listened.
local function learn_from_change()
  if signalled then
    set_im_interval(IME_INTERVAL_WITH_SIGNALS_MS)
  elseif has_read then
    set_im_interval(IME_INTERVAL_MS)
  end
end

read_im = function()
  if im_busy or not im or switching > 0 then
    return
  end

  im_busy = true
  local started = generation

  local function on_exit(res)
    im_busy = false
    if started ~= generation then
      return read_im()
    end

    local before = state.im

    if res.code == 0 then
      set_im(im.hangul(res.stdout or ""))
    else
      set_im(nil)
    end

    if state.im ~= before and before ~= "" then
      learn_from_change()
    end

    signalled, has_read = false, true
  end

  local ok = pcall(vim.system, im.cmd, { text = true, timeout = IME_TIMEOUT_MS }, vim.schedule_wrap(on_exit))

  if not ok then
    im_busy = false
    set_im(nil)
  end
end

-- dbus-monitor's output; other tray programs send the same signal, which costs one more reading.
local function on_signal(data)
  if data:find("member=NewIcon", 1, true) then
    vim.schedule(function()
      signalled = true
      generation = generation + 1
      read_im()
    end)
  end
end

local ibus_watcher = sources.ibus and require("features.editor.korean_input.ibus").new_watcher(set_im) or nil

function M.switch_started()
  switching = switching + 1
  generation = generation + 1
end

function M.switch_finished(is_english)
  switching = math.max(switching - 1, 0)
  generation = generation + 1

  if ibus_watcher and is_english then
    ibus_watcher.switched_to_english()
  end

  read_im()
end

-- Windows: one long-lived windows_ime_helper for both, started once; focus changes pause and resume it through its
-- stdin instead of ending and starting a process.
local last_pair

local function on_pair(data)
  local pair = data:match("([01][01%-])%s*$")

  if pair and pair ~= last_pair then
    last_pair = pair
    vim.schedule(function()
      set_caps(pair:sub(1, 1) == "1")

      if pair:sub(2, 2) == "-" then
        set_im(nil)
      else
        set_im(pair:sub(2, 2) == "1")
      end
    end)
  end
end

-- A command that runs while Neovim has the focus: macOS' watcher, or on Linux what prints fcitx5's signals.
local watcher = nil

local function start_watcher(command, on_data, on_ended)
  if watcher or not command then
    return
  end

  local proc = nil
  local ok = pcall(function()
    proc = vim.system(command, {
      stdout = function(_, data)
        if data then
          on_data(data)
        end
      end,
    }, function()
      if watcher == proc then
        watcher = nil
        vim.schedule(on_ended)
      end
    end)
  end)

  watcher = ok and proc or nil
end

-- Ended by itself: no mark rather than one that no longer follows.
local function clear_marks()
  last_pair = nil
  set_im(nil)
  set_caps(false)
end

-- Whether Neovim has the focus, as far as the indicators were told.
local active, awaited = false, false

local function watcher_bridge()
  return both == "wsl" and require("features.editor.korean_input.wsl_bridge")
    or require("features.util.windows.ime_helper")
end

local function watch_both()
  if not both then
    return
  end

  local bridge = watcher_bridge()

  if bridge.send("r") or bridge.watch(on_pair) or awaited then
    return
  end

  -- Still being built on Windows, or being located from WSL on the first start: watched once it lands.
  awaited = true
  bridge.on_ready(function()
    if active then
      watch_both()
    end
  end)
end

local has_caps = caps_path ~= nil or watch_command ~= nil or both ~= nil
local has_im = im ~= nil or ibus_watcher ~= nil or watch_command ~= nil or both ~= nil

function M.start()
  if not has_im and not has_caps then
    return
  end

  vim.g.im_state, vim.g.caps_state = state.im, state.caps
  local timers = {}

  if caps_path then
    timers[#timers + 1] = { assert(uv.new_timer()), CAPS_INTERVAL_MS, read_caps }
  end

  if im then
    im_timer = assert(uv.new_timer())
  end

  local function run()
    active = true
    for _, t in ipairs(timers) do
      t[1]:start(0, t[2], t[3])
    end

    if im then
      has_read = false
      read_im()
      poll_im()
      start_watcher(im.signals, on_signal, function()
        set_im_interval(IME_INTERVAL_MS)
      end)

      ask_for_tray()
    end

    start_watcher(watch_command, on_pair, clear_marks)
    if ibus_watcher then
      ibus_watcher.start()
    end

    if both then
      watch_both()
    end
  end

  local function pause()
    active = false
    for _, t in ipairs(timers) do
      t[1]:stop()
    end

    if im_timer then
      im_timer:stop()
    end

    if ibus_watcher then
      ibus_watcher.stop()
    end

    if both then
      watcher_bridge().send("p")
    elseif watcher then
      local ended = watcher

      watcher = nil
      ended:kill("sigkill")
    end
  end

  local group = vim.api.nvim_create_augroup("korean_input_indicator", { clear = true })

  vim.api.nvim_create_autocmd("FocusLost", { group = group, callback = pause })
  vim.api.nvim_create_autocmd("FocusGained", { group = group, callback = run })
  if im then
    vim.api.nvim_create_autocmd({ "InsertEnter", "InsertLeave", "CursorHold", "CursorHoldI" }, {
      group = group,
      callback = read_im,
    })
  end

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      pause()
      for _, t in ipairs(timers) do
        if not t[1]:is_closing() then
          t[1]:close()
        end
      end

      if im_timer and not im_timer:is_closing() then
        im_timer:close()
      end
    end,
  })

  -- Read only while a UI shows the marks: from the first one (headless, or before it attaches, there is none) until
  -- the last one leaves. The UIs are counted, not the event taken at its word: a script can fire UIEnter itself.
  vim.api.nvim_create_autocmd("UIEnter", {
    group = group,
    callback = function()
      if not active and #vim.api.nvim_list_uis() > 0 then
        run()
      end
    end,
  })

  vim.api.nvim_create_autocmd("UILeave", {
    group = group,
    callback = vim.schedule_wrap(function()
      if active and #vim.api.nvim_list_uis() == 0 then
        pause()
      end
    end),
  })

  if #vim.api.nvim_list_uis() > 0 then
    run()
  end
end

-- The lualine components, Caps Lock first; none for what this system cannot report.
function M.statusline_components()
  local components = {}

  if has_caps then
    components[#components + 1] = {
      function()
        return require("features.ui.statusline").escape(state.caps)
      end,
      color = { fg = "#f7768e", gui = "bold" },
      cond = function()
        return state.caps ~= ""
      end,
      padding = { left = 1, right = 1 },
    }
  end

  if has_im then
    components[#components + 1] = {
      function()
        return require("features.ui.statusline").escape(state.im)
      end,
      color = function()
        return { fg = state.im == "한" and "#ff9e64" or "#7aa2f7", gui = "bold" }
      end,
      cond = function()
        return state.im ~= ""
      end,
      padding = { left = 1, right = 1 },
    }
  end

  return components
end

return M
