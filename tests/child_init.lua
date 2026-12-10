-- A Lua error in a -u file normally lets Neovim continue to Plenary's -c
-- command. Abort the child before any spec can run against partial setup.
local ok, err = xpcall(function()
  dofile(vim.fn.getcwd() .. "/tests/minimal_init.lua")
end, debug.traceback)
if not ok then
  io.stderr:write(err .. "\n")
  vim.cmd("cquit 1")
end
