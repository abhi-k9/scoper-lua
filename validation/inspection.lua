-- Run from the checkout in a disposable Neovim. A second argument points
-- at an older checkout for the exact-match full-stream control only.
local runs, baseline = tonumber(arg[1]) or 7, arg[2]
vim.opt.runtimepath:prepend(baseline or vim.fn.getcwd())
local uv = vim.uv
local Path = require("scoper.path")
local Cdb = require("scoper.cdb")
local Records = require("scoper.records")
local Scoper = require("scoper")
local State = require("scoper.state")
local Pipeline = require("scoper.pipeline")
local folder = Path.normalize(vim.fn.tempname())
vim.env.SCOPER_STATE_DIR = folder .. "/store"
vim.env.XDG_CACHE_HOME = folder .. "/cache"
vim.env.XDG_CONFIG_HOME = folder .. "/config"
local stats, starts, pid = 0, 0, nil
local system = vim.system
vim.system = function(...)
  local process = system(...)
  starts, pid = starts + 1, process.pid
  return process
end
for _, name in ipairs({ "fs_stat", "fs_lstat", "fs_realpath" }) do
  local original = uv[name]
  uv[name] = function(...)
    stats = stats + 1
    return original(...)
  end
end

local function fixture(root, size)
  vim.fn.mkdir(root .. "/alt", "p")
  local rows = {}
  for i = 1, size do
    rows[i] = vim.json.encode({
      directory = root,
      file = "src/" .. (i == size and 1 or i) .. ".cpp",
      arguments = { "clang++", "-Iinclude path", "-DVARIANT=" .. i, "-std=c++20", "-c" },
    })
  end
  local cc = root .. "/compile_commands.json"
  assert(vim.fn.writefile({ "[" .. table.concat(rows, ",") .. "]" }, cc) == 0)
  assert(uv.fs_copyfile(cc, root .. "/alt/compile_commands.json"))
  return cc
end

local function rss()
  if uv.os_uname().sysname ~= "Linux" then return end
  local data = vim.fn.readfile("/proc/" .. pid .. "/status")
  return tonumber(table.concat(data):match("VmRSS:%s+(%d+)"))
end

local function trial(root, size)
  local cc = fixture(root, size)
  local samples = {}
  local function measure(name, fn)
    stats, starts = 0, 0
    local begin = uv.hrtime()
    local result = fn()
    samples[name] = { ms = (uv.hrtime() - begin) / 1e6, probes = stats, starts = starts }
    return result
  end
  local function setup(dir)
    Scoper.setup({ project = { root = dir }, executable = false })
  end
  local function query(name, path, count)
    local report = measure(name, function()
      local result, err
      Scoper.compile_info(path, function(r, e)
        result, err = r, e
      end)
      assert(vim.wait(120000, function()
        return result ~= nil or err ~= nil
      end, 1))
      return assert(result, err and err.code)
    end)
    assert(report.count == count, name)
    samples[name].lookup = report.lookup
    return report
  end

  -- A control, not a previously shipped inspector. Use the same validator,
  -- path rules and target even on a revision predating inspection.
  local target = Path.key(root .. "/src/2.cpp")
  local keep = Cdb.classifier(function(path)
    return Path.fold(path) == target
  end, root)
  measure("scan", function()
    local encoded, count = Records.encode_file(cc, keep)
    assert(encoded and count == 1)
  end)
  if baseline then return samples end
  setup(root)
  State.add_paths("src")
  State.set_enabled(true)
  assert(query("first", "src/2.cpp", 1).lookup == "stream")
  samples.first.child_kib = rss()
  local repeat_result = query("repeat_file", "src/2.cpp", 1)
  if size <= 25000 then assert(repeat_result.lookup == "memory") end
  query("different", "src/3.cpp", 1)
  query("missing", "src/missing.hpp", 0)
  query("duplicates", "src/1.cpp", 2)
  State.add_excludes("**/2.cpp")
  assert(not query("scope", "src/2.cpp", 1).decision.matched)
  local replacement = cc .. ".next"
  assert(uv.fs_copyfile(cc, replacement))
  assert(uv.fs_rename(replacement, cc))
  assert(query("replacement", "src/2.cpp", 1).lookup == "stream")
  State.set_database("alt")
  query("build", "src/2.cpp", 1)
  State.set_database(nil)
  query("evicted", "src/2.cpp", 1)
  assert(Pipeline.write_filtered_compile_commands())
  setup(root)
  local warm = query("prepared", "src/2.cpp", 1)
  assert(warm.in_filtered == false)
  assert(samples.first.starts == 1 and samples.prepared.starts == 1)
  assert(samples.repeat_file.starts == 0 and samples.build.starts == 0)
  local other = root .. "/other"
  fixture(other, size)
  setup(other)
  query("project", "src/2.cpp", 1)
  assert(samples.project.starts == 1)
  Scoper.dispose()
  return samples
end

local function benchmark()
  local results = {}
  for _, size in ipairs({ 100, 8000, 25000, 60000 }) do
    local group = {}
    for i = 1, runs do
      collectgarbage("collect")
      group[i] = trial(folder .. "/" .. size .. "-" .. i, size)
    end
    results[tostring(size)] = group
  end
  io.write(vim.json.encode(results), "\n")
end
local ok, message = pcall(benchmark)
Scoper.dispose()
vim.fn.delete(folder, "rf")
assert(ok, message)
