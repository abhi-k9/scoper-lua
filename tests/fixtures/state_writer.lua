-- Each writer runs in its own Neovim and shares the parent's disposable store.
vim.opt.rtp:prepend(vim.fn.getcwd())
local State = require("scoper.state")
State.load({ quiet = true })
local mode, ready, start, entry = arg[1], arg[2], arg[3], arg[4]

local function barrier()
  assert(vim.fn.writefile({ "ready" }, ready) == 0)
  assert(
    vim.wait(15000, function()
      return vim.uv.fs_stat(start) ~= nil
    end, 10),
    "barrier timed out"
  )
end

if mode == "crash" then
  -- The Lua store owns the live lock when it enters its atomic writer.
  require("scoper.util").atomic_write = function()
    barrier()
    os.exit(42)
  end
  State.add_paths("interrupted")
  error("crash fixture did not reach the write")
end

-- The parent blocked the state directory with a real file. Prepare an unsaved
-- overlay before either editor may retry, without intercepting the save API.
assert(mode == "write")
local _, _, edit = State.add_paths(entry)
assert(edit.applied and not edit.persisted and State.snapshot().unsaved)
barrier()
local saved, result = State.save()
assert(saved == result.persisted)
local snapshot = State.snapshot()
local report = { saved = saved, unsaved = snapshot.unsaved, include = snapshot.definition.include }
io.stdout:write(vim.json.encode(report) .. "\n")
