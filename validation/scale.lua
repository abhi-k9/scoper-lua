-- Run by scale.py in a fresh Neovim and empty XDG directories per sample.
local plugin, root, count = arg[1], arg[2], tonumber(arg[3])
vim.opt.runtimepath:prepend(plugin)
local State, Scope = require("scoper.state"), require("scoper.scope")
local Pipeline, Database = require("scoper.pipeline"), require("scoper.database")
require("scoper").setup({ project = { root = root }, executable = false })
local data = {}
local function timed(key, fn)
  local start = vim.uv.hrtime()
  local result = fn()
  data[key] = (vim.uv.hrtime() - start) / 1e6
  return result
end
local function bucket(i)
  return (i % 2 == 0 and "src/" or "../generated/") .. i % 1000
end
local function select_buckets(first)
  local paths = {}
  for i = first, first + 99 do
    paths[#paths + 1] = bucket(i)
  end
  State.clear_active()
  assert(State.add_paths(paths) == 100)
end
State.set_enabled(true)
select_buckets(0)
local scope = State.active_scope()
local stat, read = vim.uv.fs_stat, vim.uv.fs_readdir
local probes, batches = 0, 0
vim.uv.fs_stat = function(...)
  probes = probes + 1
  return stat(...)
end
vim.uv.fs_readdir = function(...)
  batches = batches + 1
  return read(...)
end
local q = timed("query_ms", function()
  return Scope.query(scope, root, true)
end)
data.query_stats = probes
assert(#q.roots == 100)
probes = 0
assert(Database.resolve(root).path)
data.discovery_batches, data.discovery_stats = batches, probes
probes = 0
local candidates = {}
for _ = 1, 40 do
  vim.list_extend(candidates, { "build", "build/compile_commands.json", "out" })
end
assert(#Database.resolve(root, { candidates = candidates }).matches == 1)
data.candidate_stats = probes
vim.uv.fs_stat, vim.uv.fs_readdir = stat, read
timed("match_ms", function()
  for i = 0, count - 1 do
    assert(q.matches(bucket(i) .. "/u" .. i .. ".cpp") == (i % 1000 < 100))
  end
end)
local prune = Scope.excluded_directory_matcher(scope, root, true)
timed("prune_ms", function()
  for i = 0, count - 1 do
    assert(prune("src/" .. i % 1000 .. "/dir" .. i) == (i % 1000 >= 100 or i % 2 == 1))
  end
end)
local function filter(key)
  local dir = timed(key .. "_ms", function()
    return assert(Pipeline.write_filtered_compile_commands())
  end)
  local res = Pipeline._last_result
  assert(res.kept == count / 10 and res.total == count)
  data[key .. "_path"] = dir .. "/compile_commands.json"
  data[key .. "_index"] = res.row_index or res.reason
end
filter("cold")
filter("warm")
assert(data.warm_index == "cached" and data.warm_path == data.cold_path)
select_buckets(100)
filter("switch")
data.peak_rss = vim.uv.getrusage().maxrss
io.write(vim.json.encode(data))
