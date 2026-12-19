-- persistence.nvim's sessions are Vimscript that :mksession writes and :source runs. :mksession writes a line break in
-- a buffer's name as a backslash and a line break, and :source runs what follows as a command of its own: a file a
-- repository names so (on Linux and macOS) put a command into the session once it was opened, which Open Folder, the
-- dashboard and <leader>qs then ran. No session is written while a buffer's name holds a control character, and a
-- session with a line that ends in a backslash, which :mksession does not otherwise write, is not read. persistence
-- names the session file after the working directory and runs ":mks! <file>" and ":source <file>" as one string, in
-- which a line break of that name starts a command: no session is written or read under a name with one either.
local M = {}

local function named_badly()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    local name = vim.api.nvim_buf_get_name(buf)

    if name:find("%c") then
      return name
    end
  end

  local argv = vim.fn.argv()

  for _, arg in ipairs(type(argv) == "table" and argv or {}) do
    if type(arg) == "string" and arg:find("%c") then
      return arg
    end
  end

  local cwd = vim.fn.getcwd()

  if cwd:find("%c") then
    return cwd
  end

  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local tabnr = vim.api.nvim_tabpage_get_number(tab)
    local tcwd = vim.fn.getcwd(-1, tabnr)

    if type(tcwd) == "string" and tcwd:find("%c") then
      return tcwd
    end

    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      local winnr = vim.api.nvim_win_get_number(win)
      local wcwd = vim.fn.getcwd(winnr, tabnr)

      if type(wcwd) == "string" and wcwd:find("%c") then
        return wcwd
      end
    end
  end
end

-- Whether a session file holds a line ending in an odd number of backslashes or an embedded control character
-- (including a bare CR).
function M.broken(path)
  local f = io.open(path, "rb")

  if not f then
    return false
  end

  for line in f:lines() do
    local clean = line:gsub("\r$", "")

    if clean:find("[%z\1-\8\11-\31\127]") then
      f:close()

      return true
    end

    local tail = clean:match("\\+$")

    if tail and #tail % 2 == 1 then
      f:close()

      return true
    end
  end

  f:close()

  return false
end

local installed = false

function M.install()
  local ok, persistence = pcall(require, "persistence")

  if installed or not ok then
    return
  end

  installed = true

  local save, load = persistence.save, persistence.load

  ---@diagnostic disable-next-line: duplicate-set-field
  persistence.save = function(...)
    local name = named_badly()
    local file = persistence.current()

    if name or file:find("%c") then
      vim.notify(
        name and ("The session is not saved: a buffer's name holds a control character (%q)"):format(name)
          or ("The session is not saved: its file name holds a control character (%q)"):format(file),
        vim.log.levels.WARN
      )

      return
    end

    return save(...)
  end

  ---@diagnostic disable-next-line: duplicate-set-field
  persistence.load = function(opts)
    local file

    if opts and opts.last then
      file = persistence.last()
    else
      file = persistence.current()

      if vim.fn.filereadable(file) == 0 then
        file = persistence.current({ branch = false })
      end
    end

    if file and file:find("%c") then
      vim.notify(
        ("The session is not loaded: its file name holds a control character (%q)"):format(file),
        vim.log.levels.ERROR
      )

      return false
    end

    if file and M.broken(file) then
      vim.notify(
        ("%s is not loaded: a line in it ends in a backslash or holds a control character"):format(file),
        vim.log.levels.ERROR
      )

      return false
    end

    load(opts)

    return true
  end
end

return M
