-- Probe a trusted absolute path, packaged sibling, or PATH command once per
-- executable identity. All per-row callbacks remain entirely in-process.
local Path = require("scoper.path")
local Cdb = require("scoper.cdb")
local M = {}
local cache
local root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))
function M.resolve(configured)
  if configured == false then return nil end
  local name = Path.is_windows and "scoper.exe" or "scoper"
  local path = configured or vim.env.SCOPER_EXECUTABLE
  if path then
    path = Path.normalize(path)
    if not Path.is_absolute(path) then return nil, "expected an absolute executable path" end
  else
    local bundled = root .. "/bin/" .. name
    path = vim.fn.executable(bundled) == 1 and bundled
      or Path.find_program(name, require("scoper.state").root(), vim.env.PATH)
  end
  if not path or path == "" then return nil, "standalone executable unavailable" end
  local stamp = Cdb.stamp(path)
  if not stamp then return nil, "standalone executable unavailable" end
  if cache and cache.path == path and Cdb.same_stamp(stamp, cache.stamp) then
    return cache.executable, cache.reason
  end
  -- A process killed after writing stdout can report code 0 and a signal.
  -- Fall back for this request without caching an interrupted probe.
  local ok, proc = pcall(function()
    return vim.system({ path, "version", "--json" }, { text = true, timeout = 2000 }):wait()
  end)
  if not ok or proc.code == 124 or (proc.signal or 0) ~= 0 then
    return nil, "Scoper executable probe failed: " .. path
  end
  local decoded, supported = pcall(function()
    if proc.code ~= 0 then return false end
    local reply = vim.json.decode(proc.stdout)
    return reply.ok == true
      and reply.protocol == 1
      and vim.tbl_contains(reply.result.protocols, 1)
      -- Earlier workers can publish rows without checking both command forms.
      -- Use the bundled Lua worker if the selected CLI predates those checks.
      and vim.tbl_contains(reply.result.capabilities, "cdb.worker.v2")
  end)
  -- An upgrade may replace the executable while the capability probe runs.
  -- Never attribute the old process's reply to the replacement.
  if not Cdb.same_stamp(stamp, Cdb.stamp(path)) then
    return nil, "Scoper executable changed during probe: " .. path
  end
  cache = { path = path, stamp = stamp }
  if decoded and supported then
    cache.executable = path
  else
    cache.reason = "incompatible Scoper executable: " .. path
  end
  return cache.executable, cache.reason
end
return M
