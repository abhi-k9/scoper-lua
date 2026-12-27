-- Observations are local to the stdio clients launched by Scoper. Keep the
-- public RPC contract and Neovim's exit dispatcher (including user callbacks).
local Path = require("scoper.path")
local M = {}
local observations = setmetatable({}, { __mode = "k" })

function M.clients(buf)
  -- Neovim 0.12/0.13 hide initializing clients from get_clients(). There is
  -- no public enumeration by name before LspAttach. Confine the optional
  -- filter to discovery, never read or mutate the private client registry.
  return vim.lsp.get_clients({ name = "clangd", bufnr = buf, _uninitialized = true })
end

function M.start(argv, dispatchers, opts, root, on_exit)
  -- FileType (including a previously queued root callback) can try to
  -- launch while a reload waits. Neovim skips stopping clients for reuse.
  for _, client in ipairs(M.clients()) do
    if client:is_stopped() and Path.key(client.root_dir or "") == Path.key(root or "") then
      -- Returning nil from cmd is supported starting in 0.13. In 0.12,
      -- raising here lets lsp.start report the refusal before registration.
      if vim.fn.has("nvim-0.13") == 1 then return nil end
      error(("Scoper LSP: clangd #%d still exiting, launch deferred"):format(client.id))
    end
  end

  local observed = { acknowledged = false, exit_sent = false, exited = false }
  local hooks = vim.tbl_extend("force", dispatchers, {
    on_exit = function(code, signal)
      observed.exited, observed.code, observed.signal = true, code, signal
      dispatchers.on_exit(code, signal)
      -- The dispatcher schedules detachment and registry removal separately.
      vim.schedule(function()
        on_exit(observed)
      end)
    end,
  })
  local rpc = vim.lsp.rpc.start(argv, hooks, opts)
  if not rpc then return end
  local request, notify = rpc.request, rpc.notify
  rpc.request = function(method, params, callback, ...)
    if method ~= "shutdown" then return request(method, params, callback, ...) end
    return request(method, params, function(err, ...)
      observed.acknowledged = err == nil
      return callback(err, ...)
    end, ...)
  end
  rpc.notify = function(method, ...)
    local sent = notify(method, ...)
    if method == "exit" then observed.exit_sent = sent end
    return sent
  end
  observations[rpc] = observed
  return rpc
end

function M.track(client)
  local record = observations[client.rpc] or {}
  record.id = client.id
  return record
end

function M.remaining(records)
  local ids = {}
  for _, record in ipairs(records) do
    -- Unobserved clients can predate Scoper. For these, rely on Neovim's
    -- own exit-driven deregistration. A closing transport alone never suffices.
    if vim.lsp.get_client_by_id(record.id) or record.exited == false then
      ids[#ids + 1] = record.id
    end
  end
  return ids
end

-- A single bounded poll with immediate cancellation. Queued ticks cannot
-- touch a closed handle, run user code after VimLeavePre or finish twice.
function M.poll(interval, budget, check, finish)
  local timer = assert(vim.uv.new_timer())
  local start = vim.uv.hrtime()
  local function cancel()
    if not timer then return end
    timer:stop()
    timer:close()
    timer = nil
  end
  timer:start(
    interval,
    interval,
    vim.schedule_wrap(function()
      if not timer then return end
      if vim.v.exiting ~= vim.NIL then return cancel() end
      local elapsed = math.floor((vim.uv.hrtime() - start) / 1e6)
      local ok, over = pcall(check, elapsed >= budget, elapsed)
      if not timer or (ok and not over and elapsed < budget) then return end
      cancel()
      finish(not ok and over or nil)
    end)
  )
  return cancel
end

return M
