-- Run the production worker in a real child and hold its exit after it has
-- written a complete result, so the parent controls delivery deterministically.
local script, request, result = arg[1], arg[2], arg[3]
arg[1], arg[2] = request, result
dofile(script)
assert(vim.fn.writefile({ "ready" }, result .. ".ready") == 0)
assert(vim.wait(20000, function()
  return vim.uv.fs_stat(result .. ".release") ~= nil
end, 10))
os.remove(result .. ".release")
