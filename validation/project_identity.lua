-- Run with a real clangd in a disposable editor, independently of the worker.
vim.opt.runtimepath:prepend(vim.fn.getcwd())
vim.cmd.runtime("plugin/scoper.lua")
local Path = require("scoper.path")
local Exit = dofile("validation/clangd_exit.lua")
local clangd = Path.normalize(assert(arg[1]))
local base = vim.fn.tempname()
vim.fn.mkdir(base, "p")
base = Path.normalize(assert(vim.uv.fs_realpath(base)))
local root = base .. "/C++ workspace"
for _, kind in ipairs({ "DATA", "STATE", "CACHE", "CONFIG" }) do
  vim.env["XDG_" .. kind .. "_HOME"] = base .. "/" .. kind
end
vim.env.SCOPER_STATE_DIR = nil

local function run(cmd)
  local result = vim.system(cmd, { text = true }):wait(10000)
  assert(result.code == 0 and result.signal == 0, result.stderr)
  return vim.trim(result.stdout)
end

local function alias()
  if Path.is_windows then
    local short = run({
      "python",
      "-c",
      [[
import ctypes, os, sys
buf = ctypes.create_unicode_buffer(32768)
n = ctypes.windll.kernel32.GetShortPathNameW(sys.argv[1], buf, len(buf))
if not 0 < n < len(buf) or not os.path.samefile(buf.value, sys.argv[1]):
    raise RuntimeError("short path does not identify this workspace")
print(buf.value)
]],
      root,
    })
    if Path.key(short) ~= Path.key(root) then return short end
    print("No 8.3 name available, exercising a junction")
  end
  local link = base .. "/alias"
  assert(vim.uv.fs_symlink(root, link, { dir = true, junction = Path.is_windows }))
  local a, b = assert(vim.uv.fs_stat(link)), assert(vim.uv.fs_stat(root))
  assert(a.dev == b.dev and a.ino == b.ino)
  return link
end

local function exercise()
  vim.fn.mkdir(root .. "/build debug", "p")
  run({ "git", "init", "-q", root })
  local project = alias()
  local file = root .. "/main.cpp"
  local options = { dir = true, junction = Path.is_windows }
  local linked = base .. "/tool alias"
  assert(vim.uv.fs_symlink(root, linked, options))
  local tool = Path.is_windows and "scoper.exe" or "scoper"
  assert(vim.fn.writefile({ "untrusted" }, root .. "/" .. tool) == 0)
  assert(vim.uv.fs_chmod(root .. "/" .. tool, 493))
  assert(not Path.find_program(tool, project, linked))
  vim.fn.writefile({
    "int alias_target() { return 42; }",
    "int use() { return alias_target(); }",
    "#ifdef MANAGED",
    "#error MANAGED_BUILD",
    "#else",
    "#error NATIVE_BUILD",
    "#endif",
  }, file)
  vim.fn.writefile({
    vim.json.encode({
      { directory = root, file = file, arguments = { "clang++", "-DMANAGED", "-c", file } },
    }),
  }, root .. "/build debug/compile_commands.json")
  vim.lsp.config("clangd", {
    root_markers = { ".git" },
    filetypes = { "cpp" },
    cmd = { clangd, "--enable-config=false", "--background-index=false", "-j=2" },
    on_exit = Exit.record,
  })
  local system, pid = vim.system
  vim.system = function(argv, ...)
    local proc = system(argv, ...)
    if argv[1] == clangd then pid = proc.pid end
    return proc
  end
  local scoper, lsp = require("scoper"), require("scoper.lsp")
  scoper.setup({
    project = { root = project },
    compilation_database = { path = "build debug" },
    lsp = { mode = "selected", clangd_args = {}, watch = false },
  })
  if Path.is_windows and project:find("~", 1, true) then
    local state = require("scoper.state")
    assert(state.add_paths(file) == 1)
    assert(state.active_scope().include[1] == "main.cpp")
    assert(state.add_paths("main.cpp") == 0)
    assert(state.remove_paths(file) == 1)
    state.add_paths("main.cpp")
    state.set_enabled(true)
    -- A second session opens the expanded spelling. Both editors must use
    -- the same lock, and edits from either side must survive the next save.
    local peer = require("scoper.session").new({ notify = error, changed = function() end })
    assert(peer.load({ root = root }).persisted)
    assert(peer.store().path() == state.store().path())
    assert(peer.is_in_scope(file))
    peer.add_excludes("generated")
    state.add_paths("second.cpp")
    assert(vim.tbl_contains(state.active_scope().exclude, "generated"))
    local original = state.context()
    scoper.patch({ project = { root = root } })
    assert(original.revision == state.context().revision)
    scoper.patch({ project = { root = project } })
  end
  vim.lsp.enable("clangd")
  vim.cmd.edit(vim.fn.fnameescape(file))
  vim.bo.filetype = "cpp"
  local buf = vim.api.nvim_get_current_buf()
  local function inspect()
    local client, diagnostic
    assert(
      vim.wait(15000, function()
        local clients = vim.lsp.get_clients({ name = "clangd", bufnr = buf })
        if lsp._reloading or #clients ~= 1 then return false end
        client = clients[1]
        for _, item in ipairs(vim.diagnostic.get(buf)) do
          diagnostic = item.message:match("%u+_BUILD")
          if diagnostic then return true end
        end
      end, 10),
      vim.inspect(vim.diagnostic.get(buf))
    )
    local command
    if Path.is_windows then
      command = run({
        "pwsh",
        "-NoProfile",
        "-Command",
        ("(Get-CimInstance Win32_Process -Filter 'ProcessId=%d').CommandLine"):format(pid),
      })
    else
      command = run({ "ps", "-ww", "-p", tostring(pid), "-o", "args=" })
    end
    print(vim.inspect({
      project = project,
      root = client.root_dir,
      id = client.id,
      pid = pid,
      buffers = client.attached_buffers,
      command = command,
      diagnostic = diagnostic,
    }))
    assert(client.attached_buffers[buf])
    local function request(method, column)
      local reply, err = client:request_sync("textDocument/" .. method, {
        textDocument = { uri = vim.uri_from_bufnr(buf) },
        position = { line = 1, character = column },
      }, 5000, buf)
      assert(reply and not reply.err, vim.inspect(reply or err))
      return reply.result
    end
    assert(vim.inspect(request("hover", 22)):find("alias_target", 1, true))
    local target = request("definition", 22)[1]
    assert((target.range or target.targetRange).start.line == 0)
    local items = request("completion", 25)
    assert(
      vim.iter(items.items or items):any(function(item)
        return item.label:find("alias_target", 1, true)
      end),
      vim.inspect(items)
    )
    return client.id,
      pid,
      diagnostic == "MANAGED_BUILD" and command:find("--compile-commands-dir=", 1, true)
  end
  local id, process, managed = inspect()
  vim.cmd.ScoperLspReload()
  local next_id, next_process, next_managed = inspect()
  assert(managed and next_managed, "clangd did not use the selected database")
  assert(
    id ~= next_id and process ~= next_process and not vim.lsp.get_client_by_id(id),
    "client was not replaced"
  )
  Exit.check(id)
  scoper.dispose()
  return next_id
end

local ok, result = xpcall(exercise, debug.traceback)
local stopped = Exit.shutdown()
vim.fn.delete(base, "rf")
assert(ok, result)
assert(stopped)
Exit.check(result)
