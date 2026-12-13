-- lua/scoper/util.lua
--
-- Small helpers shared by ≥2 callers. Kept small on purpose; if this
-- file grows much further, the contents probably want to live in
-- topic-specific modules instead. atomic_write (I/O) is shared by the
-- versioned store and compilation-database publisher.

local Host = require("scoper.host")
local M = {}

-- ---------------------------------------------------------------------------
-- Turn a raw user-command args string into either nil (no arguments) or
-- a list of whitespace-separated tokens. The dispatchers in
-- plugin/scoper.lua use this to forward to the picker (when nil) vs the
-- direct path (when a list).
--
-- A backslash-escaped space ("my\ dir") stays inside its token and is
-- unescaped. That is exactly what `complete = "dir"` inserts for a
-- directory containing spaces, so `:ScoperAdd my<Tab>` works (splitting on
-- every space would give the two bogus paths "my\" and "dir").
-- Only "\" + whitespace is special, so Windows paths ("C:\src\app") pass
-- through untouched.
--
-- Returns:
--   nil           when `s` is empty or whitespace-only
--   { tok, ... }  list of non-empty tokens otherwise
-- ---------------------------------------------------------------------------
function M.split_args(s)
  if not s or s == "" then return nil end
  local out, cur, i = {}, {}, 1
  while i <= #s do
    local c = s:sub(i, i)
    local nxt = s:sub(i + 1, i + 1)
    if c == "\\" and nxt:match("%s") then
      cur[#cur + 1] = nxt
      i = i + 2
    elseif c:match("%s") then
      if #cur > 0 then
        out[#out + 1] = table.concat(cur)
        cur = {}
      end
      i = i + 1
    else
      cur[#cur + 1] = c
      i = i + 1
    end
  end
  if #cur > 0 then out[#out + 1] = table.concat(cur) end
  if #out == 0 then return nil end
  return out
end

-- ---------------------------------------------------------------------------
-- Module availability. `require` inside pcall is enough: under lazy.nvim
-- a package.loaders hook makes require() load lazy plugins on demand, so
-- this both answers the question and (deliberately) loads the backend.
-- Callers must short-circuit any user preference check BEFORE calling
-- this, so we never load a picker the user opted out of.
-- ---------------------------------------------------------------------------
function M.has(mod)
  return (pcall(require, mod))
end

-- Backend preference, shared by pickers.lua and ui.lua. Order matters: the
-- vim.g check must run first so `has()` never force-loads fzf-lua for a
-- telescope user (see above).
function M.prefer_fzf()
  local picker = vim.g.scoper_picker or require("scoper").config.picker
  return picker ~= "telescope" and M.has("fzf-lua")
end

-- ---------------------------------------------------------------------------
-- Per-project key: first 16 hex chars of sha256 of the (already
-- normalized) cwd. Used for both the state store filename and the
-- filtered compile_commands cache dir — it MUST stay one function, or
-- the two could silently disagree about which project is which.
-- ---------------------------------------------------------------------------
function M.cwd_hash(normalized_cwd)
  return Host.sha256(normalized_cwd):sub(1, 16)
end

-- Create missing ancestors. A concurrent worker may create any component
-- between our attempts, so accept EEXIST only for an actual directory.
function M.ensure_directory(path)
  local ok, err, code = Host.uv.fs_mkdir(path, 448)
  if code == "ENOENT" then
    local parent = Host.dirname(path)
    if parent and parent ~= path then
      local made, parent_err = M.ensure_directory(parent)
      if not made then return nil, parent_err end
      ok, err, code = Host.uv.fs_mkdir(path, 448)
    end
  end
  if code == "EEXIST" then
    local stat = Host.uv.fs_stat(path)
    if stat and stat.type == "directory" then return true end
  end
  return ok, err
end

-- ---------------------------------------------------------------------------
-- Publish a private file by link or rename. Background workers can stage
-- under their own cache job directory for cleanup even after a hard kill.
-- A nested mount can separate that directory from the destination. In that
-- case retry with the usual sibling file, never a non-atomic copy.
function M.atomic_write(path, lines, create_only, staging_dir)
  local prefix = staging_dir and staging_dir .. "/payload" or path
  local fd, tmp = Host.uv.fs_mkstemp(prefix .. ".tmp.XXXXXX")
  if not fd then return false, "write failed: " .. tostring(tmp) end
  local data, size
  if #lines == 1 and #lines[1] >= 256 * 1024 then
    -- Scatter/gather keeps the terminating newline separate from a large
    -- compilation database. The complete write still precedes publication.
    data, size = { lines[1], "\n" }, #lines[1] + 1
  else
    data = table.concat(lines, "\n") .. "\n"
    size = #data
  end
  local count, err = Host.uv.fs_write(fd, data, 0)
  local closed, close_error = Host.uv.fs_close(fd)
  if count ~= size or not closed then
    Host.uv.fs_unlink(tmp)
    return false, "write failed: " .. tostring(err or close_error or "incomplete write")
  end
  if create_only then
    local installed, why, code = Host.uv.fs_link(tmp, path)
    if
      installed
      or code == "EEXIST"
      or (code ~= "ENOTSUP" and code ~= "EPERM" and code ~= "ENOSYS")
    then
      Host.uv.fs_unlink(tmp)
      if staging_dir and code == "EXDEV" then return M.atomic_write(path, lines, create_only) end
      return installed == true, why
    end
  end
  local ok, rename_error, code = Host.uv.fs_rename(tmp, path)
  if not ok then
    pcall(Host.uv.fs_unlink, tmp)
    if staging_dir and code == "EXDEV" then return M.atomic_write(path, lines, create_only) end
    return false, "rename failed: " .. tostring(rename_error)
  end
  return true
end

return M
