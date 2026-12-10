-- Neovim services for the shared storage and compilation database modules.
local M = {
  uv = vim.uv,
  copy = vim.deepcopy,
  json = vim.json,
  is_list = vim.islist,
  levels = vim.log.levels,
  object = vim.empty_dict,
  equal = vim.deep_equal,
  keys = vim.tbl_keys,
  count = vim.tbl_count,
  contains = vim.tbl_contains,
  append = vim.list_extend,
  dirname = vim.fs.dirname,
  sha256 = vim.fn.sha256,
}
M.portable_dir = require("scoper.locations")
function M.state_dir()
  return vim.env.SCOPER_STATE_DIR or (vim.fn.stdpath("data") .. "/scoper")
end
function M.read_bytes(path)
  local lines = vim.fn.readfile(path, "b")
  for i, line in ipairs(lines) do
    lines[i] = line:gsub("\n", "\0")
  end
  return table.concat(lines, "\n")
end
function M.write_lines(lines, path)
  return vim.fn.writefile(lines, path)
end
function M.merge(base, extra)
  return vim.tbl_extend("force", base, extra)
end
return M
