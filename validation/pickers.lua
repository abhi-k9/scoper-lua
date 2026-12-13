-- Run via pickers.py, in a fresh headless editor per sample. Use real entry
-- parsers/decorators. Replace only the producers and UI at the adapter boundary.
local backend, command, density, n, dir, counters = unpack(arg)
n = tonumber(n)
local grep = command == "grep"
local clock = vim.uv.hrtime
vim.opt.rtp:prepend(vim.fn.getcwd())
local root, outside = dir .. "/project", dir .. "/external"
local windows = backend == "windows"
local State = require("scoper.state")
local Scope = require("scoper.scope")
local Path = require("scoper.path")
local Pickers = require("scoper.pickers")
local spec = {
  include = {
    "src/**/*.cpp",
    "src/**/needle.cpp",
    "src/**/*.cpp",
    "src/tools",
    "src/tools",
    "link",
    outside,
    outside .. "/part",
  },
  exclude = { "**/gen/**", "**/vendor/**", "cache/private/**", "**/gen/**" },
}
-- Isolate drive and separator semantics from the host filesystem. A POSIX
-- backslash is a valid filename character, so never rewrite the picker inputs.
if windows then
  Path.is_windows = true
  root, outside = "C:/Work Area/project", "D:/external"
  spec.include[7], spec.include[8] = outside, outside .. "/part"
end
local rows, names, expected
local callback, opts, first, selected, qf
if windows then
  -- Compile after starting the clock.
elseif backend == "telescope" then
  vim.opt.rtp:prepend(assert(vim.env.PLENARY))
  vim.opt.rtp:prepend(assert(vim.env.TELESCOPE))
  vim.g.scoper_picker = "telescope"
  require("telescope.make_entry")
  local config = require("telescope.config")
  package.loaded["telescope.builtin"] = {
    find_files = function(o)
      callback = o.entry_maker
    end,
    live_grep = function(o)
      opts = vim.tbl_extend("force", config.values, o)
      o.additional_args(opts)
      callback = opts.entry_maker
    end,
  }
elseif backend == "fzf" then
  vim.opt.rtp:prepend(assert(vim.env.FZF_LUA))
  require("fzf-lua.path")
  require("fzf-lua.make_entry")
  require("fzf-lua.libuv")
  local function capture(o)
    callback, opts = o.fn_transform, o
  end
  package.loaded["fzf-lua"] = { files = capture, live_grep = capture }
else
  assert(backend == "native")
  vim.ui.input = function(_, cb)
    cb("needle.cpp")
  end
  vim.fn.findfile = function()
    return rows
  end
  vim.fn.getqflist = function()
    return rows
  end
  vim.api.nvim_buf_get_name = function(buf)
    return names[buf]
  end
  vim.fn.setqflist = function(_, _, result)
    qf = result.items
  end
  vim.api.nvim_cmd = function(cmd)
    assert(cmd.cmd == "vimgrep")
  end
  vim.cmd = setmetatable({
    edit = function(file)
      selected = file
    end,
  }, {
    __call = function(_, cmd)
      assert(cmd == "copen")
    end,
  })
end

-- Keep disk refresh and fixture creation outside the measurement. Recompile
-- the real query once per invocation, including literal root existence checks.
State.context = function()
  return {}
end
State.root = function()
  return root
end
State.query = function()
  local q = Scope.query(spec, root, true)
  assert(#q.roots == 5 and #q.missing == 0)
  if backend == "native" then
    local matches = q.matches
    q.matches = function(path)
      local ok = matches(path)
      if ok and not first then first = clock() end
      return ok
    end
  end
  return q
end
local counts = {}
local function count(t, key)
  local original = t[key]
  counts[key] = 0
  t[key] = function(...)
    counts[key] = counts[key] + 1
    return original(...)
  end
end
if counters == "count" then
  for _, key in ipairs({ "fs_stat", "fs_realpath", "fs_access", "fs_lstat" }) do
    count(vim.uv, key)
  end
  count(Path, "normalize")
  count(Scope, "query")
  count(vim.fn, "fnamemodify")
  count(vim.api, "nvim_buf_get_name")
end
local function heap()
  collectgarbage()
  collectgarbage()
  return collectgarbage("count")
end
-- Take the reference after loading the selected backend but before
-- generating its input. Keep the callback alive in both heap readings.
local empty = heap()
rows, names, expected = {}, {}, {}
local input = {}
local want, first_index = 0
local run = grep and 5 or 1
local prefixes = { "src", "src/tools", "link", outside, outside .. "/part" }
local ignored = { "/sub/gen/", "/vendor/", "/deep/vendor/gen/" }
for i = 1, n do
  local id = math.ceil(i / run)
  local keep = density == "sparse" and id % 100 == 0 or density == "mostly" and id % 10 ~= 0
  local path = names[id]
  if not path then
    local prefix = prefixes[(id + math.floor(id / 100)) % #prefixes + 1]
    path = prefix
      .. (keep and "/sub/" or ignored[id % 3 + 1])
      .. "[lib] $SDK "
      .. id
      .. "/needle.cpp"
    if backend == "native" and path:sub(1, 1) ~= "/" then path = root .. "/" .. path end
    if windows then path = path:gsub("/", "\\") end
    names[id] = path
  end
  if keep then
    first_index = first_index or i
    want = want + 1
    expected[want] = i
  end
  if not grep then
    rows[i] = path
  elseif backend == "native" then
    rows[i] = { bufnr = id, lnum = i, col = 2, text = "needle" }
  elseif backend == "fzf" then
    rows[i] = "\27[0m\27[35m"
      .. path
      .. "\27[0m:\27[0m\27[32m"
      .. i
      .. "\27[0m:\27[0m2\27[0m:\27[0m\27[1m\27[31mneedle\27[0m"
  else
    rows[i] = path .. ":" .. i .. ":2:needle"
  end
end

-- Keep the same producer data live even if the adapter compacts its input.
for i = 1, n do
  input[i] = rows[i]
end
local before = heap()
local start = clock()
if windows then
  callback = Scope.compile(spec, root)
elseif grep then
  Pickers.grep("needle")
else
  Pickers.find()
end
local kept = 0
if backend ~= "native" then
  for i = 1, n do
    if callback(rows[i], opts) then
      if not first then first = clock() end
      kept = kept + 1
      assert(expected[kept] == i, i)
    end
  end
end
local finish = clock()
if backend == "native" then
  if grep then
    for i, item in ipairs(qf) do
      assert(item.lnum == expected[i], i)
    end
    kept = #qf
  else
    assert(selected == vim.fn.fnameescape(rows[first_index]), tostring(selected))
    kept, want = 1, 1
  end
end
assert(kept == want and first, kept)
-- Restore the input reference and drop native outputs. Entries belong to
-- the consumer. Only the live picker closure and library caches matter here.
qf, selected = nil, nil
for i = 1, n do
  rows[i] = input[i]
end
local after = heap()

-- A live producer keeps many interned strings reachable. Once the producer
-- is gone LuaJIT can shrink its string table over several GC cycles. All
-- collections here happen outside the timed path, never in the plugin.
local weak = setmetatable({ input, rows, names, expected }, { __mode = "v" })
input, rows, names, expected = nil, nil, nil, nil
for _ = 1, 6 do
  collectgarbage()
end
local released = collectgarbage("count")
assert(next(weak) == nil, "picker retained the producer")
if backend ~= "native" then assert(type(callback) == "function") end
print(vim.json.encode({
  first_ms = (first - start) / 1e6,
  total_ms = (finish - start) / 1e6,
  retained_kib = after - before,
  post_input_kib = released - empty,
  kept = kept,
  counts = counts,
}))
