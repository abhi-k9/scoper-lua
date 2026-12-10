-- Neovim implementation of the services used by shared Scoper modules.
local M = { uv = vim.uv, copy = vim.deepcopy, normalize = vim.fs.normalize }

function M.cwd()
  return vim.fn.getcwd(-1, -1)
end

function M.native_windows()
  return vim.fn.has("win32") == 1
end

function M.drive_cwd(drive)
  return vim.fs.abspath(drive .. ".")
end

function M.compile_glob(pattern)
  return vim.glob.to_lpeg(pattern)
end

function M.warn(message)
  vim.notify(message, vim.log.levels.WARN)
end

return M
