local M = {}

function M.add_to_path()
  if vim.fn.executable("lean") == 1 and vim.fn.executable("lake") == 1 then
    return
  end

  local elan_home = vim.env.ELAN_HOME

  if not elan_home or elan_home == "" then
    local home = vim.uv.os_homedir()

    if not home then
      return
    end

    elan_home = vim.fs.joinpath(home, ".elan")
  end

  local bin = vim.fs.joinpath(elan_home, "bin")
  local path = require("features.util.path_variable").append(vim.env.PATH, bin)

  if path ~= vim.env.PATH and vim.fn.executable(vim.fs.joinpath(bin, "lake")) == 1 then
    vim.env.PATH = path
  end
end

return M
