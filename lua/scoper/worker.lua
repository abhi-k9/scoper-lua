-- Shared child process policy. Both database operations use the same literal
-- module loader. Only preparation has an optional external worker protocol.
local Path = require("scoper.path")
local script =
  Path.normalize(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/cdb_worker.lua")
local M = { timeout = 120000 }

function M.headless(...)
  return { vim.v.progpath, "--clean", "--headless", "-l", script, ... }
end

function M.stop(process, budget)
  if not process then return end
  pcall(process.kill, process, 9)
  if budget then pcall(process.wait, process, budget) end
end

return M
