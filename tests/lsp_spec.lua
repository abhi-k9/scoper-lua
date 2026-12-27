-- tests/lsp_spec.lua
--
-- Unit tests for scoper.lsp: the compile_commands scope filter and its
-- cache, the clangd cmd, and the restart logic. Clients are fakes behind
-- stubbed vim.lsp.get_clients / get_client_by_id, so no clangd is needed.
--
-- The filter rule that is easiest to get wrong: a RELATIVE `file` in a
-- compile_commands entry is resolved against that entry's own `directory`
-- (per the JSON Compilation Database spec), NOT against nvim's cwd.

local Files = dofile("tests/fixtures/files.lua")
local lsp = require("scoper.lsp")
local State = require("scoper.state")
local Path = require("scoper.path")
local Pipeline = require("scoper.pipeline")

-- A throwaway project with build/compile_commands.json (src/a.c, lib/b.c)
-- as the global cwd and loaded state, and stdpath("data") / ("cache") in
-- temp dirs. `sub` puts the project below a temp dir instead of at it.
local function setup_project(sub)
  local base = vim.fn.tempname()
  local p = {
    base = base,
    root = Path.normalize(sub and (base .. "/" .. sub) or base),
    prev = vim.fn.getcwd(),
    env = { vim.env.XDG_DATA_HOME, vim.env.XDG_CACHE_HOME },
    data = vim.fn.tempname(),
    cache = vim.fn.tempname(),
  }
  vim.env.XDG_DATA_HOME, vim.env.XDG_CACHE_HOME = p.data, p.cache
  for _, d in ipairs({ "src", "lib", "build" }) do
    vim.fn.mkdir(p.root .. "/" .. d, "p")
  end
  p.cc = p.root .. "/build/compile_commands.json"
  function p.entry(file)
    return { directory = p.root .. "/build", file = p.root .. "/" .. file, command = "cc -c x.c" }
  end
  function p.write_cc(extra)
    local entries = vim.list_extend({ p.entry("src/a.c"), p.entry("lib/b.c") }, extra or {})
    vim.fn.writefile({ vim.json.encode(entries) }, p.cc)
  end
  p.write_cc()
  vim.fn.chdir(p.root)
  State.load()
  return p
end

local function teardown_project(p)
  vim.fn.chdir(p.prev)
  vim.env.XDG_DATA_HOME, vim.env.XDG_CACHE_HOME = p.env[1], p.env[2]
  for _, d in ipairs({ p.base, p.data, p.cache }) do
    vim.fn.delete(d, "rf")
  end
end

-- The capability probe is synchronous. Only intercept the asynchronous
-- worker launch so call counts track database jobs on either transport.
local function worker_stub(original, run_job)
  return function(cmd, opts, callback)
    if not callback then return original(cmd, opts) end
    return run_job(cmd, callback)
  end
end

local function read_json(file)
  return vim.json.decode(table.concat(vim.fn.readfile(file), "\n"))
end

local function flag(dir)
  return "--compile-commands-dir=" .. Path.normalize(dir)
end

describe("scoper.lsp._reattach", function()
  local is_enabled = vim.lsp.is_enabled
  before_each(function()
    vim.lsp.is_enabled = function(name)
      return name == "clangd"
    end
  end)
  after_each(function()
    vim.lsp.is_enabled = is_enabled
  end)
  it("re-fires ONLY the vim.lsp.enable FileType handlers on C-family buffers", function()
    local lsp_hits, other_hits = 0, 0
    -- vim.lsp.enable() normally owns this group; recreate it for the test.
    local g = vim.api.nvim_create_augroup("nvim.lsp.enable", { clear = false })
    local other = vim.api.nvim_create_augroup("scoper_test_other", { clear = true })
    local id1 = vim.api.nvim_create_autocmd("FileType", {
      group = g,
      callback = function()
        lsp_hits = lsp_hits + 1
      end,
    })
    vim.api.nvim_create_autocmd("FileType", {
      group = other,
      callback = function()
        other_hits = other_hits + 1
      end,
    })

    local cpp = vim.api.nvim_create_buf(true, false)
    vim.bo[cpp].filetype = "cuda" -- also covers the cuda entry
    local txt = vim.api.nvim_create_buf(true, false)
    vim.bo[txt].filetype = "text"
    lsp_hits, other_hits = 0, 0

    lsp._reattach()

    assert.are.equal(1, lsp_hits)
    assert.are.equal(0, other_hits)

    vim.api.nvim_del_autocmd(id1)
    vim.api.nvim_del_augroup_by_id(other)
    vim.api.nvim_buf_delete(cpp, { force = true })
    vim.api.nvim_buf_delete(txt, { force = true })
  end)

  it("re-fires only the buffers it is given", function()
    local g = vim.api.nvim_create_augroup("nvim.lsp.enable", { clear = true })
    local hits = {}
    vim.api.nvim_create_autocmd("FileType", {
      group = g,
      callback = function(ev)
        table.insert(hits, ev.buf)
      end,
    })
    local a, b = vim.api.nvim_create_buf(true, false), vim.api.nvim_create_buf(true, false)
    vim.bo[a].filetype = "c"
    vim.bo[b].filetype = "c"
    hits = {}

    lsp._reattach({ b })

    assert.are.same({ b }, hits)
    vim.api.nvim_del_augroup_by_id(g)
    vim.api.nvim_buf_delete(a, { force = true })
    vim.api.nvim_buf_delete(b, { force = true })
  end)

  it("warns instead when clangd isn't started by vim.lsp.enable()", function()
    -- Another server can own the shared FileType group while clangd is manual.
    local g = vim.api.nvim_create_augroup("nvim.lsp.enable", { clear = true })
    vim.lsp.is_enabled = function(name)
      return name == "lua_ls"
    end
    local buf = vim.api.nvim_create_buf(true, false)
    vim.bo[buf].filetype = "cpp"
    local orig, msg = vim.notify, nil
    vim.notify = function(m)
      msg = m
    end

    lsp._reattach({ buf })

    vim.notify = orig
    assert.is_truthy(msg and msg:find("vim.lsp.enable", 1, true))
    vim.api.nvim_del_augroup_by_id(g)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

describe("scoper.lsp filtered compile_commands", function()
  local p

  before_each(function()
    p = setup_project()
    State.set_enabled(true)
    State.add_paths("src")
  end)

  after_each(function()
    teardown_project(p)
  end)

  -- Exercise the same record reader and scope predicate as a cold worker.
  -- Only src/ is selected and the editor's cwd is the project root.
  local function prepare(entries)
    vim.fn.writefile({ vim.json.encode(entries) }, p.cc)
    return lsp.write_filtered_compile_commands()
  end

  it("resolves each relative file against its own command directory", function()
    local src, lib = p.entry("main.cpp"), p.entry("main.cpp")
    src.file, lib.file = "main.cpp", "main.cpp"
    src.directory, lib.directory = p.root .. "/src", p.root .. "/lib"
    local dir = assert(prepare({ src, lib, src }))
    assert.same({ src, src }, read_json(dir .. "/compile_commands.json"))
  end)

  it("keeps absolute paths and the order of matching commands", function()
    local a, b = p.entry("src/a.c"), p.entry("src/b.c")
    local dir = assert(prepare({ b, p.entry("lib/drop.c"), a }))
    assert.same({ b, a }, read_json(dir .. "/compile_commands.json"))
  end)

  it("compiles one scope predicate for the entire database", function()
    local scope = require("scoper.scope")
    local compile, calls = scope.compile, 0
    scope.compile = function(...)
      calls = calls + 1
      return compile(...)
    end
    local ok, dir, info = pcall(lsp.write_filtered_compile_commands)
    scope.compile = compile
    assert.is_true(ok, dir)
    assert.is_truthy(dir, info)
    assert.equals(1, calls)
  end)

  it("accepts empty databases and both command and arguments records", function()
    local empty = assert(prepare({}))
    assert.same({}, read_json(empty .. "/compile_commands.json"))
    local a, b = p.entry("src/a.c"), p.entry("src/b.c")
    b.command, b.arguments = nil, { "cc", "-c", b.file }
    local dir = assert(prepare({ a, b }))
    assert.same({ a, b }, read_json(dir .. "/compile_commands.json"))
  end)

  it("rejects invalid database and record shapes with a specific reason", function()
    local function rejects(entries, reason)
      local dir, info = prepare(entries)
      assert.is_nil(dir)
      assert.matches(reason, info)
    end
    rejects({ oops = 1 }, "the top level is not a list")
    rejects({ "wrong" }, "entry 1 is not an object")
    rejects({ { file = "a.c", command = "cc" } }, "entry 1 has no file or directory")
    rejects({ { directory = p.root, command = "cc" } }, "entry 1 has no file or directory")
    rejects({ { file = "a.c", directory = p.root } }, "entry 1 has neither a command nor a list")
  end)

  it("rejects invalid arguments outside the scope and preserves the last good output", function()
    local good, bad = p.entry("src/a.c"), p.entry("lib/b.c")
    local previous = assert(prepare({ good }))
    bad.command, bad.arguments = nil, { "cc", 1 }
    local dir, info = prepare({ good, bad })
    assert.is_nil(dir)
    assert.matches("entry 2 has neither a command nor a list of arguments", info)
    assert.same({ good }, read_json(previous .. "/compile_commands.json"))
  end)

  it("publishes a stable digest independent of JSON object key order", function()
    local entry = p.entry("src/a.c")
    entry.arguments = { "cc", "-DFIRST", "-DSECOND", "-c", entry.file }
    entry.metadata = { z = "last", a = "first" }
    vim.fn.writefile({ vim.json.encode({ entry }) }, p.cc)
    local dir = assert(lsp.write_filtered_compile_commands())
    local canonical = vim.json.encode({ entry }, { sort_keys = true })
    assert.equals(vim.fn.sha256(canonical), vim.fs.basename(dir))
    assert.same({ canonical }, vim.fn.readfile(dir .. "/compile_commands.json"))
  end)

  it("reuses a complete peer publication when replacing it is refused", function()
    local util = require("scoper.util")
    local write = util.atomic_write
    local refused = false
    util.atomic_write = function(path, lines)
      if path:match("/objects/.+/compile_commands%.json$") then
        assert(write(path, lines))
        refused = true
        return false, "rename failed: EPERM"
      end
      return write(path, lines)
    end
    local ok, dir, info = pcall(lsp.write_filtered_compile_commands)
    util.atomic_write = write
    assert.is_true(ok, dir)
    assert.is_true(refused)
    assert.is_string(dir, info)
    assert.same({ p.entry("src/a.c") }, read_json(dir .. "/compile_commands.json"))
  end)

  it("rebuilds when a bracket component changes from a class to a literal directory", function()
    State.clear_active()
    local outside = Path.normalize(p.data)
    local literal = outside .. "/project[ab]"
    local wildcard = outside .. "/projecta"
    vim.fn.mkdir(wildcard, "p")
    local entries = { p.entry("x.c"), p.entry("x.c") }
    entries[1].file, entries[2].file = literal .. "/x.c", wildcard .. "/x.c"
    vim.fn.writefile({ vim.json.encode(entries) }, p.cc)
    State.add_paths(literal .. "/**/*.c")
    local first = assert(lsp.write_filtered_compile_commands())
    assert.same({ entries[2] }, read_json(first .. "/compile_commands.json"))
    vim.fn.mkdir(literal, "p")
    local second = assert(lsp.write_filtered_compile_commands())
    assert.same({ entries[1] }, read_json(second .. "/compile_commands.json"))
    assert.same({ entries[2] }, read_json(first .. "/compile_commands.json"))
  end)

  it("rejects a complete JSON prefix followed by a raw NUL", function()
    local dir = assert(lsp.write_filtered_compile_commands())
    local before = vim.fn.readfile(dir .. "/compile_commands.json", "b")
    vim.fn.writefile({ "[]\ntrailing" }, p.cc, "b")
    local output, reason = lsp.write_filtered_compile_commands()
    assert.is_nil(output)
    assert.matches("not valid JSON", reason)
    assert.same(before, vim.fn.readfile(dir .. "/compile_commands.json", "b"))
  end)

  it("writes the entries in scope and points clangd at them", function()
    local dir, info, changed = lsp.write_filtered_compile_commands()
    assert.is_truthy(info:find("1/2 entries kept", 1, true))
    assert.is_true(changed)
    local out = read_json(dir .. "/compile_commands.json")
    assert.equals(1, #out)
    assert.equals(flag(dir), lsp.clangd_cmd()[2])
  end)

  it(
    "filters an exclude-only scope, caches it and restores unrestricted disabled behavior",
    function()
      State.clear_active()
      State.add_excludes("lib/**")
      local dir = lsp.write_filtered_compile_commands()
      assert.same({ p.entry("src/a.c") }, read_json(dir .. "/compile_commands.json"))
      local cached, info = lsp.write_filtered_compile_commands()
      assert.equals(dir, cached)
      assert.is_truthy(info:find("(cached)", 1, true))
      State.add_excludes("**")
      local empty = lsp.write_filtered_compile_commands()
      assert.same({}, read_json(empty .. "/compile_commands.json"))
      State.set_enabled(false)
      assert.is_nil(lsp.write_filtered_compile_commands())
      assert.equals(flag(p.root .. "/build"), lsp.clangd_cmd()[2])
      assert.equals(2, #read_json(p.cc))
    end
  )

  it("keeps full and filtered copies of a renamed database separate across toggles", function()
    local named = p.root .. "/build/commands.json"
    assert(vim.uv.fs_copyfile(p.cc, named))
    State.set_database(named)
    local filtered = assert(lsp.write_filtered_compile_commands())
    assert.equals(1, #read_json(filtered .. "/compile_commands.json"))
    State.set_enabled(false)
    assert.is_nil(lsp.write_filtered_compile_commands({ stale_ok = true }))
    local full = assert(lsp.write_filtered_compile_commands())
    assert.equals(2, #read_json(full .. "/compile_commands.json"))
    State.set_enabled(true)
    assert.equals(filtered, lsp.write_filtered_compile_commands({ stale_ok = true }))
    assert.equals(2, #read_json(full .. "/compile_commands.json"))
  end)

  it("reuses the previous result while nothing changed", function()
    lsp.write_filtered_compile_commands()
    local _, info, changed = lsp.write_filtered_compile_commands()
    assert.is_truthy(info:find("(cached)", 1, true))
    assert.is_false(changed)
  end)

  it("repairs a truncated cached database instead of blessing its damaged size", function()
    local dir = lsp.write_filtered_compile_commands()
    local output = dir .. "/compile_commands.json"
    vim.fn.writefile({ "[" }, output)

    local _, _, changed = lsp.write_filtered_compile_commands()

    assert.is_true(changed)
    assert.equals(1, #read_json(output))
    local _, info = lsp.write_filtered_compile_commands()
    assert.is_truthy(info:find("(cached)", 1, true))
  end)

  it("repairs same-size external edits to a cached database", function()
    local dir = lsp.write_filtered_compile_commands()
    local output = dir .. "/compile_commands.json"
    local original = vim.fn.readfile(output)
    local changed = original[1]:gsub("src/a%.c", "src/z.c")
    assert.equals(#original[1], #changed)
    vim.fn.writefile({ changed }, output)
    local future = os.time() + 2
    vim.uv.fs_utime(output, future, future)

    local _, _, repaired = lsp.write_filtered_compile_commands()

    assert.is_true(repaired)
    assert.same(original, vim.fn.readfile(output))
  end)

  it("rebuilds corrupt metadata instead of raising from its stamp or counters", function()
    local dir = lsp.write_filtered_compile_commands()
    local meta_path = vim.fs.dirname(vim.fs.dirname(dir)) .. "/.scoper-meta.json"
    local meta = read_json(meta_path)
    meta.out_stamp = 42
    vim.fn.writefile({ vim.json.encode(meta) }, meta_path)
    assert.is_string(lsp.write_filtered_compile_commands())
    meta = read_json(meta_path)
    meta.kept = "invalid"
    vim.fn.writefile({ vim.json.encode(meta) }, meta_path)
    assert.is_string(lsp.write_filtered_compile_commands())
    local _, info = lsp.write_filtered_compile_commands()
    assert.is_truthy(info:find("(cached)", 1, true))
  end)

  it("does not serve a known-truncated database while its refresh is pending", function()
    local dir = lsp.write_filtered_compile_commands()
    vim.fn.writefile({ "[" }, dir .. "/compile_commands.json")

    local stale_dir, info, _, stale = lsp.write_filtered_compile_commands({ stale_ok = true })

    assert.is_nil(stale_dir)
    assert.equals("filter pending", info)
    assert.is_true(stale)
  end)

  it("isolates changed scope contents even when they filter to the same entries", function()
    local old_dir = lsp.write_filtered_compile_commands()
    State.add_excludes("**/nothing/**")
    local dir, info, changed = lsp.write_filtered_compile_commands()
    assert.is_nil(info:find("(cached)", 1, true))
    assert.is_true(changed)
    assert.is_not.equal(old_dir, dir)
    assert.are.same(
      read_json(old_dir .. "/compile_commands.json"),
      read_json(dir .. "/compile_commands.json")
    )

    State.remove_excludes("**/nothing/**")
    local restored, cached = lsp.write_filtered_compile_commands()
    assert.equals(old_dir, restored)
    assert.is_truthy(cached:find("(cached)", 1, true))
  end)

  it("keeps divergent same-named scopes isolated when their writes interleave", function()
    local Util = require("scoper.util")
    local original_write, interleaved, other_dir = Util.atomic_write, false, nil
    Util.atomic_write = function(path, lines)
      local ok, err = original_write(path, lines)
      if not interleaved and path:match("/compile_commands%.json$") then
        interleaved = true
        -- Another instance loaded a different include list for "default"
        -- and completes both its writes before this writer saves metadata.
        State.clear_active()
        State.add_paths("lib")
        other_dir = lsp.write_filtered_compile_commands()
        State.clear_active()
        State.add_paths("src")
      end
      return ok, err
    end
    local ok, dir = pcall(lsp.write_filtered_compile_commands)
    Util.atomic_write = original_write

    assert.is_true(ok, dir)
    assert.is_true(interleaved)
    assert.is_not.equal(other_dir, dir)
    assert.equals(p.root .. "/src/a.c", read_json(dir .. "/compile_commands.json")[1].file)
    assert.equals(p.root .. "/lib/b.c", read_json(other_dir .. "/compile_commands.json")[1].file)
    local _, cached = lsp.write_filtered_compile_commands()
    assert.is_truthy(cached:find("(cached)", 1, true))
  end)

  it("does not let an older source generation overwrite a newer worker result", function()
    local Util = require("scoper.util")
    local original_write, interleaved, newer_dir = Util.atomic_write, false, nil
    Util.atomic_write = function(path, lines)
      if not interleaved and path:match("/compile_commands%.json$") then
        interleaved = true
        p.write_cc({ p.entry("src/new.c") })
        newer_dir = lsp.write_filtered_compile_commands()
      end
      return original_write(path, lines)
    end
    local ok, dir = pcall(lsp.write_filtered_compile_commands)
    Util.atomic_write = original_write

    assert.is_true(ok, dir)
    assert.is_true(interleaved)
    assert.equals(2, #read_json(newer_dir .. "/compile_commands.json"))
    assert.equals(newer_dir, dir)
    local _, cached = lsp.write_filtered_compile_commands()
    assert.is_truthy(cached:find("(cached)", 1, true))
  end)

  it("retries a source changed after worker completion before delivering the result", function()
    local original, calls, delivered, result = vim.system, 0, 0, nil
    vim.system = worker_stub(original, function(cmd, callback)
      calls = calls + 1
      local job = read_json(cmd[#cmd - 1])
      local output = require("scoper.cdb").run(job)
      if calls == 1 then p.write_cc({ p.entry("src/new.c") }) end
      vim.fn.writefile({ vim.json.encode(output) }, cmd[#cmd])
      callback({ code = 0 })
    end)
    local ok, err = pcall(lsp._filter_async, function(dir)
      delivered, result = delivered + 1, dir
    end)
    vim.wait(3000, function()
      return delivered == 1
    end)
    vim.system = original

    assert.is_true(ok, err)
    assert.equals(1, delivered)
    assert.equals(2, calls)
    assert.equals(2, #read_json(result .. "/compile_commands.json"))
  end)

  it("recovers strict preparation when a concurrent publisher replaces the output", function()
    local original, calls, delivered = vim.system, 0, nil
    vim.system = worker_stub(original, function(cmd, callback)
      calls = calls + 1
      local output = require("scoper.cdb").run(read_json(cmd[#cmd - 1]))
      if calls == 1 then
        local path = output.dir .. "/compile_commands.json"
        assert(require("scoper.util").atomic_write(path, vim.fn.readfile(path)))
      end
      vim.fn.writefile({ vim.json.encode(output) }, cmd[#cmd])
      callback({ code = 0 })
    end)
    local ok, err = pcall(lsp._filter_async, function(dir)
      delivered = { dir = dir }
    end, { no_sync = true })
    vim.wait(1000, function()
      return delivered ~= nil
    end)
    vim.system = original
    assert.is_true(ok, err)
    assert.is_string(delivered.dir)
    assert.equals(2, calls)
  end)

  it("retries a worker failure when the source is replaced before delivery", function()
    local original, calls, delivered, result = vim.system, 0, false, nil
    vim.system = worker_stub(original, function(cmd, callback)
      calls = calls + 1
      local output
      if calls == 1 then
        output = { info = "compile_commands.json is not valid JSON" }
        p.write_cc({ p.entry("src/new.c") })
      else
        output = require("scoper.cdb").run(read_json(cmd[#cmd - 1]))
      end
      vim.fn.writefile({ vim.json.encode(output) }, cmd[#cmd])
      callback({ code = 0 })
    end)
    local ok, err = pcall(lsp._filter_async, function(dir)
      delivered, result = true, dir
    end)
    vim.wait(1000, function()
      return delivered
    end)
    vim.system = original

    assert.is_true(ok, err)
    assert.equals(2, calls)
    assert.is_string(result)
    assert.equals(2, #read_json(result .. "/compile_commands.json"))
  end)

  it("rejects incomplete worker replies and outputs removed before delivery", function()
    local original = vim.system
    local ok, err = pcall(function()
      for _, incomplete in ipairs({ true, false }) do
        vim.system = worker_stub(original, function(cmd, callback)
          local reply = {}
          if not incomplete then
            reply = require("scoper.cdb").run(read_json(cmd[#cmd - 1]))
            assert(vim.uv.fs_unlink(reply.dir .. "/compile_commands.json"))
          end
          vim.fn.writefile({ vim.json.encode(reply) }, cmd[#cmd])
          callback({ code = 0 })
        end)
        local received
        lsp._filter_async(function(dir, info)
          received = { dir = dir, info = info }
        end, { no_sync = true })
        assert.is_true(vim.wait(1000, function()
          return received ~= nil
        end))
        assert.is_nil(received.dir)
        assert.matches("background preparation failed", received.info)
      end
    end)
    vim.system = original
    assert.is_true(ok, err)
  end)

  it("bounds retries when a source keeps changing during background delivery", function()
    local original, calls, delivered, result = vim.system, 0, 0, nil
    vim.system = worker_stub(original, function(cmd, callback)
      calls = calls + 1
      local job = read_json(cmd[#cmd - 1])
      local output = require("scoper.cdb").run(job)
      p.write_cc({ p.entry("src/new" .. calls .. ".c") })
      vim.fn.writefile({ vim.json.encode(output) }, cmd[#cmd])
      callback({ code = 0 })
    end)
    local ok, err = pcall(lsp._filter_async, function(dir, info)
      delivered, result = delivered + 1, { dir = dir, info = info }
    end)
    vim.wait(3000, function()
      return delivered == 1
    end)
    vim.system = original

    assert.is_true(ok, err)
    assert.equals(1, delivered)
    assert.equals(2, calls)
    assert.is_nil(result.dir)
    assert.matches("kept changing", result.info)
  end)

  it("reports a change when the database changes what's in scope", function()
    lsp.write_filtered_compile_commands()
    p.write_cc({ p.entry("src/c.c") })
    local _, info, changed = lsp.write_filtered_compile_commands()
    assert.is_truthy(info:find("2/3 entries kept", 1, true))
    assert.is_true(changed)
  end)

  it("hands out the previous result on request while the database is newer", function()
    local dir = lsp.write_filtered_compile_commands()
    p.write_cc({ p.entry("src/c.c") })
    local dir2, info, changed, stale = lsp.write_filtered_compile_commands({ stale_ok = true })
    assert.equals(dir, dir2)
    assert.is_true(stale)
    assert.is_false(changed)
    assert.is_truthy(info:find("refresh pending", 1, true))
    assert.equals(1, #read_json(dir .. "/compile_commands.json"))
  end)

  it("doesn't let an exclude match the folders the project lives in", function()
    teardown_project(p)
    p = setup_project("build/proj")
    State.set_enabled(true)
    State.add_paths({ "src", "lib" })
    State.add_excludes("**/build/**")
    p.write_cc({ p.entry("build/gen.c") })
    local _, info = lsp.write_filtered_compile_commands()
    assert.is_truthy(info:find("2/3 entries kept", 1, true))
  end)

  -- Runs _filter_async to completion; returns its four values. `started`
  -- runs right after the call, before the result can have arrived.
  local function filter_async(started)
    local got
    lsp._filter_async(function(...)
      got = { n = select("#", ...), ... }
    end)
    if started then started(got) end
    vim.wait(10000, function()
      return got ~= nil
    end, 10)
    assert.is_table(got, "background filter never finished")
    return unpack(got, 1, got.n)
  end

  it("filters in a background process without blocking the caller", function()
    local dir, info, changed = filter_async(function(got)
      assert.is_nil(got)
    end)
    assert.is_truthy(info:find("1/2 entries kept", 1, true))
    assert.is_true(changed)
    assert.equals(1, #read_json(dir .. "/compile_commands.json"))
    assert.are.same({}, Files.matching(vim.fs.dirname(vim.fs.dirname(dir)), "^%.scoper%-job%-"))
    local _, info2, changed2 = lsp.write_filtered_compile_commands()
    assert.is_truthy(info2:find("(cached)", 1, true))
    assert.is_false(changed2)
  end)

  it("skips synchronous fallback if the failed worker belongs to an old scope", function()
    local cdb = require("scoper.cdb")
    local original_run, original_cmd = cdb.run, Pipeline._worker_cmd
    local runs = 0
    cdb.run = function(...)
      runs = runs + 1
      return original_run(...)
    end
    Pipeline._worker_cmd = function()
      return { vim.v.progpath, "--clean", "--headless", "+cquit 1" }
    end
    local ok, dir, _, _, _, obsolete = pcall(filter_async, function()
      State.add_paths({ "lib" })
    end)
    cdb.run, Pipeline._worker_cmd = original_run, original_cmd
    assert.is_true(ok, tostring(dir))
    assert.is_true(obsolete)
    assert.equals(0, runs)
  end)

  it("answers a cache hit immediately and preserves the last worker outcome", function()
    assert(filter_async())
    local status = lsp.status()
    assert.equals("ok", status.worker.outcome)
    status.worker.outcome = "caller edit"
    local info
    lsp._filter_async(function(_, i)
      info = i
    end)
    assert.is_truthy(info:find("(cached)", 1, true))
    assert.equals("ok", lsp.status().worker.outcome)
  end)

  it("filters in this Neovim when the background process can't start", function()
    local orig_cmd, orig_notify = Pipeline._worker_cmd, vim.notify
    Pipeline._worker_cmd = function()
      return { "scoper-no-such-program" }
    end
    vim.notify = function() end
    local ok, dir, info, changed = pcall(filter_async)
    Pipeline._worker_cmd, vim.notify = orig_cmd, orig_notify
    assert.is_true(ok, dir)
    assert.is_truthy(info:find("1/2 entries kept", 1, true))
    assert.is_true(changed)
    assert.equals(1, #read_json(dir .. "/compile_commands.json"))
  end)
end)

describe("scoper.lsp.clangd_cmd", function()
  local p, orig_extra

  before_each(function()
    p = setup_project()
    orig_extra = lsp._extra_args
  end)

  after_each(function()
    lsp._extra_args = orig_extra
    teardown_project(p)
  end)

  it("points clangd at the project's own database while scoping is off", function()
    local cmd, info = lsp.clangd_cmd()
    assert.equals(flag(p.root .. "/build"), cmd[2])
    assert.is_truthy(info:find("disabled", 1, true))
  end)

  it("leaves clangd to its own discovery without a database", function()
    vim.fn.delete(p.cc)
    local cmd, info = lsp.clangd_cmd()
    for _, arg in ipairs(cmd) do
      assert.is_nil(arg:find("--compile-commands-dir", 1, true))
    end
    assert.is_truthy(info:find("built-in discovery", 1, true))
  end)

  it("rejects a driver path that clangd would split into two trust patterns", function()
    local config = require("scoper").config.lsp
    local previous = config.query_drivers
    config.query_drivers = { "/tools/build,debug/compiler" }
    local ok, err = pcall(lsp.clangd_cmd)
    config.query_drivers = previous
    assert.is_false(ok)
    assert.matches("without commas", err)
  end)

  it("keeps extra args for later reloads until new ones are passed", function()
    local args = { "--query-driver=/usr/bin/gcc" }
    lsp.clangd_cmd(args)
    args[1] = "--log=error"
    assert.has_error(function()
      lsp.clangd_cmd({ 42 })
    end)
    assert.is_true(vim.tbl_contains(lsp.clangd_cmd(), "--query-driver=/usr/bin/gcc"))
    lsp.clangd_cmd({})
    assert.is_false(vim.tbl_contains(lsp.clangd_cmd(), "--query-driver=/usr/bin/gcc"))
  end)
end)

describe("scoper.lsp clangd config", function()
  local p, orig_executable, orig_start, started, orig_find

  before_each(function()
    p = setup_project()
    orig_find = Path.find_program
    Path.find_program = function()
      return "clangd"
    end
    orig_executable, orig_start = vim.fn.executable, vim.lsp.rpc.start
    vim.fn.executable = function()
      return 1
    end
    started = {}
    vim.lsp.rpc.start = function(cmd, _, opts)
      table.insert(started, { cmd = cmd, opts = opts })
      return {}
    end
  end)

  after_each(function()
    Path.find_program = orig_find
    vim.fn.executable, vim.lsp.rpc.start = orig_executable, orig_start
    pcall(vim.api.nvim_del_augroup_by_name, "scoper_clangd_cmd")
    teardown_project(p)
  end)

  -- What the configured cmd starts for a client rooted at `root_dir`.
  local function spawn(root_dir, cmd_cwd)
    local cmd = vim.lsp.config.clangd.cmd
    assert.is_function(cmd)
    cmd({}, { root_dir = root_dir, cmd_cwd = cmd_cwd })
    return started[#started]
  end

  it("refuses an implicit project executable before starting the RPC transport", function()
    Path.find_program = function()
      return nil
    end
    lsp._apply({ "clangd" })
    local ok, err = pcall(spawn, p.root)
    assert.is_false(ok)
    assert.matches("absolute lsp.cmd", err)
    assert.same({}, started)
    lsp._apply({ vim.v.progpath, "--version" })
    assert.equals(vim.v.progpath, spawn(p.root).cmd[1])
  end)

  it("gives this project's clangd the scoped cmd and other projects the plain one", function()
    local scoped = { "clangd", "--compile-commands-dir=/cache/x" }
    lsp._apply(scoped)
    local mine = spawn(p.root .. "/src")
    assert.are.same(scoped, mine.cmd)
    assert.is_false(vim.tbl_contains(spawn(nil).cmd, "--compile-commands-dir=/cache/x"))
    local other = spawn(Path.is_windows and "z:/elsewhere" or "/elsewhere").cmd
    assert.equals("clangd", other[1])
    assert.is_false(vim.tbl_contains(other, "--compile-commands-dir=/cache/x"))
  end)

  it("rejects missing roots, nested repositories and worktree files in either direction", function()
    local database_flag = "--compile-commands-dir=/cache/x"
    local nested = p.root .. "/src"
    vim.fn.mkdir(nested .. "/.git", "p")
    vim.fn.writefile({ "gitdir: ../.git/worktrees/lib" }, p.root .. "/lib/.git")
    lsp._apply({ "clangd", database_flag })
    for _, dir in ipairs({ nested, p.root .. "/lib", p.root .. "/missing", p.root .. "-other" }) do
      assert.is_false(vim.tbl_contains(spawn(dir).cmd, database_flag))
    end
    State.initialize(nested)
    lsp._apply({ "clangd", database_flag })
    assert.is_false(vim.tbl_contains(spawn(p.root).cmd, database_flag))
  end)

  it("checks both directions through a live link and rejects a retargeted root", function()
    local alias = p.data .. "/linked"
    local other = p.data .. "/other"
    local options = { dir = true, junction = Path.is_windows }
    vim.fn.mkdir(other, "p")
    assert(vim.uv.fs_symlink(p.root, alias, options))
    local cmd = { "clangd", "--compile-commands-dir=/cache/x" }
    lsp._apply(cmd)
    assert.same(cmd, spawn(alias).cmd)
    State.initialize(alias)
    lsp._apply(cmd)
    assert.same(cmd, spawn(p.root).cmd)
    assert.equals(0, vim.fn.delete(alias))
    assert(vim.uv.fs_symlink(other, alias, options))
    assert.is_false(vim.tbl_contains(spawn(other).cmd, cmd[2]))
    assert.is_false(vim.tbl_contains(spawn(alias).cmd, cmd[2]))
    assert.is_nil(lsp.status().effective)
    assert.equals(0, vim.fn.delete(alias))
  end)

  it("does not apply a previous project's command before the new one is ready", function()
    local other = Path.normalize(p.data .. "/other")
    vim.fn.mkdir(other, "p")
    local build_flag = "--compile-commands-dir=" .. p.root .. "/build"
    lsp._apply({ "clangd", build_flag })
    State.initialize(other)
    assert.is_false(vim.tbl_contains(spawn(other).cmd, build_flag))
    assert.is_false(vim.tbl_contains(spawn(nil).cmd, build_flag))
    assert.is_nil(lsp.status().effective)
  end)

  it("keeps the native clangd working directory and honors an explicit override", function()
    -- Ask this editor's argv launcher what it would pass to the transport.
    -- Stop at that boundary so the test needs no installed language server.
    local native, capture = nil, vim.lsp.rpc.start
    vim.lsp.rpc.start = function(_, _, opts)
      native = opts
      error("finished native cwd probe")
    end
    vim.lsp.start({ name = "scoper-cwd-probe", cmd = { "clangd" }, root_dir = p.root }, {
      attach = false,
      silent = true,
    })
    vim.lsp.rpc.start = capture
    assert.is_table(native)
    lsp._apply({ "clangd" })
    assert.equals(native.cwd, spawn(p.root).opts.cwd)
    assert.equals(p.root .. "/src", spawn(p.root, p.root .. "/src").opts.cwd)
    assert.is_nil(spawn(nil).opts.cwd)
  end)

  it("uses the newest cmd for a clangd started later", function()
    lsp._apply({ "clangd", "--one" })
    local cmd = vim.lsp.config.clangd.cmd
    lsp._apply({ "clangd", "--two" })
    cmd({}, { root_dir = p.root })
    assert.are.same({ "clangd", "--two" }, started[#started].cmd)
  end)

  it("installs a plain list when clangd isn't installed", function()
    vim.fn.executable = function()
      return 0
    end
    lsp._apply({ "clangd", "--x" })
    assert.are.same({ "clangd", "--x" }, vim.lsp.config.clangd.cmd)
  end)

  it("installs the per-project cmd in the first C buffer after clangd turns up", function()
    local found = 0
    vim.fn.executable = function()
      return found
    end
    lsp._apply({ "clangd", "--x" })
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "c"
    assert.are.same({ "clangd", "--x" }, vim.lsp.config.clangd.cmd)
    found = 1
    vim.bo[buf].filetype = "cpp"
    assert.are.same({ "clangd", "--x" }, spawn(p.root).cmd)
    assert.are.same({}, vim.api.nvim_get_autocmds({ group = "scoper_clangd_cmd" }))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)

describe("scoper.lsp restart", function()
  local p, saved, alive, clients, notes, reattached
  local next_id = 100

  local function fake_client(root, bufs)
    next_id = next_id + 1
    local c = { id = next_id, name = "clangd", root_dir = root, attached_buffers = bufs or {} }
    function c.is_stopped()
      return c.stopped_with ~= nil
    end
    function c:stop(timeout)
      self.stopped_with = timeout
      self.stop_calls = (self.stop_calls or 0) + 1
    end
    alive[c.id] = c
    table.insert(clients, c)
    return c
  end

  local function exit(c)
    alive[c.id] = nil
  end

  local function settle()
    vim.wait(1000, function()
      return not lsp._reloading
    end, 5)
  end

  before_each(function()
    p = setup_project()
    saved = {
      get_clients = vim.lsp.get_clients,
      get_client_by_id = vim.lsp.get_client_by_id,
      notify = vim.notify,
      reattach = lsp._reattach,
      timing = lsp._timing,
      config = vim.deepcopy(require("scoper").config.lsp),
    }
    alive, clients, notes, reattached = {}, {}, {}, nil
    vim.lsp.get_clients = function(filter)
      return vim.tbl_filter(function(c)
        return alive[c.id] ~= nil
          and (filter == nil or filter.bufnr == nil or c.attached_buffers[filter.bufnr] ~= nil)
      end, clients)
    end
    vim.lsp.get_client_by_id = function(id)
      return alive[id]
    end
    vim.notify = function(msg, level)
      table.insert(notes, { msg = msg, level = level })
    end
    lsp._reattach = function(bufs)
      reattached = bufs
    end
    require("scoper").config.lsp.shutdown_timeout_ms = nil
    require("scoper").config.lsp.exit_timeout_ms = nil
    lsp._timing = { poll = 5, grace = 40, kill = 40 }
    lsp._reloading, lsp._pending, lsp._applied_cmd = false, false, nil
  end)

  after_each(function()
    vim.lsp.get_clients, vim.lsp.get_client_by_id = saved.get_clients, saved.get_client_by_id
    vim.notify, lsp._reattach, lsp._timing = saved.notify, saved.reattach, saved.timing
    require("scoper").config.lsp = saved.config
    teardown_project(p)
  end)

  it("keeps clangd alive during an incomplete build and retries a repaired source", function()
    local mine = fake_client(p.root)
    State.add_paths("src")
    State.set_enabled(true)
    vim.fn.writefile({ "[{" }, p.cc)
    lsp.reload_clangd({ auto = true })
    assert.is_true(vim.wait(10000, function()
      return not lsp._reloading
    end))
    assert.is_nil(mine.stopped_with)
    assert.equals("invalid_database", lsp.status().reason)
    p.write_cc()
    lsp.reload_clangd({ auto = true })
    assert.is_true(vim.wait(10000, function()
      return mine.stopped_with ~= nil
    end, 5))
    exit(mine)
    settle()
    local status = lsp.status()
    assert.equals("ready", status.freshness)
    assert.same({ p.entry("src/a.c") }, read_json(status.dir .. "/compile_commands.json"))
  end)

  it("restarts only this project's clangd, and re-attaches once it has exited", function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, p.root .. "/src/a.c")
    vim.bo[buf].filetype = "c"
    local mine = fake_client(p.root, { [buf] = "c" })
    local theirs = fake_client(Path.is_windows and "z:/other" or "/other")

    lsp.reload_clangd()
    assert.equals(lsp._timing.grace, mine.stopped_with)
    assert.is_nil(theirs.stopped_with)
    exit(mine)
    settle()

    assert.are.same({ buf }, reattached)
    assert.is_nil(notes[#notes].msg:find("restarted", 1, true)) -- no verified replacement
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it("requires an attached project buffer before restarting a shared ancestor", function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, p.root .. "/src/new.cpp")
    State.initialize(p.root .. "/src")
    local mine = fake_client(p.root, { [buf] = "cpp" })
    local other = fake_client(p.root)
    lsp.reload_clangd()
    exit(mine)
    settle()
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.equals(1, mine.stop_calls)
    assert.is_nil(other.stopped_with)
  end)

  it("leaves rootless clients and linked external checkouts running", function()
    local other = p.data .. "/elsewhere"
    local link = p.root .. "/linked"
    vim.fn.mkdir(other, "p")
    assert(vim.uv.fs_symlink(other, link, { dir = true, junction = Path.is_windows }))
    local external, single = fake_client(link), fake_client(nil)
    lsp.reload_clangd()
    settle()
    assert.is_nil(external.stopped_with)
    assert.is_nil(single.stopped_with)
    assert.equals(0, vim.fn.delete(link))
  end)

  it("neither waits for nor stops a clangd started during the restart", function()
    local mine = fake_client(p.root)
    lsp.reload_clangd()
    local fresh = fake_client(p.root)
    exit(mine)
    settle()
    assert.is_nil(fresh.stopped_with)
    assert.is_nil(notes[#notes].msg:find("restarted", 1, true)) -- no verified replacement
  end)

  it("skips the re-attach while a stopped clangd is still alive", function()
    fake_client(p.root)
    lsp.reload_clangd()
    settle()
    assert.is_false(lsp._reloading)
    assert.is_nil(reattached)
    assert.equals(vim.log.levels.WARN, notes[#notes].level)
  end)

  it("keeps a running client when the configured absolute executable is missing", function()
    local mine = fake_client(p.root)
    require("scoper").config.lsp.cmd = { p.root .. "/missing-clangd" }
    lsp.reload_clangd()
    settle()
    assert.is_nil(mine.stopped_with)
    assert.is_false(lsp._reloading)
    assert.equals(1, #notes)
    assert.is_truthy(notes[1].msg:find("missing-clangd", 1, true))
  end)

  it("checks a busy editor once when scheduled callbacks can run again", function()
    local checks, drained = 0, false
    local cancel = require("scoper.clangd").poll(2, 2000, function()
      checks = checks + 1
    end, function() end)
    -- Pump libuv while ordinary scheduled callbacks are blocked. The marker
    -- runs after everything queued during that interval, before a new check.
    vim.wait(60, function()
      return false
    end, 1, true)
    vim.schedule(function()
      cancel()
      drained = true
    end)
    assert.is_true(vim.wait(1000, function()
      return drained
    end, 1))
    assert.equals(1, checks)
  end)

  it("requires deregistration and managed exit in either order", function()
    local clangd = require("scoper.clangd")
    local mine = fake_client(p.root)
    local record = { id = mine.id, exited = true }
    assert.are.same({ mine.id }, clangd.remaining({ record }))
    record.exited = false
    exit(mine)
    assert.are.same({ mine.id }, clangd.remaining({ record }))
    record.exited = true
    assert.are.same({}, clangd.remaining({ record }))
  end)

  it("recovers a delayed exit beyond the old budget without duplicate stops", function()
    local cfg = require("scoper").config.lsp
    cfg.shutdown_timeout_ms, cfg.exit_timeout_ms = 10, 200
    local mine = fake_client(p.root)
    lsp.reload_clangd()
    assert.equals(10, mine.stopped_with)
    local resolve, calls = Pipeline.resolve, 0
    Pipeline.resolve = function(...)
      calls = calls + 1
      return resolve(...)
    end
    vim.wait(100, function()
      return false
    end, 5)
    Pipeline.resolve = resolve
    assert.equals(0, calls)
    assert.is_true(lsp._reloading)
    assert.is_nil(reattached)
    assert.equals(0, #notes)
    exit(mine)
    settle()
    assert.is_table(reattached)
    assert.equals(1, mine.stop_calls)
    assert.equals(1, #notes)
  end)

  it("waits for already-stopping clients on automatic and manual retries", function()
    local mine = fake_client(p.root)
    lsp.reload_clangd()
    settle() -- First bounded attempt expires with the client still registered.
    assert.is_nil(reattached)
    lsp.reload_clangd({ auto = true }) -- Same command must not take the no-op path.
    assert.is_true(lsp._reloading)
    settle()
    assert.is_nil(reattached)
    lsp.reload_clangd()
    assert.is_true(lsp._reloading)
    assert.equals(1, mine.stop_calls)
    exit(mine)
    settle()
    assert.is_table(reattached)
  end)

  it("coalesces forced and automatic repeats before the first replacement", function()
    local mine = fake_client(p.root)
    lsp.reload_clangd()
    for _ = 1, 5 do
      lsp.reload_clangd()
      lsp.reload_clangd({ auto = true })
    end
    assert.is_true(lsp.status().restart.polling)
    exit(mine)
    assert.is_true(vim.wait(1000, function()
      return reattached ~= nil
    end, 5))
    local status = lsp.status().restart
    assert.equals("idle", status.state)
    assert.is_false(status.polling)
    assert.is_false(status.clients[1].registered)
    assert.equals(1, mine.stop_calls)
    assert.equals(1, #notes)
  end)

  it("holds targets on a truncated source during shutdown until the next complete build", function()
    State.add_paths("src")
    State.set_enabled(true)
    assert(lsp.write_filtered_compile_commands())
    local mine = fake_client(p.root)
    lsp.reload_clangd()
    assert.equals(1, mine.stop_calls)
    vim.fn.writefile({ "[{" }, p.cc)
    exit(mine)
    assert.is_true(vim.wait(10000, function()
      local report = lsp.status().restart
      return report and report.state == "waiting_for_database"
    end, 10))
    assert.is_nil(reattached)
    assert.is_false(lsp.status().restart.polling)
    p.write_cc({ p.entry("src/rebuilt.c") })
    lsp.reload_clangd({ auto = true })
    assert.is_true(vim.wait(10000, function()
      return reattached ~= nil
    end, 5))
    assert.equals(2, lsp.status().kept)
  end)

  it("cancels a manual stop poll on disposal without waiting for the deadline", function()
    local mine = fake_client(p.root)
    lsp.reload_clangd()
    assert.is_true(lsp.status().restart.polling)
    lsp.dispose()
    exit(mine)
    assert.is_false(lsp._reloading)
    assert.is_nil(lsp.status().restart)
    assert.is_nil(reattached)
  end)

  it("does not bring back a renamed buffer or a closed last buffer", function()
    local buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(buf, p.root .. "/src/a.c")
    vim.bo[buf].filetype = "c"
    for _, close in ipairs({ false, true }) do
      local mine = fake_client(p.root, { [buf] = "c" })
      lsp.reload_clangd()
      if close then
        vim.api.nvim_buf_delete(buf, { force = true })
      else
        vim.api.nvim_buf_set_name(buf, p.root .. "/src/moved.c")
      end
      exit(mine)
      settle()
      assert.same({}, reattached)
      reattached = nil
    end
  end)

  it("retries automatically when the previous shutdown request failed", function()
    local mine = fake_client(p.root)
    local stop = mine.stop
    mine.stop = function()
      error("shutdown failed")
    end
    lsp.reload_clangd()
    assert.equals(vim.log.levels.ERROR, notes[#notes].level)
    mine.stop = stop
    lsp.reload_clangd({ auto = true })
    exit(mine)
    settle()
    assert.equals(1, mine.stop_calls)
    assert.is_table(reattached)
  end)

  it("rejects invalid restart budgets before stopping a client", function()
    local mine = fake_client(p.root)
    require("scoper").config.lsp.shutdown_timeout_ms = -1
    lsp.reload_clangd()
    assert.is_false(lsp._reloading)
    assert.is_nil(mine.stopped_with)
    assert.equals(vim.log.levels.ERROR, notes[#notes].level)
  end)

  it("restores service after a scope change and exit during automatic recovery", function()
    local mine = fake_client(p.root)
    lsp.reload_clangd({ auto = true })
    State.add_paths("src")
    exit(mine)
    assert.is_true(vim.wait(1000, function()
      return reattached ~= nil
    end, 5))
    assert.is_false(lsp._reloading)
  end)

  it("does not restore the old project's buffers after a project change", function()
    local mine = fake_client(p.root)
    lsp.reload_clangd({ auto = true })
    vim.fn.chdir(p.root .. "/lib")
    State.load()
    exit(mine)
    settle()
    -- Allow the queued reload to finish before restoring test globals.
    vim.wait(100, function()
      return false
    end, 5)
    assert.is_false(lsp._reloading)
    assert.is_nil(reattached)
  end)

  it("ends the restart and clears the guard when a poll fails", function()
    fake_client(p.root)
    lsp.reload_clangd()
    vim.lsp.get_client_by_id = function()
      error("boom")
    end
    settle()
    assert.is_false(lsp._reloading)
    assert.equals(vim.log.levels.ERROR, notes[#notes].level)
  end)

  it("stays quiet on an automatic reload with no clangd running", function()
    lsp.reload_clangd({ auto = true })
    assert.is_false(lsp._reloading)
    assert.are.same({}, notes)
    assert.is_nil(reattached)
  end)

  it("reports a forced reload with no clangd running, and starts it", function()
    lsp.reload_clangd()
    assert.is_false(lsp._reloading)
    assert.equals(1, #notes)
    assert.is_table(reattached)
  end)

  it("skips an automatic restart that would change nothing", function()
    local first = fake_client(p.root)
    lsp.reload_clangd()
    exit(first)
    settle()
    local second = fake_client(p.root)
    lsp.reload_clangd({ auto = true })
    assert.is_nil(second.stopped_with)
    assert.is_false(lsp._reloading)
  end)

  it("restarts automatically when the filtered database changed", function()
    local first = fake_client(p.root)
    lsp.reload_clangd()
    exit(first)
    settle()
    State.set_enabled(true)
    State.add_paths("src")
    local second = fake_client(p.root)
    lsp.reload_clangd({ auto = true })
    -- The filter runs in the background, behind the reload guard.
    assert.is_nil(second.stopped_with)
    assert.is_true(lsp._reloading)
    vim.wait(10000, function()
      return second.stopped_with ~= nil
    end, 10)
    assert.equals(lsp._timing.grace, second.stopped_with)
    exit(second)
    settle()
  end)

  it("replays one reload requested mid-restart, forced if any request was", function()
    lsp._reloading = true
    lsp.reload_clangd({ auto = true })
    lsp.reload_clangd()
    lsp.reload_clangd({ auto = true })
    lsp._finish_reload()
    vim.wait(200, function()
      return #notes > 0
    end, 5)
    assert.equals(1, #notes) -- a forced reload reports, an automatic one wouldn't
  end)

  it("starts from the previous filter result and refreshes it after startup", function()
    State.set_enabled(true)
    State.add_paths("src")
    local dir = lsp.write_filtered_compile_commands()
    p.write_cc({ p.entry("src/c.c") })
    local orig_reload, requested = lsp.reload_clangd, nil
    lsp.reload_clangd = function(opts)
      requested = opts
    end
    lsp.apply_initial()
    assert.equals(flag(dir), lsp._cmd[2])
    vim.wait(200, function()
      return requested ~= nil
    end, 5)
    lsp.reload_clangd = orig_reload
    assert.are.same({ auto = true }, requested)
  end)

  it("starts on the unfiltered database when there is no filter result yet", function()
    State.set_enabled(true)
    State.add_paths("src")
    local orig_reload, requested = lsp.reload_clangd, nil
    lsp.reload_clangd = function(opts)
      requested = opts
    end
    lsp.apply_initial()
    assert.equals(flag(p.root .. "/build"), lsp._cmd[2])
    vim.wait(200, function()
      return requested ~= nil
    end, 5)
    lsp.reload_clangd = orig_reload
    assert.are.same({ auto = true }, requested)
  end)
end)
