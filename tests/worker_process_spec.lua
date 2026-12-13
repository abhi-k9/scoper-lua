local Scoper, State = require("scoper"), require("scoper.state")
local Pipeline, LSP = require("scoper.pipeline"), require("scoper.lsp")
local Path = require("scoper.path")

describe("worker process delivery", function()
  local base, root, original, cmd, data, cache, waiting
  local function database(dir, flag)
    vim.fn.mkdir(dir, "p")
    local rows = {}
    for _, file in ipairs({ "a.cpp", "b.cpp", "b.cpp" }) do
      rows[#rows + 1] = {
        file = file,
        directory = dir == root .. "/other" and root or dir,
        command = "c++ " .. flag .. " " .. file,
      }
    end
    vim.fn.writefile({ vim.json.encode(rows) }, dir .. "/compile_commands.json")
  end

  before_each(function()
    base = Path.normalize(vim.fn.tempname())
    root = base .. "/repo"
    original, cmd = Scoper.config, Pipeline._worker_cmd
    data, cache = vim.env.XDG_DATA_HOME, vim.env.XDG_CACHE_HOME
    vim.env.XDG_DATA_HOME, vim.env.XDG_CACHE_HOME = base .. "/data", base .. "/cache"
    database(root, "-DOLD")
    database(root .. "/other", "-DNEW")
    Scoper.config = { executable = false, lsp = { mode = "filtered" } }
    State.load({ root = root })
    State.add_paths("a.cpp")
    State.set_enabled(true)
    Pipeline._last_result = nil
    waiting = {}
  end)

  after_each(function()
    Pipeline.cancel_workers()
    Pipeline._worker_cmd, Scoper.config = cmd, original
    vim.env.XDG_DATA_HOME, vim.env.XDG_CACHE_HOME = data, cache
    State.load()
    vim.fn.delete(base, "rf")
  end)

  local function start(stage, opts)
    local result
    Pipeline._worker_cmd = function(job, out)
      local argv = cmd(job, out)
      table.insert(argv, 5, vim.fn.fnamemodify("tests/fixtures/gated_worker.lua", ":p"))
      if stage then table.insert(argv, stage) end
      result = out
      return argv
    end
    -- Keep a late exit from a failed case out of the next case's results.
    local deliveries = waiting
    Pipeline._filter_async(function(dir, info, _, _, obsolete, _, _, cancelled)
      deliveries[#deliveries + 1] =
        { dir = dir, info = info, obsolete = obsolete, cancelled = cancelled }
    end, opts)
    Pipeline._worker_cmd = cmd
    assert.is_true(vim.wait(10000, function()
      return vim.uv.fs_stat(result .. ".ready") ~= nil
    end, 10))
    local markers = vim.fn.readfile(result .. ".ready")
    assert(os.remove(result .. ".ready"))
    assert.equals("running", Pipeline.status().worker.outcome)
    return result, markers[2], markers[3]
  end

  local function delivered(path)
    assert.is_true(vim.wait(10000, function()
      return #waiting > 0
    end, 10))
    assert.equals(1, #waiting)
    assert.is_nil(waiting[1].dir)
    assert.is_true(waiting[1].obsolete)
    assert.is_nil(vim.uv.fs_stat(vim.fs.dirname(path)))
  end

  local function wait_for(count)
    assert.is_true(vim.wait(10000, function()
      return #waiting >= count
    end, 10))
    assert.equals(count, #waiting)
  end

  local function output(dir)
    return vim.json.decode(table.concat(vim.fn.readfile(dir .. "/compile_commands.json")))
  end

  it("shares a cold child and rechecks context after each delivery", function()
    local result = start("filter")
    local launches = 0
    Pipeline._worker_cmd = function(...)
      launches = launches + 1
      return cmd(...)
    end
    Pipeline._filter_async(function(dir)
      waiting[#waiting + 1] = { dir = dir }
      State.set_database("other")
    end)
    Pipeline._filter_async(function(dir, _, _, _, obsolete)
      waiting[#waiting + 1] = { dir = dir, obsolete = obsolete }
    end)
    vim.fn.writefile({}, result .. ".release")
    wait_for(3)
    assert.equals(0, launches)
    assert.equals("c++ -DOLD a.cpp", output(waiting[1].dir)[1].command)
    assert.equals(waiting[1].dir, waiting[2].dir)
    assert.is_true(waiting[3].obsolete)
    assert.is_nil(waiting[3].dir)
    assert.equals("unprepared", Pipeline.status().freshness)
  end)

  it("retries an in-place rewrite while a child has the old database open", function()
    local result = start("filter")
    local cc = root .. "/compile_commands.json"
    -- Windows permits writes but can deny renames over an open source.
    database(root, "-DREWRITTEN")
    vim.fn.writefile({}, result .. ".release")
    wait_for(1)
    assert.equals("c++ -DREWRITTEN a.cpp", output(waiting[1].dir)[1].command)
    assert.equals(3, #vim.json.decode(vim.fn.readfile(cc)[1]))
    assert.equals(waiting[1].dir, Pipeline.write_filtered_compile_commands())
    assert.equals("cached", Pipeline.status().reason)
  end)

  it("retries a same-size atomic source replacement before publication", function()
    local result = start("publish")
    local cc = root .. "/compile_commands.json"
    local previous = vim.fn.readfile(cc)[1]
    local replacement = previous:gsub("-DOLD", "-DNEW")
    assert(require("scoper.util").atomic_write(cc, { replacement }))
    vim.fn.writefile({}, result .. ".release")
    wait_for(1)
    assert.equals(replacement, vim.fn.readfile(cc)[1])
    assert.equals("c++ -DNEW a.cpp", output(waiting[1].dir)[1].command)
    assert.equals(waiting[1].dir, Pipeline.write_filtered_compile_commands())
    assert.equals("cached", Pipeline.status().reason)
  end)

  it("converges independent strict and fallback publishers on a complete object", function()
    State.clear_active()
    State.add_paths("b.cpp")
    local first = start("publish")
    local second = start("publish", { no_sync = true })
    assert.are_not.equal(first, second)
    vim.fn.writefile({}, second .. ".release")
    wait_for(1)
    vim.fn.writefile({}, first .. ".release")
    wait_for(2)
    assert.equals(waiting[1].dir, waiting[2].dir)
    local rows = output(waiting[1].dir)
    assert.equals(2, #rows)
    for _, row in ipairs(rows) do
      assert.equals("b.cpp", row.file)
      assert.is_true(Scoper.is_in_scope(row.file))
    end
    assert.equals(waiting[1].dir, Pipeline.write_filtered_compile_commands())
    assert.equals("cached", Pipeline.status().reason)
  end)

  it("recovers after killing a publisher before the object becomes visible", function()
    local old = assert(Pipeline.write_filtered_compile_commands())
    database(root, "-DREPLACED")
    local result, tmp, destination = start("publish")
    assert.is_truthy(vim.uv.fs_stat(tmp))
    assert.is_nil(vim.uv.fs_stat(destination))
    assert.is_true(LSP.cancel_preparation())
    delivered(result)
    assert.is_nil(vim.uv.fs_stat(tmp))
    assert.is_nil(vim.uv.fs_stat(destination))
    assert.equals("c++ -DOLD a.cpp", output(old)[1].command)
    local new = assert(Pipeline.write_filtered_compile_commands())
    assert.equals("c++ -DREPLACED a.cpp", output(new)[1].command)
    assert.equals("c++ -DOLD a.cpp", output(old)[1].command)
  end)

  it("reaps a blocked worker and removes private job files on VimLeavePre", function()
    local report = base .. "/exit"
    local proc = vim
      .system({
        vim.v.progpath,
        "--clean",
        "--headless",
        "-l",
        "tests/fixtures/exit_worker.lua",
        vim.fn.getcwd(),
        root,
        report,
      }, { text = true })
      :wait(15000)
    assert.equals(0, proc.code, proc.stderr)
    local dir, pid = unpack(vim.fn.readfile(report))
    assert.is_nil(vim.uv.fs_stat(dir))
    assert.is_nil(vim.uv.fs_stat(report .. ".callback"))
    assert.is_true(vim.wait(2000, function()
      return not vim.uv.kill(tonumber(pid), 0)
    end, 10))
  end)

  it("rejects a completed result after build and scope switches", function()
    local result = start()
    State.set_database("other")
    State.clear_active()
    State.add_paths("b.cpp")
    local dir = assert(Pipeline.write_filtered_compile_commands())
    vim.fn.writefile({}, result .. ".release")
    delivered(result)
    local rows = vim.json.decode(table.concat(vim.fn.readfile(dir .. "/compile_commands.json")))
    assert.equals(2, #rows)
    for _, row in ipairs(rows) do
      assert.equals("c++ -DNEW b.cpp", row.command)
      assert.is_true(Scoper.is_in_scope(row.file))
    end
    assert.is_false(Scoper.is_in_scope("a.cpp"))
    assert.equals(dir, Pipeline.status().dir)
    assert.equals("ready", Pipeline.status().freshness)
    database(root .. "/other", "-DNEXT")
    assert.equals("stale", Pipeline.status().freshness)
  end)

  it("cancels a live child without retrying or invoking a resolver after disposal", function()
    local result = start()
    local calls = 0
    Scoper.config.compilation_database = {
      resolver = function()
        calls = calls + 1
      end,
    }
    assert.is_true(LSP.cancel_preparation())
    delivered(result)
    assert.equals(0, calls)
    assert.is_true(waiting[1].cancelled)
    assert.equals("cancelled", Pipeline.status().worker.outcome)
    assert.is_nil(Pipeline._last_result)
  end)

  it("supersedes the old child when another project starts preparing", function()
    local result = start()
    local next_root = base .. "/elsewhere"
    database(next_root, "-DOTHER")
    State.initialize(next_root)
    State.add_paths("b.cpp")
    State.set_enabled(true)
    local complete
    Pipeline._filter_async(function(dir)
      complete = dir
    end)
    delivered(result)
    assert.is_true(vim.wait(10000, function()
      return complete ~= nil
    end, 10))
    assert.equals(complete, Pipeline.status().dir)
    assert.equals(2, Pipeline.status().kept)
    assert.equals("ok", Pipeline.status().worker.outcome)
  end)
end)
