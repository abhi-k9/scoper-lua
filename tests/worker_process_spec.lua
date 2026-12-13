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

  local function start()
    local result
    Pipeline._worker_cmd = function(job, out)
      local argv = cmd(job, out)
      table.insert(argv, 5, vim.fn.fnamemodify("tests/fixtures/gated_worker.lua", ":p"))
      result = out
      return argv
    end
    Pipeline._filter_async(function(dir, info, _, _, obsolete, _, _, cancelled)
      waiting[#waiting + 1] = { dir = dir, info = info, obsolete = obsolete, cancelled = cancelled }
    end)
    Pipeline._worker_cmd = cmd
    assert.is_true(vim.wait(10000, function()
      return vim.uv.fs_stat(result .. ".ready") ~= nil
    end, 10))
    assert(os.remove(result .. ".ready"))
    assert.equals("running", Pipeline.status().worker.outcome)
    return result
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
