-- Resolve using the editor's authoritative selection, including user
-- callbacks. The child sees only the chosen path, stamp and lookup target.
local State = require("scoper.state")
local Pipeline = require("scoper.pipeline")
local Info = require("scoper.inspection")
local Host = require("scoper.host")
local Client = require("scoper.inspection_client")
local M = {}

function M.request(path, callback)
  assert(type(callback) == "function", "compile_info requires a callback")
  if path == nil then path = vim.api.nvim_buf_get_name(0) end
  local before = State.snapshot()
  local context, selection = Pipeline.context_key()
  local cache = Host.editor_dir("cache")
  local job, err = Info.request(before.root, cache, selection, path)
  if State.snapshot().revision ~= before.revision then
    job, err = nil, Info.error("stale")
  end
  if not job then
    vim.schedule(function()
      if callback then callback(nil, err) end
    end)
    return function()
      callback = nil
    end
  end

  return Client.request(job, function(result, failure)
    if failure and failure.code == "stale" then return callback(nil, failure) end
    -- Re-resolve even a coalesced job for every listener. Earlier callbacks
    -- can synchronously replace project state or the selected database.
    if
      context ~= Pipeline.context_key()
      or State.snapshot().revision ~= before.revision
      or not Info.current(job)
    then
      return callback(nil, Info.error("stale"))
    end
    if not result then return callback(nil, failure) end
    local report, changed = Info.report(job, result, State, cache, Pipeline.mode())
    local lsp = require("scoper").config.lsp or {}
    if report then report.manual = not lsp.mode and not lsp.clangd end
    callback(report, changed)
  end)
end
return M
