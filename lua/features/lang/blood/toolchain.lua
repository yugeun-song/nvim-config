-- The Blood toolchain, as its installer (https://blood-lang.org/install.sh) lays it out under BLOOD_HOME, else ~/.blood:
-- bin/blood, and default, a link to the release in use (toolchains/v0.0.30).
local M = {}

-- A release's directory has the name of its tag in Blood's repository.
local RELEASE_TAG = "^v%d[%w.-]*$"

local function directory()
  local home = vim.env.BLOOD_HOME

  if home and home ~= "" then
    return home
  end

  return vim.fs.joinpath(vim.uv.os_homedir() or "", ".blood")
end

-- The tag of the release in use, or nil without one.
function M.release()
  local toolchain = vim.uv.fs_realpath(vim.fs.joinpath(directory(), "default"))

  return toolchain and vim.fs.basename(toolchain):match(RELEASE_TAG)
end

-- The installer leaves PATH to the shell's startup file, which a Neovide started from the desktop, or another shell,
-- never reads.
function M.add_to_path()
  if vim.fn.executable("blood") == 1 then
    return
  end

  local bin = vim.fs.joinpath(directory(), "bin")

  if vim.fn.executable(vim.fs.joinpath(bin, "blood")) == 1 then
    vim.env.PATH = require("features.util.path_variable").append(vim.env.PATH, bin)
  end
end

return M
