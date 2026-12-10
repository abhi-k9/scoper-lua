local uv = require("uv")
local Json = require("cli.json")
local Path = require("scoper.path")
local M = {
  uv = uv,
  copy = require("cli.platform").copy,
  json = Json,
  is_list = Json.is_list,
  levels = { WARN = "warn", ERROR = "error" },
  object = Json.object,
}
function M.sha256(bytes)
  return require("openssl").digest.digest("sha256", bytes)
end
function M.dirname(path)
  return Path.absolute("..", path)
end
function M.state_dir()
  local home = assert(uv.os_homedir())
  local app = os.getenv("NVIM_APPNAME") or "nvim"
  local default = (os.getenv("XDG_DATA_HOME") or home .. "/.local/share") .. "/" .. app
  if Path.is_windows then
    default = (os.getenv("XDG_DATA_HOME") or os.getenv("LOCALAPPDATA")) .. "/" .. app .. "-data"
  end
  return os.getenv("SCOPER_STATE_DIR") or default .. "/scoper"
end
M.portable_dir = require("scoper.locations")
function M.read_bytes(path)
  local file = assert(io.open(path, "rb"))
  local data, err = file:read("*a")
  file:close()
  return assert(data, err)
end
function M.write_lines(lines, path)
  local fd = assert(uv.fs_open(path, "wx", 384))
  local bytes = table.concat(lines, "\n") .. "\n"
  local written, err = uv.fs_write(fd, bytes, 0)
  local closed, close_err = uv.fs_close(fd)
  assert(written == #bytes and closed, err or close_err or "short write")
  return 0
end
function M.keys(t)
  local keys = {}
  for k in pairs(t) do
    keys[#keys + 1] = k
  end
  return keys
end
function M.count(t)
  return #M.keys(t)
end
function M.contains(t, v)
  for _, item in ipairs(t) do
    if item == v then return true end
  end
  return false
end
function M.equal(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, v in pairs(a) do
    if not M.equal(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end
function M.merge(base, extra)
  local out = M.copy(base)
  for k, v in pairs(extra) do
    out[k] = v
  end
  return out
end
function M.append(dest, items)
  for _, item in ipairs(items) do
    dest[#dest + 1] = item
  end
  return dest
end
return M
