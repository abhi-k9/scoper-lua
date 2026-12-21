local Info = require("scoper.inspection")
local Compiler = require("scoper.compiler")
local Path = require("scoper.path")
local Text = require("scoper.inspection_text")

describe("compilation command hints", function()
  it("keeps arguments and duplicate options in order, even with both forms", function()
    local argv = {
      "ccache",
      "/usr/bin/clang++",
      "-std=c++17",
      "-I",
      "local headers",
      "-Iinc",
      "-isystem/usr/include",
      "-isystem",
      "sys",
      "-D",
      "A=1",
      "-DA=2",
      "-U",
      "A",
      "-std=c++20",
      "-Werror",
      "@flags",
      "--",
      "-DFILE",
    }
    local info = Compiler.describe({ arguments = argv, command = "other" })
    assert.same(argv, info.arguments)
    assert.equals("other", info.command)
    assert.same({ "ccache" }, info.wrappers)
    assert.equals("/usr/bin/clang++", info.compiler)
    assert.same({ "c++17", "c++20" }, info.standards)
    assert.same({ "A=1", "A=2" }, info.defines)
    assert.same({ "A" }, info.undefines)
    assert.same({ "local headers", "inc" }, info.includes)
    assert.same({ "/usr/include", "sys" }, info.system_includes)
    assert.same({ "@flags" }, info.response_files)
    assert.same({ "-Werror" }, info.flags)
    assert.equals(3, #info.warnings)
  end)

  it("keeps POSIX absolute operands separate from CL flags", function()
    local info = Compiler.describe({ arguments = { "c++", "/Users/example/main.cpp", "/Data/X" } })
    assert.same({}, info.undefines)
    assert.same({}, info.defines)
    local cl =
      Compiler.describe({ directory = ".", command = [[cl /Iinc\api /DNAME=1 /U OLD /std:c17]] })
    assert.same({ [[inc\api]] }, cl.includes)
    assert.same({ "OLD" }, cl.undefines)
    assert.same({ "c17" }, cl.standards)
  end)

  it("handles POSIX quoting without expanding expressions", function()
    local info = Compiler.describe({
      directory = "/project",
      command = [=[sccache 'c++' -Ione\ two -D'MSG=$X' -DNAME="\"a b\"" '' -UOLD]=],
    })
    assert.same({ "MSG=$X", 'NAME="a b"' }, info.defines)
    assert.same({ "one two" }, info.includes)
    assert.equals("", info.tokens[6])
    assert.same({ "OLD" }, info.undefines)
  end)

  it("keeps Windows drives, UNC shares and CRT backslash runs", function()
    for _, dir in ipairs({ [[C:\work]], [[\\build\work]] }) do
      local info = Compiler.describe({
        directory = dir,
        command = [=["C:\Program Files\clang-cl.exe" /I"\\srv\a b" /I "inc\\" /external:Iext /D X /DY=1 /UFOO /std:c++20 /link /DEBUG]=],
      })
      assert.equals([[C:\Program Files\clang-cl.exe]], info.compiler)
      assert.same({ [[\\srv\a b]], [[inc\]] }, info.includes)
      assert.same({ "ext" }, info.system_includes)
      assert.same({ "X", "Y=1" }, info.defines)
      assert.same({ "FOO" }, info.undefines)
      assert.same({ "c++20" }, info.standards)
    end
  end)

  it("declines malformed or shell-dependent strings", function()
    for _, command in ipairs({
      "clang 'oops",
      "echo $(whoami)",
      "clang && echo",
      "clang $FLAGS",
      "x\ncc",
    }) do
      local result = Compiler.describe({ directory = "/project", command = command })
      assert.is_nil(result.compiler)
      assert.equals(command, result.command)
      assert.is_true(#result.warnings > 0)
    end
  end)
end)

describe("portable compilation lookup", function()
  local root, cc, reader, state, cache
  local function write(rows)
    assert.equals(0, vim.fn.writefile({ vim.json.encode(rows) }, cc))
  end
  local function request(path)
    return assert(Info.request(root, cache, { path = cc }, path or "src/文.cpp"))
  end
  local function report(mode, path)
    local job = request(path)
    return assert(Info.report(job, assert(reader(job)), state, cache, mode))
  end

  before_each(function()
    root = Path.normalize(vim.fn.tempname())
    vim.fn.mkdir(root, "p")
    cc, cache = root .. "/compile_commands.json", root .. "/cache"
    reader = Info.reader(true)
    write({
      { file = "../src/文.cpp", directory = "obj", arguments = { "cc", "-DA" } },
      { file = "other.cpp", directory = root, command = "cc -c other.cpp" },
      { file = root .. "/src/文.cpp", directory = root, command = "cc -DB", output = "b.o" },
    })
    state = {
      root = function()
        return root
      end,
      active_scope = function()
        return { include = { "src" }, exclude = {} }
      end,
      active_name = function()
        return "demo"
      end,
      is_enabled = function()
        return true
      end,
    }
  end)
  after_each(function()
    vim.fn.delete(root, "rf")
  end)

  it("finds exact duplicates and missing headers with one scan and no writes", function()
    local before = vim.fn.readfile(cc, "b")
    local first = report("filtered")
    assert.equals("stream", first.lookup)
    assert.equals(2, first.count)
    assert.is_true(first.in_original and first.decision.matched)
    assert.equals("A", first.entries[1].defines[1])
    assert.equals("b.o", first.entries[2].output)
    assert.equals("pending", first.preparation)
    assert.is_nil(first.in_filtered)
    assert.is_nil(vim.uv.fs_stat(cache))
    local missing = report("selected", root .. "/src/文.h")
    assert.equals(0, missing.count)
    assert.equals("memory", missing.lookup)
    assert.is_false(missing.in_original)
    assert.equals(cc, missing.effective_database)
    assert.matches("may infer", table.concat(Text.lines(missing)))
    assert.same(before, vim.fn.readfile(cc, "b"))
  end)

  it("reports ambiguous discovery and excessive results without losing arbitrary rows", function()
    local _, ambiguous = Info.request(root, cache, { ambiguous = true }, "main.cpp")
    assert.equals("ambiguous_database", ambiguous.code)
    write({ { file = "x.cpp", directory = root, command = string.rep("x", 1024 * 1024) } })
    local result, err = reader(request("x.cpp"))
    assert.is_nil(result)
    assert.equals("too_large", err.code)
    assert.equals(0, report("native", "missing.h").count)
  end)

  it("reads quoted Windows drive and UNC records with the native path rules", function()
    write({
      { file = [[..\src\main.cpp]], directory = [[C:\project\obj]], command = "cl /DWIN" },
      { file = "main.cpp", directory = [[\\server\share\src]], command = "cl /DNET" },
    })
    local windows = Path.is_windows
    Path.is_windows = true
    local ok, err = pcall(function()
      assert.equals("WIN", reader(request("c:/PROJECT/src/MAIN.cpp")).entries[1].defines[1])
      assert.equals("NET", reader(request("//server/share/src/main.cpp")).entries[1].defines[1])
    end)
    Path.is_windows = windows
    assert(ok, err)
  end)

  it("escapes terminal controls and never evaluates shell or response-file text", function()
    local command = "clang -DNAME=\27[2J @secret && touch " .. root .. "/executed"
    write({ { file = "x.cpp", directory = root, command = command } })
    local result = report("native", "x.cpp")
    assert.equals(command, result.entries[1].command)
    assert.is_nil(result.entries[1].compiler)
    assert.is_nil(table.concat(Text.lines(result)):find("\27"))
    assert.is_nil(vim.uv.fs_stat(root .. "/executed"))
  end)

  it("separates configured mode from scope membership", function()
    for _, mode in ipairs({ "native", "disabled", "selected" }) do
      local result = report(mode, "other.cpp")
      assert.is_false(result.decision.matched)
      assert.is_true(result.in_original)
      assert.is_nil(result.in_filtered)
      assert.equals(mode, result.preparation)
      if mode ~= "selected" then assert.is_nil(result.effective_database) end
    end
    state.is_enabled = function()
      return false
    end
    assert.equals("scope_disabled", report("filtered").preparation)
  end)

  it("reuses prepared offsets and derives membership only while both stamps match", function()
    local _, job = require("scoper.preparation").plan(
      state,
      cache,
      "filtered",
      { path = cc },
      function() end
    )
    local _, _, _, status = require("scoper.row_index").filter(job, function()
      return true
    end)
    if pcall(require, "string.buffer") then
      assert.equals("built", status)
      assert.equals("index", report("filtered").lookup)
    end
    assert(require("scoper.cdb").run(job).dir)
    local ready = report("filtered")
    assert.is_true(ready.in_filtered)
    assert.is_false(report("filtered", "other.cpp").in_filtered)
    vim.fn.delete(ready.effective_database)
    assert.is_nil(report("filtered").in_filtered)
    vim.fn.writefile({ "broken" }, job.index_path)
    reader = Info.reader(true)
    assert.equals("stream", report("filtered").lookup)
  end)

  it(
    "invalidates same-length atomic replacements and rejects malformed nonmatches privately",
    function()
      local old = request()
      assert(reader(old))
      local next_cc = cc .. ".new"
      vim.fn.writefile(vim.fn.readfile(cc), next_cc)
      assert(vim.uv.fs_rename(next_cc, cc))
      local _, stale = reader(old)
      assert.equals("stale", stale.code)
      assert.equals("stream", report("filtered").lookup)
      write({ { file = "other", directory = root, arguments = { "SECRET", 42 } } })
      local _, invalid = reader(request())
      assert.equals("invalid_database", invalid.code)
      assert.is_nil(invalid.message:find("SECRET"))
      vim.fn.writefile({ "[{" }, cc)
      assert.is_nil((reader(request())))
    end
  )
end)
