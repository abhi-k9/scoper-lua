-- Windows Mason exposes a .cmd launcher. Only consult an already loaded
-- installation, at its own PATH entry. Never open or run the launcher.
local Path = require("scoper.path")
local M = {}

local function real_child(path, parent)
  local real = vim.uv.fs_realpath(path)
  if not real then return end
  local key, base = Path.key(real), Path.key(parent)
  if key ~= base and Path.key_under(key, base) then return real end
end

local function receipt_target(receipt)
  if not receipt or receipt:get_name() ~= "clangd" then return end
  local schema = receipt:get_schema_version()
  if schema ~= "1.0" and schema ~= "1.1" and schema ~= "2.0" then return end
  -- Only schema 1.0 omitted the Windows suffix from the link name.
  local target = receipt:get_links().bin[schema == "1.0" and "clangd" or "clangd.cmd"]
  if type(target) ~= "string" or target:find('[%c:;<>|"?*]') then return end
  target = target:gsub("\\", "/")
  -- Reject absolute paths, traversal and Win32 aliases before normalization.
  if target:sub(1, 1) == "/" or target:find("//", 1, true) or target:find("[. ]/") then return end
  if (target:match("[^/]+$") or ""):lower() == "clangd.exe" then return target end
end

local function from_receipt(registry, root, directory)
  local real_root = vim.uv.fs_realpath(root)
  if not real_root then return end
  local launcher = directory .. "/clangd.cmd"
  local stat = vim.uv.fs_lstat(launcher)
  if not stat or stat.type ~= "file" or not real_child(launcher, real_root) then return end

  local pkg = registry.get_package("clangd")
  local install = Path.normalize(pkg:get_install_path())
  if not Path.is_absolute(install) or not Path.is_under(install, root) then return end
  local real_install = real_child(install, real_root)
  if not real_install or not real_child(pkg:get_receipt_path(), real_install) then return end
  local target = receipt_target(pkg:get_receipt():or_else(nil))
  if not target then return end
  local candidate = Path.normalize(install .. "/" .. target)
  local real = real_child(candidate, real_install)
  if real and vim.fs.basename(real):lower() == "clangd.exe" then return candidate end
end

function M.clangd(directory)
  local settings = package.loaded["mason.settings"]
  local registry = package.loaded["mason-registry"]
  if not settings or not registry then return end
  local root = settings.current and settings.current.install_root_dir
  if type(root) ~= "string" or not Path.is_absolute(Path.normalize(root)) then return end
  if Path.key(directory) ~= Path.key(root .. "/bin") then return end
  -- An upgrade in another editor can replace the receipt at any time.
  -- A missing package or broken receipt must leave later PATH entries eligible.
  local ok, candidate = pcall(from_receipt, registry, root, directory)
  if ok then return candidate end
end

return M
