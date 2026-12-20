local Path = require("scoper.path")
local uv = require("scoper.platform").uv
local fallback =
  { cache = ".cache", state = ".local/state", config = ".config", data = ".local/share" }

-- XDG base directories must be absolute. Otherwise a project can supply the
-- user's overrides, redirect a cache or split the state as the cwd changes.
local function xdg(kind)
  local dir = os.getenv("XDG_" .. kind:upper() .. "_HOME")
  if dir and Path.is_absolute(Path.is_windows and dir:gsub("\\", "/") or dir) then return dir end
end

-- With an app name, reproduce Neovim's per-app store. Portable Scoper
-- locations use the operating system's own layout, also in the CLI.
return function(kind, app)
  if Path.is_windows then
    if app then
      local base = xdg(kind) or assert(os.getenv("LOCALAPPDATA"))
      return base .. "/" .. app .. "-data" .. (kind == "cache" and "/cache" or "") .. "/scoper"
    end
    return (kind == "config" and os.getenv("APPDATA") or os.getenv("LOCALAPPDATA"))
      .. "/Scoper"
      .. (kind == "config" and "" or "/" .. kind)
  end
  local home = assert(uv.os_homedir())
  if not app and jit.os == "OSX" then
    if kind == "cache" then return home .. "/Library/Caches/Scoper" end
    return home .. "/Library/Application Support/Scoper" .. (kind == "config" and "" or "/" .. kind)
  end
  local base = xdg(kind) or home .. "/" .. fallback[kind]
  return base .. (app and "/" .. app or "") .. "/scoper"
end
