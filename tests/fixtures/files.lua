-- Inspect a literal directory. Only the entry names are matched as Lua patterns.
local M = {}

function M.matching(directory, pattern)
  local matches = {}
  for _, name in ipairs(vim.fn.readdir(directory)) do
    if name:match(pattern) then matches[#matches + 1] = directory .. "/" .. name end
  end
  return matches
end

function M.state_file()
  local files = M.matching(vim.fn.stdpath("data") .. "/scoper", "%.json$")
  assert(#files == 1, "expected one published state file, got " .. vim.inspect(files))
  return files[1]
end

function M.backups(path)
  return M.matching(vim.fs.dirname(path), "^" .. vim.pesc(vim.fs.basename(path)) .. "%.corrupt%-")
end

return M
