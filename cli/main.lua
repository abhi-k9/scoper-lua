-- Load only preloaded runtime modules and the packaged application. In
-- particular, never load a Lua module or native library from the project cwd.
local bundle = require("luvi").bundle
package.loaders = {
  package.loaders[1],
  function(name)
    if not name:match("^[%w_.]+$") then return nil end
    local path = name:gsub("%.", "/") .. ".lua"
    local source = bundle.readfile(path)
    if source then return assert(loadstring(source, "@" .. path)) end
  end,
}
package.preload["scoper.platform"] = function()
  return require("cli.platform")
end
package.preload["scoper.host"] = function()
  return require("cli.host")
end
return require("cli.command").run(args)
