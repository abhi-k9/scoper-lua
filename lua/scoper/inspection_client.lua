-- One editor owns one serial inspection pipe. A short idle lease makes
-- repeated queries cheap without retaining an index in the editor. This
-- queue is independent of preparation, which may still be publishing.
local Info = require("scoper.inspection")
local Worker = require("scoper.worker")
local M = {}
local queue, child, timer, exit_hook = {}, nil, nil, nil
local pump

local function clear_timer()
  if timer and not timer:is_closing() then timer:close() end
  timer = nil
end

local function stop(wait)
  clear_timer()
  local old = child
  child = nil
  if old then Worker.stop(old.process, wait and 250 or nil) end
end

local function arm(ms, action)
  clear_timer()
  local handle
  handle = vim.defer_fn(function()
    if timer == handle then action() end
  end, ms)
  timer = handle
end

local function deliver(item, result, err)
  for _, listener in ipairs(item.listeners) do
    if listener.callback then
      local callback = listener.callback
      listener.callback = nil
      -- A listener may switch builds, cancel a sibling or mutate its result.
      local copy = #item.listeners > 1 and vim.deepcopy(result) or result
      if not pcall(callback, copy, err) then
        vim.notify("Scoper: inspection callback failed", vim.log.levels.ERROR)
      end
    end
  end
end

local function finish(owner, line)
  -- stdout, timeout and process exit can all arrive after cancellation.
  if child ~= owner then return end
  local ok, reply = false, nil
  if line then
    ok, reply = pcall(vim.json.decode, line)
  end
  if not ok or type(reply) ~= "table" or not (reply.result or reply.error) then
    stop()
    reply = { error = Info.error("worker_failed") }
  end
  local item = table.remove(queue, 1)
  if not item then return end
  pump()
  deliver(item, reply.result, reply.error)
end

local function start(owner)
  local chunks = {}
  local function complete(line)
    vim.schedule(function()
      finish(owner, line)
    end)
  end
  owner.process = vim.system(Worker.headless("--inspect"), {
    stdin = true,
    stderr = false,
    text = true,
    stdout = function(err, data)
      if err then return complete() end
      if not data then return end
      chunks[#chunks + 1] = data
      -- At most one request is on the wire. JSON escapes embedded newlines.
      if data:sub(-1) == "\n" then
        complete(table.concat(chunks))
        chunks = {}
      end
    end,
  }, function()
    complete()
  end)
end

function pump()
  if not queue[1] then
    if child then arm(10000, stop) end
    return
  end
  local owner = child or {}
  child = owner
  local function send()
    if not owner.process then start(owner) end
    owner.process:write(vim.json.encode(queue[1].job) .. "\n")
  end
  arm(Worker.timeout, function()
    finish(owner)
  end)
  if not pcall(send) then vim.schedule(function()
    finish(owner)
  end) end
end

function M.dispose(leaving)
  local pending = queue
  queue = {}
  stop(leaving)
  if not leaving then
    for _, item in ipairs(pending) do
      vim.schedule(function()
        deliver(item, nil, Info.error("stale"))
      end)
    end
  end
end

function M.request(job, callback)
  if not exit_hook then
    exit_hook = vim.api.nvim_create_autocmd("VimLeavePre", {
      once = true,
      callback = function()
        M.dispose(true)
      end,
    })
  end
  local listener = { callback = callback }
  local item
  for _, pending in ipairs(queue) do
    if vim.deep_equal(pending.job, job) then
      item = pending
      break
    end
  end
  if item then
    table.insert(item.listeners, listener)
  else
    item = { job = job, listeners = { listener } }
    table.insert(queue, item)
    if #queue == 1 then pump() end
  end
  return function()
    if not listener.callback then return end
    listener.callback = nil
    for _, other in ipairs(item.listeners) do
      if other.callback then return end
    end
    for i, pending in ipairs(queue) do
      if item == pending then
        table.remove(queue, i)
        if i == 1 then
          stop()
          pump()
        end
        break
      end
    end
  end
end

return M
