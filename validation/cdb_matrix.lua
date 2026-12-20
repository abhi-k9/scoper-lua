-- One editor, one cold worker, one real clangd and stat-only warm requests.
local plugin, project, percent, worker, server = unpack(arg)
vim.opt.runtimepath:prepend(plugin)
local uv, started = vim.uv
local function now()
  return uv.hrtime() / 1e6
end
local State, Pipeline = require("scoper.state"), require("scoper.pipeline")
local scoper = require("scoper")
scoper.setup({
  project = { root = project },
  executable = worker ~= "headless" and worker or false,
  lsp = { prepare_timeout_ms = 120000 },
})
State.set_database("build debug")
local includes = {}
for _, threshold in ipairs({ 1, 25, 75, 100 }) do
  if threshold <= tonumber(percent) then
    for _, tree in ipairs({ "source tree", "../external src" }) do
      includes[#includes + 1] = tree .. "/p" .. threshold
    end
  end
end
assert(State.add_paths(includes) == #includes)
State.set_enabled(true)

local stat, stats, command, launches = uv.fs_stat, 0, Pipeline._worker_cmd, 0
uv.fs_stat = function(...)
  stats = stats + 1
  return stat(...)
end
Pipeline._worker_cmd = function(...)
  local cmd = command(...)
  assert((worker == "headless" and cmd[1] == vim.v.progpath) or cmd[1] == worker)
  launches = launches + 1
  return cmd
end
local complete, directory, error_text
local function request()
  complete, directory = nil, nil
  started = now()
  Pipeline._filter_async(function(dir, info)
    complete, directory, error_text = now(), dir, info
  end, { no_sync = true })
end
request()
assert(
  vim.wait(130000, function()
    return complete ~= nil
  end, 1),
  "worker timeout"
)
assert(directory, error_text)
local output, result = directory, Pipeline._last_result
local report = assert(result.profile, "instrumented worker required")
report.cold_ms = complete - started
report.startup_ms = report.worker_start - started
report.worker_start = nil
report.editor_stats = stats
report.kept, report.total = result.kept, result.total
report.index = result.row_index
report.path = output .. "/compile_commands.json"
uv.fs_stat = stat
if server then
  local file = project .. "/source tree/p1/unit 0.cpp"
  vim.cmd.edit(vim.fn.fnameescape(file))
  vim.bo.filetype = "cpp"
  local Exit = dofile(vim.fs.dirname(vim.fs.abspath(arg[0])) .. "/clangd_exit.lua")
  local id = assert(vim.lsp.start({
    on_exit = Exit.record,
    name = "clangd",
    cmd = {
      server,
      "--compile-commands-dir=" .. output,
      "--background-index=false",
      "--enable-config=false",
      "--clang-tidy=false",
      "-j=2",
    },
    root_dir = project,
  }))
  local ready = vim.wait(90000, function()
    for _, diagnostic in ipairs(vim.diagnostic.get(0)) do
      if diagnostic.message:find("SCOPER_READY", 1, true) then return true end
    end
    return false
  end, 5)
  report.ready_ms = now() - started
  local stopped = Exit.shutdown()
  assert(ready, "missing database-dependent diagnostic: " .. vim.inspect(vim.diagnostic.get(0)))
  assert(stopped, "clangd failed to shut down")
  Exit.check(id)
end

stats = 0
uv.fs_stat = function(...)
  stats = stats + 1
  return stat(...)
end
local warm = {}
for i = 1, 9 do
  request()
  assert(directory == output and Pipeline._last_result.reason == "cached")
  warm[i] = complete - started
end
uv.fs_stat = stat
assert(launches == 1)
table.sort(warm)
report.warm_ms, report.warm_stats = warm[5], stats / #warm
io.write(vim.json.encode(report))
