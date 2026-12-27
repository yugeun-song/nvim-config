-- Korean input: a Dubeolsik langmap for Normal-mode keys typed in Hangul, the IME switched to English on leaving
-- Insert (and on focus), and foot's own IME mode. The indicators are indicator.lua, the per-system commands
-- backends.lua.
local M = {}

local IS_WSL_HOST = vim.fn.has("wsl") == 1 and not require("features.editor.korean_input.wsl_bridge").in_container()

-- A switch that hangs counts as failed; it would hold back the indicator too.
-- Linux' tools take milliseconds, macOS' osascript and a program started on Windows more.
local SWITCH_TIMEOUT_MS = vim.fn.has("linux") == 1 and not IS_WSL_HOST and 1000 or 3000

local function on_foot()
  for _, ui in ipairs(vim.api.nvim_list_uis()) do
    if ui.stdout_tty and (ui.term_name or ""):find("^foot") then
      return true
    end
  end

  return false
end

function M.setup()
  vim.opt.langmap =
    "ㅁa,ㅠb,ㅊc,ㅇd,ㄷe,ㄹf,ㅎg,ㅗh,ㅑi,ㅓj,ㅏk,ㅣl,ㅡm,ㅜn,ㅐo,ㅔp,ㅂq,ㄱr,ㄴs,ㅅt,ㅕu,ㅍv,ㅈw,ㅌx,ㅛy,ㅋz,ㅃQ,ㅉW,ㄸE,ㄲR,ㅆT,ㅒO,ㅖP"

  -- Windows and WSL host-bridge sessions: through the running indicator watcher's stdin when there is one, starting no
  -- process. Elsewhere the command runs as it always did.
  local backends = require("features.editor.korean_input.backends")
  local win = vim.fn.has("win32") == 1
  local mac = vim.fn.has("mac") == 1
  local wsl_bridge = IS_WSL_HOST and not backends.remote() and require("features.editor.korean_input.wsl_bridge") or nil

  local has_wsl_bridge = wsl_bridge ~= nil
    and (wsl_bridge.resolve({ probe = false }) ~= nil or wsl_bridge.can_discover())

  local send = win and require("features.util.windows.ime_helper").send or (wsl_bridge and wsl_bridge.send or nil)

  local function reset_on(cmds)
    local indicator = require("features.editor.korean_input.indicator")
    local chosen = 1

    -- The switch acts on the foreground window: an InsertLeave while another program has the focus (a timer, a
    -- --remote-send) would switch that program's IME. A terminal without focus reports stays "focused".
    local group = vim.api.nvim_create_augroup("korean_input", { clear = true })
    local is_focused = true

    local has_worked = false
    local is_switching, is_switch_due = false, false
    local switch

    local function start_switch()
      if #cmds == 0 then
        return
      end

      if is_switching then
        is_switch_due = true

        return
      end

      is_switching = true
      switch(chosen, #cmds)
    end

    -- An input method that hangs holds each switch for a while: one runs at a time, and one more after
    -- it, unless Neovim lost the focus or is in Insert mode again.
    local function finish_switch()
      is_switching = false
      local is_inserting = vim.api.nvim_get_mode().mode:find("^[iR]") ~= nil

      local is_due = is_switch_due and is_focused and not is_inserting

      is_switch_due = false
      if is_due then
        start_switch()
      end
    end

    -- Once when a switch that worked stops working: the user would go on typing commands in Hangul. One that never
    -- worked is a tool installed but not used, except on macOS, where there is no other.
    local function report_failure(program, res)
      if not has_worked and not mac then
        return
      end

      has_worked = false
      vim.notify_once(
        ("The input method was not switched to English (%s, exit code %d): %s"):format(
          vim.fs.basename(program),
          res.code,
          vim.trim(res.stderr or "")
        ),
        vim.log.levels.WARN,
        { title = "Korean input" }
      )
    end

    -- The last working command runs first; a failing one hands over to the next.
    switch = function(i, left, first_failure)
      local cmd = cmds[i]

      local function done(res)
        if res.code == 0 then
          chosen = i
          has_worked = true
        else
          if win then
            require("features.util.windows.ime_helper").report_exit(
              vim.fs.basename(cmd.program) .. " " .. (cmd.argv[2] or ""),
              res
            )
          end

          if left > 1 then
            indicator.switch_finished(false)

            return switch(i % #cmds + 1, left - 1, first_failure or res)
          end

          if not win then
            report_failure(cmds[chosen].program, first_failure or res)
          end
        end

        indicator.switch_finished(res.code == 0)
        finish_switch()
      end

      indicator.switch_started()
      local ok, err = pcall(
        vim.system,
        cmd.argv,
        { stdout = false, text = true, timeout = SWITCH_TIMEOUT_MS },
        vim.schedule_wrap(done)
      )

      if not ok then
        done({ code = -1, stderr = tostring(err) })
      end
    end

    vim.api.nvim_create_autocmd("FocusLost", {
      group = group,
      callback = function()
        is_focused = false
      end,
    })

    vim.api.nvim_create_autocmd({ "InsertLeave", "FocusGained" }, {
      group = group,
      callback = function(ev)
        is_focused = is_focused or ev.event == "FocusGained"

        -- Without a UI (headless, or before one attaches) Neovim has no window: the foreground one is another's.
        if not is_focused or #vim.api.nvim_list_uis() == 0 then
          return
        end

        if send and send("e") then
          return
        end

        start_switch()
      end,
    })
  end

  local cmds = backends.english_commands()

  if #cmds > 0 or has_wsl_bridge then
    reset_on(cmds)
  elseif win and not backends.remote() then
    -- The first start builds windows_ime_helper in the background; the switch begins once it lands.
    require("features.util.windows.ime_helper").on_ready(function()
      local built = backends.english_commands()

      if #built > 0 then
        reset_on(built)
      end
    end)
  end

  if vim.g.neovide or not on_foot() then
    return
  end

  -- foot's private IME mode: CSI ? 737769 h on, l off. nvim_ui_send never splits the TUI's own sequences.
  local foot_ime = vim.api.nvim_create_augroup("foot_terminal_input_method", { clear = true })

  local function foot_send(seq)
    pcall(vim.api.nvim_ui_send, seq)
  end

  local function ime_off()
    foot_send("\27[?737769l")
  end

  vim.api.nvim_create_autocmd("InsertEnter", {
    group = foot_ime,
    callback = function()
      foot_send("\27[?737769h")
    end,
  })

  vim.api.nvim_create_autocmd("InsertLeave", { group = foot_ime, callback = ime_off })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = foot_ime,
    callback = function()
      foot_send("\27[?737769h")
    end,
  })

  -- At startup wait for VimEnter; later, switch now.
  if vim.v.vim_did_enter == 0 then
    vim.api.nvim_create_autocmd("VimEnter", { group = foot_ime, once = true, callback = ime_off })
  elseif vim.api.nvim_get_mode().mode:sub(1, 1) ~= "i" then
    ime_off()
  end
end

return M
