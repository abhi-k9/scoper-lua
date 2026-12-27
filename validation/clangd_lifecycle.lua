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

-- Use the real registry and receipt reader with a local, offline package.
-- Restrict only the server PATH so a system clangd cannot hide a lookup bug.
local function mason_server(path)
  vim.opt.runtimepath:prepend(path)
  local store = base .. "/Mason tools λ"
  package.loaded["fixture-registry"] = { clangd = "fixture-registry.clangd" }
  package.loaded["fixture-registry.clangd"] = {
    schema = "registry+v1",
    name = "clangd",
    description = "Offline fixture",
    homepage = "https://example.org",
    licenses = {},
    languages = {},
    categories = {},
    source = { id = "pkg:generic/clangd@1.0.0", build = { run = "exit 1" } },
    bin = { clangd = "unused" },
  }
  require("mason").setup({
    install_root_dir = store,
    registries = { "lua:fixture-registry" },
    PATH = "skip",
  })
  local registry = require("mason-registry")
  assert(registry.refresh())
  local pkg = registry.get_package("clangd")
  local target = "release A/bin/clangd.exe"
  local exe = vim.fs.joinpath(pkg:get_install_path(), target)
  vim.fn.mkdir(vim.fs.dirname(exe), "p")
  vim.fn.mkdir(store .. "/bin", "p")
  assert(vim.uv.fs_copyfile(clangd, exe))
  assert(vim.fn.writefile({ "@exit /b 1" }, store .. "/bin/clangd.cmd") == 0)
  local receipt = {
    name = "clangd",
    schema_version = "2.0",
    links = { bin = { ["clangd.cmd"] = target } },
  }
  assert(vim.fn.writefile({ vim.json.encode(receipt) }, pkg:get_receipt_path()) == 0)
  local start = vim.lsp.rpc.start
  vim.lsp.rpc.start = function(argv, ...)
    assert(Path.key(argv[1]) == Path.key(exe), vim.inspect(argv))
    assert(vim.tbl_contains(argv, "--background-index=false"))
    print("Launching receipted clangd: " .. vim.inspect(argv))
    return start(argv, ...)
  end
  return { PATH = store .. "/bin" }
end

local Exit = dofile(vim.fs.dirname(vim.fs.abspath(arg[0])) .. "/clangd_exit.lua")
local function exercise()
  source(root)
  source(sibling)
  database(root .. "/build debug", "DEBUG_BUILD")
  database(root .. "/build release", "RELEASE_BUILD")
  vim.lsp.config("clangd", {
    root_markers = { ".probe" },
    on_exit = Exit.record,
    filetypes = { "cpp" },
    cmd_env = arg[3] and mason_server(arg[3]) or nil,
    cmd = {
      arg[3] and "clangd" or clangd,
      "-j=2",
      "--enable-config=false",
      "--background-index=false",
    },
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
    local diagnostic = "SCOPER_" .. flag:gsub("_BUILD$", "")
    local id = ready(buf, diagnostic)
    local report, failure
    scoper.compile_info("source file.cpp", function(info, err)
      report, failure = info, err
    end)
    assert(vim.wait(10000, function()
      return report ~= nil or failure ~= nil
    end))
    assert(report and report.in_filtered and report.entries[1].defines[1] == flag)
    assert(report.effective_database == result.dir .. "/compile_commands.json")
    assert(ready(buf, diagnostic) == id)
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
  return { other, debug_id, release_id }
end
local ok, result = xpcall(exercise, debug.traceback)
local stopped = Exit.shutdown()
vim.fn.delete(base, "rf")
assert(ok, result)
assert(stopped, "clangd failed to shut down")
for _, id in ipairs(result) do
  Exit.check(id)
end
print("Verified native sibling, gated startup, build switch and unchanged refresh")

if not arg[2] then
  local result = vim
    .system({
      vim.v.progpath,
      "--headless",
      "--noplugin",
      "-u",
      "NONE",
      "-i",
      "NONE",
      "-l",
      "validation/project_identity.lua",
      clangd,
    }, { text = true })
    :wait(60000)
  print(result.stdout, result.stderr)
  assert(result.code == 0 and result.signal == 0, "project identity check failed")
end
