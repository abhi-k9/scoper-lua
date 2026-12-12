-- -l exits with a nonzero status on Lua errors. An error in a -u init or
-- :PlenaryBustedDirectory Ex command can instead leave a headless editor open.
local cache = vim.fn.stdpath("cache") .. "/config-tests"
local run = vim.fn.tempname()
vim.o.shadafile = "NONE"
vim.env.NVIM = nil
vim.env.SCOPER_STATE_DIR = nil
vim.env.NVIM_APPNAME = "nvim"
vim.env.XDG_STATE_HOME = run .. "/state"
vim.env.XDG_CONFIG_HOME = run .. "/config"
vim.env.XDG_CONFIG_DIRS = run .. "/system-config"
vim.env.XDG_DATA_DIRS = run .. "/system-data"
vim.env.XDG_DATA_HOME = run .. "/data"
vim.env.XDG_CACHE_HOME = cache .. "/cache"
vim.env.NVIM_LOG_FILE = run .. "/nvim.log"
assert(vim.fn.mkdir(run, "p") == 1)
-- The parent started before these environment changes. Discard its inherited
-- runtime search path too; Plenary children start with the isolated paths.
vim.opt.runtimepath = { vim.env.VIMRUNTIME }
vim.opt.packpath = { vim.env.VIMRUNTIME }

local runner = debug.getinfo(1, "S").source:sub(2)
local child_init = vim.fs.joinpath(vim.fs.dirname(vim.fs.abspath(runner)), "child_init.lua")
local target = arg[1] or "tests/"
local stat = vim.uv.fs_stat(target)
assert(stat, "test target does not exist: " .. target)
if stat.type == "directory" then
  assert(
    vim.fs.find(function(name)
      return name:match("_spec%.lua$") ~= nil
    end, { path = target, type = "file" })[1],
    "no specs in " .. target
  )
else
  assert(stat.type == "file" and target:match("_spec%.lua$"), "expected a *_spec.lua file")
end

dofile(vim.fn.getcwd() .. "/tests/minimal_init.lua")
-- Plenary's Windows directory finder starts PowerShell with the target as
-- cwd. A single spec is a file, so invoke the same Busted entry point directly.
if stat.type == "file" then
  local result = vim
    .system({
      vim.v.progpath,
      "--headless",
      "--noplugin",
      "-u",
      child_init,
      "-c",
      'lua require("plenary.busted").run(vim.env.NVIM_TEST_SPEC)',
    }, { env = { NVIM_TEST_SPEC = vim.fn.fnamemodify(target, ":p") }, text = true })
    :wait(60000)
  io.stdout:write(result.stdout or "")
  io.stderr:write(result.stderr or "")
  if result.code == 124 then
    io.stderr:write(("tests: %s timed out after 60 seconds\n"):format(target))
  elseif result.signal ~= 0 then
    io.stderr:write(("tests: %s terminated by signal %d\n"):format(target, result.signal))
  end
  vim.cmd(("cquit %d"):format((result.code ~= 0 or result.signal ~= 0) and 1 or 0))
  return
end
require("plenary.test_harness").test_directory(target, {
  minimal_init = child_init,
  -- Sequential children avoid shared-cache contention and UI timer starvation.
  sequential = true,
  timeout = 60000,
})
