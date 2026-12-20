-- Each driver owns all clangd clients in an isolated headless editor.
-- Observe exits from launch, including clients replaced during a build switch.
local M, exits = {}, {}

function M.record(code, signal, id)
  exits[id] = { code, signal }
end

local function clients()
  return vim.lsp.get_clients({ name = "clangd", _uninitialized = true })
end

local function finished()
  return #clients() == 0
end

function M.shutdown()
  -- A forced stop can make a healthy server exit with code 1. Reserve it
  -- for cleanup after a timeout and still report the failed shutdown.
  for _, client in ipairs(clients()) do
    if not client:is_stopped() then client:stop() end
  end
  if vim.wait(5000, finished) then return true end
  for _, client in ipairs(clients()) do
    client:stop(true)
  end
  vim.wait(5000, finished)
  return false
end

function M.check(id)
  assert(vim.deep_equal(exits[id], { 0, 0 }), "unexpected clangd exit: " .. vim.inspect(exits[id]))
end

return M
