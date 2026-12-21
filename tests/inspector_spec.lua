local Scoper = require("scoper")
local State = require("scoper.state")
local Path = require("scoper.path")
local api = vim.api

describe("editor compilation inspection", function()
  local base, root, cwd, cc, config, system, starts, source, win
  local function database(dir, name)
    vim.fn.mkdir(dir, "p")
    local rows = {
      { file = "file one.cpp", directory = dir, command = "clang++ -D" .. name },
      { file = "file one.cpp", directory = dir, arguments = { "c++", "-DSECOND" } },
      { file = "other.cpp", directory = dir, command = "clang++" },
    }
    local path = dir .. "/compile_commands.json"
    assert.equals(0, vim.fn.writefile({ vim.json.encode(rows) }, path))
    return path
  end
  local function wait_for(fn)
    assert.is_true(vim.wait(15000, fn, 5))
  end
  local function inspect(path, change)
    local answer, error
    Scoper.compile_info(path, function(result, failure)
      answer, error = result, failure
    end)
    assert.is_nil(answer)
    assert.is_nil(error)
    if change then change() end
    wait_for(function()
      return answer ~= nil or error ~= nil
    end)
    return answer, error
  end
  local function lines()
    return table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  end
  local function press(key)
    vim.fn.maparg(key, "n", false, true).callback()
  end
  before_each(function()
    base = Path.normalize(vim.fn.tempname())
    root = base .. "/project"
    cc = database(root, "FIRST")
    cwd, config = vim.fn.getcwd(), Scoper.config
    vim.cmd.cd(vim.fn.fnameescape(root))
    vim.g.loaded_scoper = nil
    vim.cmd.runtime("plugin/scoper.lua")
    Scoper.setup({ executable = false })
    vim.cmd.enew()
    source, win = api.nvim_get_current_buf(), api.nvim_get_current_win()
    api.nvim_buf_set_name(source, root .. "/file one.cpp")
    api.nvim_buf_set_lines(source, 0, -1, false, { "unsaved" })
    system, starts = vim.system, 0
    vim.system = function(cmd, ...)
      if cmd[#cmd] == "--inspect" then starts = starts + 1 end
      return system(cmd, ...)
    end
  end)
  after_each(function()
    vim.system = system
    Scoper.dispose()
    Scoper.config = config
    vim.cmd.cd(vim.fn.fnameescape(cwd))
    if api.nvim_buf_is_valid(source) then api.nvim_buf_delete(source, { force = true }) end
    vim.fn.delete(base, "rf")
  end)

  it(
    "coalesces duplicates, isolates listeners and serializes distinct files in one child",
    function()
      local results, cancelled = {}, false
      Scoper.compile_info(nil, function(r)
        table.insert(results, r)
        r.entries[1].command = "changed"
      end)
      local cancel = Scoper.compile_info(nil, function()
        cancelled = true
      end)
      Scoper.compile_info("file one.cpp", function(r)
        table.insert(results, r)
      end)
      Scoper.compile_info("other.cpp", function(r)
        table.insert(results, r)
      end)
      cancel()
      cancel()
      wait_for(function()
        return #results == 3
      end)
      assert.is_false(cancelled)
      assert.equals("clang++ -DFIRST", results[2].entries[1].command)
      assert.equals("memory", results[3].lookup)
      assert.equals(1, starts)
      assert.is_true(results[3].manual)
      assert.equals(cc, Scoper.build_status().resolved)
    end
  )

  it("supersedes active work on cancellation and ignores late exits", function()
    local called = false
    local cancel = Scoper.compile_info(nil, function()
      called = true
    end)
    cancel()
    assert.equals(2, inspect().count)
    assert.equals(2, starts)
    assert.is_false(called)
  end)

  it("does not resolve a build during redraw or start a worker for invalid selections", function()
    local calls = 0
    Scoper.config.compilation_database.resolver = function()
      calls = calls + 1
      return false
    end
    for _ = 1, 100 do
      Scoper.build_status()
    end
    assert.equals(0, calls)
    local _, missing = inspect()
    assert.equals("missing_database", missing.code)
    local _, invalid = inspect("")
    assert.equals("invalid_path", invalid.code)
    assert.equals(0, starts)
  end)

  it("rechecks a dynamic resolver after the child reads", function()
    local chosen = cc
    Scoper.config.compilation_database.resolver = function()
      return chosen
    end
    local _, err = inspect(nil, function()
      chosen = database(base .. "/new", "SECOND")
    end)
    assert.equals("stale", err.code)
  end)

  it("checks a listener's revision even after a sibling receives the same result", function()
    Scoper.compile_info(nil, function()
      State.toggle()
    end)
    local _, err = inspect()
    assert.equals("stale", err.code)
    assert.equals("memory", inspect().lookup)
  end)

  it("rejects changed sources before delivery, including same-size rewrites", function()
    local before = vim.uv.fs_stat(cc)
    local _, err = inspect(nil, function()
      database(root, "OTHER")
      -- Deterministically change the timestamp even on coarse filesystems.
      assert(vim.uv.fs_utime(cc, before.atime.sec, before.mtime.sec + 5))
    end)
    assert.equals(before.size, vim.uv.fs_stat(cc).size)
    assert.equals("stale", err.code)
    assert.equals("OTHER", inspect().entries[1].defines[1])
  end)

  it("invalidates in-flight build and project changes", function()
    local other = base .. "/other"
    local file = database(other, "OTHER")
    local _, err = inspect(nil, function()
      State.set_database(file)
    end)
    assert.equals("stale", err.code)
    assert.equals(file, Scoper.build_status().database)
    assert.equals("other", Scoper.build_status().label)
    assert.equals("OTHER", inspect(other .. "/file one.cpp").entries[1].defines[1])
    local _, moved = inspect(nil, function()
      vim.cmd.cd(vim.fn.fnameescape(other))
    end)
    assert.equals("stale", moved.code)
    assert.equals(other, inspect("file one.cpp").root)
  end)

  it("presents a searchable read-only float and copies only the selected invocation", function()
    local register = vim.fn.getreg('"')
    vim.cmd.ScoperCompileInfo()
    local buf = api.nvim_get_current_buf()
    wait_for(function()
      return lines():find("Recorded command 1 of 2", 1, true) ~= nil
    end)
    assert.is_false(vim.bo[buf].modifiable)
    assert.is_false(vim.bo[buf].swapfile)
    assert.is_false(vim.bo[buf].modeline)
    assert.is_true(vim.bo[buf].readonly)
    assert.is_true(vim.fn.search("clang++", "W") > 0)
    press("]c")
    assert.matches("Recorded command 2 of 2", lines())
    assert.equals(register, vim.fn.getreg('"'))
    press("yc")
    assert.same({ "c++", "-DSECOND" }, vim.json.decode(vim.fn.getreg('"')))
    press("[c")
    State.toggle()
    assert.matches("Snapshot changed", lines())
    press("r")
    wait_for(function()
      return lines():find("Recorded command", 1, true) ~= nil
    end)
    press("q")
    assert.is_false(api.nvim_buf_is_valid(buf))
    assert.equals(win, api.nvim_get_current_win())
    assert.equals(source, api.nvim_get_current_buf())
    assert.equals("unsaved", lines())
    assert.is_true(vim.bo[source].modified)
  end)

  it("accepts command arguments with spaces and cancels when the float is wiped", function()
    vim.cmd([[ScoperCompileInfo file\ one.cpp]])
    local buf = api.nvim_get_current_buf()
    api.nvim_win_close(0, true)
    assert.is_false(api.nvim_buf_is_valid(buf))
    vim.cmd([[ScoperCompileInfo file\ one.cpp]])
    wait_for(function()
      return lines():find("Recorded command", 1, true) ~= nil
    end)
    assert.equals(2, starts)
    assert.equals(2, #api.nvim_tabpage_list_wins(0))
  end)

  it("handles worker launch failure privately and recovers on the next query", function()
    local working = vim.system
    vim.system = function()
      error("do not display worker details")
    end
    local _, err = inspect()
    vim.system = working
    assert.equals("worker_failed", err.code)
    assert.is_nil(err.message:find("details"))
    assert.equals(2, inspect().count)
  end)

  it("leaves the new tab focused and releases the old view on a late reply", function()
    vim.cmd.ScoperCompileInfo()
    local buf = api.nvim_get_current_buf()
    vim.cmd.tabnew()
    local tab = api.nvim_get_current_tabpage()
    wait_for(function()
      return not api.nvim_buf_is_valid(buf)
    end)
    assert.equals(tab, api.nvim_get_current_tabpage())
    vim.cmd.tabclose()
    assert.equals(source, api.nvim_get_current_buf())
  end)

  it("clears a displayed snapshot when its source database is replaced", function()
    vim.cmd.ScoperCompileInfo()
    wait_for(function()
      return lines():find("DFIRST", 1, true) ~= nil
    end)
    vim.fn.writefile({ "[]" }, cc .. ".new")
    assert(vim.uv.fs_rename(cc .. ".new", cc))
    wait_for(function()
      return lines():find("Snapshot changed", 1, true) ~= nil
    end)
    assert.is_nil(lines():find("DFIRST"))
    press("r")
    wait_for(function()
      return lines():find("No exact entry", 1, true) ~= nil
    end)
    -- 0.12.0 can leave the last ordinary buffer untouched when deletion
    -- runs from a float. Delete from the source and verify it really went.
    api.nvim_set_current_win(win)
    api.nvim_buf_delete(source, { force = true })
    assert.is_false(api.nvim_buf_is_valid(source))
    wait_for(function()
      return #api.nvim_tabpage_list_wins(0) == 1
    end)
  end)

  it("drops pending requests on disposal and leaves a new session usable", function()
    local _, err = inspect(nil, function()
      Scoper.dispose()
    end)
    assert.equals("stale", err.code)
    Scoper.setup()
    assert.equals(2, inspect().count)
  end)
end)
