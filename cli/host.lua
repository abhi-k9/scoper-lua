local uv = require("uv")
local Json = require("cli.json")
local Path = require("scoper.path")
local M = {
  null = Json.null,
  lpeg = require("lpeg"),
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
  local override = os.getenv("SCOPER_STATE_DIR")
  if override and override ~= "" then return override end
  local home = assert(uv.os_homedir())
  local app = os.getenv("NVIM_APPNAME") or "nvim"
  local default = (os.getenv("XDG_DATA_HOME") or home .. "/.local/share") .. "/" .. app
  if Path.is_windows then
    default = (os.getenv("XDG_DATA_HOME") or os.getenv("LOCALAPPDATA")) .. "/" .. app .. "-data"
  end
  return default .. "/scoper"
end
M.portable_dir = require("scoper.locations")
function M.read_bytes(path)
  local file = assert(io.open(path, "rb"))
  local data, err = file:read("*a")
  file:close()
  return assert(data, err)
end
function M.keys(t)
  local keys = {}
  for k in pairs(t) do
    keys[#keys + 1] = k
  end
  return keys
end
function M.count(t)
  local n = 0
  for _ in pairs(t) do
    n = n + 1
  end
  return n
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
