-- Mason exposes a batch file on Windows. Never execute or parse the wrapper.
-- Consult the already-loaded registry only at Mason's own position in PATH.
local Path = require("scoper.path")
local M = {}

local function from_receipt(registry, root)
  local pkg = registry.get_package("clangd")
  local receipt = pkg:get_receipt():or_else(nil)
  if not receipt then return end
  local bin = receipt:get_links().bin
  -- Older receipts omit the Windows wrapper suffix.
  local target = bin["clangd.cmd"] or bin.clangd
  if type(target) ~= "string" then return end
  target = target:gsub("\\", "/")
  if
    target:find(":", 1, true)
    or target:sub(1, 1) == "/"
    or ("/" .. target):find("/../", 1, true)
  then
    return
  end
  if vim.fs.basename(target):lower() ~= "clangd.exe" then return end

  local install = Path.normalize(pkg:get_install_path())
  if not Path.is_absolute(install) or not Path.is_under(install, root) then return end
  local candidate = Path.absolute(target, install)
  local real_root = vim.uv.fs_realpath(root)
  local real_install = vim.uv.fs_realpath(install)
  local real = vim.uv.fs_realpath(candidate)
  if
    real_root
    and real_install
    and real
    and Path.is_under(real_install, real_root)
    and Path.is_under(real, real_install)
    and Path.is_under(candidate, install)
  then
    return candidate
  end
end

function M.clangd(directory)
  local settings = package.loaded["mason.settings"]
  local registry = package.loaded["mason-registry"]
  if not settings or not registry then return end
  local root = settings.current and settings.current.install_root_dir
  if type(root) ~= "string" or not Path.is_absolute(Path.normalize(root)) then return end
  if Path.key(directory) ~= Path.key(root .. "/bin") then return end
  if vim.fn.filereadable(directory .. "/clangd.cmd") ~= 1 then return end
  -- Re-read at launch so upgrades and custom install roots need no cached
  -- version. A missing package or broken receipt must not mask a later LLVM.
  local ok, candidate = pcall(from_receipt, registry, root)
  if ok then return candidate end
end

return M
