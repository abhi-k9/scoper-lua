-- Opt-in smoke test with a trusted clangd. Run from the checkout with -u NONE.
-- A sibling project must keep its original client through build changes.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local Path = require("scoper.path")
local clangd = Path.normalize(assert(arg[1], "pass an absolute path to clangd"))
assert(Path.is_absolute(clangd) and vim.fn.executable(clangd) == 1)
local base = Path.normalize(vim.fn.tempname())
for _, kind in ipairs({ "DATA", "STATE", "CACHE", "CONFIG" }) do
  vim.env["XDG_" .. kind .. "_HOME"] = base .. "/" .. kind
end
vim.env.SCOPER_STATE_DIR = nil
local root, sibling = base .. "/project", base .. "/sibling"
local function source(dir)
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({}, dir .. "/.probe")
  vim.fn.writefile({
    "#if defined(DEBUG_BUILD)",
    "#error SCOPER_DEBUG",
    "#elif defined(RELEASE_BUILD)",
    "#error SCOPER_RELEASE",
    "#else",
    "#error SCOPER_NATIVE",
    "#endif",
  }, dir .. "/source file.cpp")
end
local function database(dir, flag)
  vim.fn.mkdir(dir, "p")
  local rows = {}
  for _, file in ipairs({ "source file.cpp", "excluded.cpp" }) do
    table.insert(rows, {
      directory = root,
      file = file,
      arguments = { "clang++", "-D" .. flag, "-c", file },
    })
  end
  assert(vim.fn.writefile({ vim.json.encode(rows) }, dir .. "/compile_commands.json") == 0)
end

local function edit(dir)
  vim.cmd.edit(vim.fn.fnameescape(dir .. "/source file.cpp"))
  vim.bo.filetype = "cpp"
  return vim.api.nvim_get_current_buf()
end
local function ready(buf, expected)
  local client
  local ok = vim.wait(20000, function()
    local clients = vim.lsp.get_clients({ name = "clangd", bufnr = buf })
    if #clients ~= 1 then return false end
    client = clients[1]
    for _, item in ipairs(vim.diagnostic.get(buf)) do
      if item.message:find(expected, 1, true) then return true end
    end
    return false
  end, 10)
  assert(ok, "expected " .. expected .. ", got " .. vim.inspect(vim.diagnostic.get(buf)))
  return client.id
end

local function exercise()
  source(root)
  source(sibling)
  database(root .. "/build debug", "DEBUG_BUILD")
  database(root .. "/build release", "RELEASE_BUILD")
  vim.lsp.config("clangd", {
    root_markers = { ".probe" },
    filetypes = { "cpp" },
    cmd = { clangd, "-j=2", "--enable-config=false", "--background-index=false" },
  })
  local scoper, state, lsp = require("scoper"), require("scoper.state"), require("scoper.lsp")
  local pipeline = require("scoper.pipeline")
  local launches, worker_cmd = 0, pipeline._worker_cmd
  pipeline._worker_cmd = function(...)
    local cmd = worker_cmd(...)
    assert(Path.key(cmd[1]) == Path.key(arg[2] or vim.v.progpath), "unexpected worker host")
    launches = launches + 1
    return cmd
  end
  local settings = {
    project = { root = root },
    executable = arg[2] and Path.normalize(arg[2]) or false,
    lsp = {
      mode = "filtered",
      startup = "prepare",
      watch = false,
      clangd_args = {},
      debounce_ms = 50,
    },
  }
  scoper.setup(settings)
  state.set_database("build debug")
  state.add_paths("source file.cpp")
  state.set_enabled(true)
  -- Reopen with persisted state and no pending edit timers.
  scoper.setup(settings)
  vim.lsp.enable("clangd")
  local peer = edit(sibling)
  local other = ready(peer, "SCOPER_NATIVE")
  local buf = edit(root)
  local debug_id = ready(buf, "SCOPER_DEBUG")
  assert(debug_id ~= other)
  local function verify(flag)
    local result = lsp.status()
    assert(result.kept == 1 and result.total == 2)
    local rows =
      vim.json.decode(table.concat(vim.fn.readfile(result.dir .. "/compile_commands.json")))
    assert(#rows == 1 and rows[1].arguments[2] == "-D" .. flag)
    assert(ready(peer, "SCOPER_NATIVE") == other)
  end
  verify("DEBUG_BUILD")
  state.set_database("build release")
  local release_id = ready(buf, "SCOPER_RELEASE")
  assert(release_id ~= debug_id)
  verify("RELEASE_BUILD")
  lsp.reload_clangd({ auto = true })
  assert(vim.wait(5000, function()
    return not lsp._reloading
  end))
  assert(ready(buf, "SCOPER_RELEASE") == release_id)
  verify("RELEASE_BUILD")
  assert(launches == 2, "expected exactly one worker per build")
  scoper.dispose()
end
local ok, err = xpcall(exercise, debug.traceback)
for _, client in ipairs(vim.lsp.get_clients()) do
  client:stop(true)
end
vim.wait(5000, function()
  return #vim.lsp.get_clients() == 0
end)
vim.fn.delete(base, "rf")
assert(ok, err)
print("Verified native sibling, gated startup, build switch and unchanged refresh")
