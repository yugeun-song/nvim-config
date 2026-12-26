-- What a native program's failures say to the user: each distinct message is shown once a session, and the last ones are
-- kept for :checkhealth.
local M = {}

local MAX_REPORTS = 20
local MAX_MESSAGE_BYTES = 500

-- Not while Neovim still starts: before the notifier loads a message would stop at "Press ENTER". Safe from libuv
-- callbacks too.
function M.notify_after_start(message, level, title)
  local function show()
    vim.notify(message, level, { title = title })
  end

  vim.schedule(function()
    if vim.g.did_very_lazy then
      return show()
    end

    vim.api.nvim_create_autocmd("User", {
      pattern = "VeryLazy",
      once = true,
      callback = function()
        vim.schedule(show)
      end,
    })
  end)
end

local function notify_now(message, level, title)
  vim.schedule(function()
    vim.notify(message, level, { title = title })
  end)
end

-- opts.now: shown at once, for a program that `nvim -l` runs too, where VeryLazy never comes.
---@param title string
---@param opts? { now?: boolean }
function M.new(title, opts)
  local notify = opts and opts.now and notify_now or M.notify_after_start
  local kept, shown = {}, {}
  local reports = {}

  function reports.add(message, level)
    if type(message) ~= "string" or message == "" then
      return
    end

    message = message:sub(1, MAX_MESSAGE_BYTES)
    kept[#kept + 1] = os.date("%H:%M:%S ") .. message
    if #kept > MAX_REPORTS then
      table.remove(kept, 1)
    end

    if not shown[message] then
      shown[message] = true
      notify(message, level or vim.log.levels.WARN, title)
    end
  end

  function reports.list()
    return vim.deepcopy(kept)
  end

  return reports
end

return M
