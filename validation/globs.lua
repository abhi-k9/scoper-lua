-- Run this driver unchanged against each checkout in a fresh editor.
-- Count actual compilations independently of timing and memory sampling.
local root = assert(arg[1])
vim.opt.rtp:prepend(root)
local path = require("scoper.path")
local platform = require("scoper.platform")
local compile, count = platform.compile_glob, 0
platform.compile_glob = function(p)
  count = count + 1
  return compile(p)
end
local patterns = {}
for i = 1, 128 do
  patterns[i] = "src" .. i .. "/**/*.cpp"
end
collectgarbage()
local started = vim.uv.hrtime()
for _ = 1, 20 do
  for i, p in ipairs(patterns) do
    assert(path.valid_glob(p))
    assert(path.absolute_glob(p):match("src" .. i .. "/sub/test.cpp"))
  end
end
local elapsed = (vim.uv.hrtime() - started) / 1e6
local timed_compiles = count
collectgarbage()
local before = collectgarbage("count")
for i = 1, 8192 do
  assert(path.absolute_glob("other" .. i .. "/**/*.c"))
end
collectgarbage()
print(vim.json.encode({
  ms = elapsed,
  compiles = timed_compiles,
  growth_kib = collectgarbage("count") - before,
}))
