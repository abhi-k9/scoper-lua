-- Driven by clangd_recovery.py. Each server records protocol events under its PID.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.env.SCOPER_STATE_DIR = nil
local scoper, lsp = require("scoper"), require("scoper.lsp")
local base, role = require("scoper.path").normalize(arg[3]), arg[4]
local root, events = base .. "/project", base .. "/" .. role
local function marker(name)
  return events .. "/" .. name
end
local function set(name)
  assert(vim.fn.writefile({}, marker(name)) == 0)
end
local function wait(label, predicate, timeout)
  assert(vim.wait(timeout or 5000, predicate, 10), label .. ": " .. vim.inspect(lsp.status()))
end
local function logs()
  local paths = {}
  for name, kind in vim.fs.dir(events) do
    if kind == "file" and name:match("^%d+$") then paths[#paths + 1] = marker(name) end
  end
  return paths
end
local function event(path, text)
  return table.concat(vim.fn.readfile(path), "\n"):find(text, 1, true)
end
local function edit(file)
  vim.cmd.edit(vim.fn.fnameescape(root .. "/" .. file .. ".cpp"))
  vim.bo.filetype = "cpp"
  return vim.api.nvim_get_current_buf()
end
local function clients(buf)
  return vim.lsp.get_clients({ name = "clangd", bufnr = buf })
end
local function ready(buf, old)
  local c
  wait("attach", function()
    local active = clients(buf)
    c = active[1]
    return #active == 1 and c.id ~= old and not c:is_stopped()
  end)
  print(role, "client", c.id, "buffer", buf)
  return c
end
local exits = {}
-- Scoper puts its flag before user arguments. Move it past the Python interpreter.
local start = vim.lsp.rpc.start
vim.lsp.rpc.start = function(argv, ...)
  assert(argv[2] == "--compile-commands-dir=" .. root, vim.inspect(argv))
  local cmd = vim.deepcopy(argv)
  local flag = table.remove(cmd, 2)
  table.insert(cmd, flag)
  return start(cmd, ...)
end
vim.lsp.config("clangd", {
  cmd = { arg[1], "-I", arg[2], "server", events },
  filetypes = { "cpp" },
  root_markers = { ".git" },
  on_exit = function(code, _, id)
    exits[id] = code
  end,
})
vim.cmd.cd(vim.fn.fnameescape(root))
scoper.setup({
  executable = false,
  lsp = {
    mode = "selected",
    clangd_args = {},
    watch = false,
    shutdown_timeout_ms = 500,
    exit_timeout_ms = 1200,
  },
})
vim.cmd("runtime plugin/scoper.lua")
vim.lsp.enable("clangd")
local a = edit("a")
local first = ready(a)
local log = assert(logs()[1])
assert(event(log, "--compile-commands-dir=" .. root))
if role == "peer" then
  set("ready")
  wait("peer release", function()
    return vim.uv.fs_stat(base .. "/done") ~= nil
  end, 70000)
  assert(ready(a).id == first.id and #logs() == 1 and not event(log, "shutdown"))
  first:stop()
  wait("peer exit", function()
    return exits[first.id] ~= nil
  end)
  return
end
wait("peer", function()
  return vim.uv.fs_stat(base .. "/peer/ready") ~= nil
end)
local b = edit("b")
assert(ready(b).id == first.id)
set("hold")
-- An existing graceful stop has no escalation timer on either platform.
first:stop(false)
wait("exit notification", function()
  return event(log, "exit")
end)
for _ = 1, 8 do
  vim.cmd.ScoperLspReload()
end
lsp.reload_clangd({ auto = true })
-- A fresh root callback can return another spelling of the same directory.
-- It must not launch a second process while the original client is stopping.
local alias = base .. "/alias"
assert(vim.uv.fs_symlink(root, alias, { dir = true, junction = vim.fn.has("win32") == 1 }))
vim.lsp.config("clangd", { root_dir = alias })
local c = edit("c")
vim.api.nvim_buf_delete(b, { force = true })
wait("bounded stop", function()
  return not lsp._reloading
end)
assert(#logs() == 1, "duplicate clangd launched during shutdown")
local stalled = lsp.status().restart
assert(stalled.state == "stalled" and stalled.clients[1].id == first.id)
assert(stalled.clients[1].acknowledged and stalled.clients[1].exit_sent)
assert(stalled.clients[1].stopping and stalled.clients[1].phase == "exit sent")
assert(not stalled.clients[1].exited and stalled.clients[1].registered)
assert(not stalled.polling)
assert(not exits[first.id] and vim.lsp.get_client_by_id(first.id))
-- Hold an automatic database refresh open across exit and deregistration.
-- Delivering it must recover the original targets even with no clients left.
local prepare, deliver = lsp._filter_async
lsp._filter_async = function(callback, opts)
  deliver = function()
    prepare(callback, opts)
  end
end
lsp.reload_clangd({ auto = true })
lsp._filter_async = prepare
assert(lsp._reloading and deliver)
vim.fn.delete(marker("hold"))
wait("exit during preparation", function()
  local restart = lsp.status().restart
  return exits[first.id] and not vim.lsp.get_client_by_id(first.id) and not restart.polling
end)
deliver()
local second = ready(a, first.id)
assert(ready(c).id == second.id and not vim.api.nvim_buf_is_valid(b))
assert(exits[first.id] == 0 and #logs() == 2)
wait("replacement", function()
  return lsp.status().restart.state == "attached"
end)
assert(second:notify("test/crash", {}))
wait("crash", function()
  return exits[second.id] == 18
    and not vim.lsp.get_client_by_id(second.id)
    and lsp.status().restart.state == "exited"
end)
set("fail-init")
vim.cmd.ScoperLspReload()
wait("initialize failure", function()
  return vim.tbl_contains(exits, 17) and #clients() == 0
end)
wait("missing replacement", function()
  return lsp.status().restart.state == "unattached"
end)
assert(#logs() == 3)
vim.fn.delete(marker("fail-init"))
vim.cmd.ScoperLspReload()
local third = ready(a)
assert(ready(c).id == third.id)
set("silent")
set("hold")
third:stop(false)
vim.cmd.ScoperLspReload()
wait("unresponsive", function()
  return not lsp._reloading
end)
assert(not lsp.status().restart.clients[1].acknowledged and #logs() == 4)
vim.fn.delete(marker("hold"))
local last = ready(c, third.id)
assert(ready(a).id == last.id)
wait("last attachment", function()
  return lsp.status().restart.state == "attached"
end)
-- Leave an active restart for VimLeavePre. Check the server exits before
-- Neovim finishes even when the editor's own LSP wait is shorter.
vim.api.nvim_create_autocmd("VimLeavePre", {
  callback = function()
    wait("exit during quit", function()
      return exits[last.id] ~= nil
    end)
    assert(#logs() == 5)
  end,
})
-- Exit the editor while shutdown is pending. No new launch may follow.
set("hold")
vim.cmd.ScoperLspReload()
assert(lsp._reloading)
vim.fn.delete(marker("hold"))
