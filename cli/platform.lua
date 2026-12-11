local uv = require("uv")
local M = { uv = uv, cwd = uv.cwd, normalize = require("cli.normalize") }

function M.native_windows()
  return jit.os == "Windows"
end

function M.drive_cwd(drive)
  return assert(require("scoper.windows").full_path(drive .. "."))
end

function M.compile_glob(pattern)
  return require("cli.vendor.glob").to_lpeg(pattern)
end

function M.warn(message)
  io.stderr:write(message, "\n")
end

function M.copy(value)
  if type(value) ~= "table" then return value end
  local copy = setmetatable({}, getmetatable(value))
  for key, entry in pairs(value) do
    copy[key] = M.copy(entry)
  end
  return copy
end

return M
