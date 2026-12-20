-- Neovim services for the shared storage and compilation database modules.
-- Both editor entry points load this module before registering commands or
-- opening project state. The standalone executable supplies its own host.
if vim.fn.has("nvim-0.12") == 0 then error("Scoper requires Neovim 0.12 or newer", 0) end

-- vim.json accepts malformed UTF-8. Use the standalone decoder's byte
-- grammar so both hosts agree on documents they can read.
local utf8 = require("scoper.json_tokens")(vim.lpeg).utf8
local function valid_utf8(text)
  return utf8:match(text) ~= nil
end

local M = {
  null = vim.NIL,
  lpeg = vim.lpeg,
  uv = vim.uv,
  copy = vim.deepcopy,
  json = {
    encode = vim.json.encode,
    valid_utf8 = valid_utf8,
    decode = function(text)
      assert(valid_utf8(text), "invalid UTF-8")
      return vim.json.decode(text)
    end,
  },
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
function M.editor_dir(kind)
  local path = vim.fn.stdpath(kind)
  if vim.fn.isabsolutepath(path) == 1 then return path .. "/scoper" end
  -- An empty or relative XDG variable can make even stdpath() relative.
  return M.portable_dir(kind, vim.env.NVIM_APPNAME or "nvim")
end
function M.state_dir()
  local override = vim.env.SCOPER_STATE_DIR
  if override and override ~= "" then return override end
  return M.editor_dir("data")
end
function M.read_bytes(path)
  local lines = vim.fn.readfile(path, "b")
  for i, line in ipairs(lines) do
    lines[i] = line:gsub("\n", "\0")
  end
  return table.concat(lines, "\n")
end
function M.merge(base, extra)
  return vim.tbl_extend("force", base, extra)
end
return M
