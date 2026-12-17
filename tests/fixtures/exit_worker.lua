-- Exit the editor normally with a real worker still blocked inside fs_read.
local repo, root, report = unpack(arg)
local Gate = dofile(repo .. "/tests/fixtures/worker_gate.lua")
vim.opt.runtimepath:prepend(repo)
vim.env.XDG_DATA_HOME, vim.env.XDG_CACHE_HOME = root .. "/data", root .. "/cache"
local Pipeline, State = require("scoper.pipeline"), require("scoper.state")
require("scoper").config = { executable = false, lsp = { mode = "filtered" } }
State.load({ root = root })
State.add_paths("a.cpp")
State.set_enabled(true)
local cmd, result = Pipeline._worker_cmd
Pipeline._worker_cmd = function(job, out)
  local argv = cmd(job, out)
  table.insert(argv, 5, repo .. "/tests/fixtures/gated_worker.lua")
  table.insert(argv, "filter")
  result = out
  return argv
end
Pipeline._filter_async(function()
  assert(vim.fn.writefile({ "unexpected delivery" }, report .. ".callback") == 0)
end)
local pid = Gate.read(result, "filter")
-- The outer test reads this report only after this editor exits successfully.
assert(vim.fn.writefile({ vim.fs.dirname(result), tostring(pid) }, report) == 0)
vim.cmd("qa!")
