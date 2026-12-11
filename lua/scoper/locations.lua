local Path = require("scoper.path")
local uv = require("scoper.platform").uv
return function(kind)
  local home = assert(uv.os_homedir())
  if Path.is_windows then
    return (kind == "config" and os.getenv("APPDATA") or os.getenv("LOCALAPPDATA"))
      .. "/Scoper"
      .. (kind == "config" and "" or "/" .. kind)
  elseif jit.os == "OSX" then
    if kind == "cache" then return home .. "/Library/Caches/Scoper" end
    return home .. "/Library/Application Support/Scoper" .. (kind == "config" and "" or "/" .. kind)
  end
  local fallback = { cache = ".cache", state = ".local/state", config = ".config" }
  return (os.getenv("XDG_" .. kind:upper() .. "_HOME") or home .. "/" .. fallback[kind])
    .. "/scoper"
end
