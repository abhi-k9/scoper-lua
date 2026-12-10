-- lua/scoper/cdb.lua
--
-- The expensive half of the clangd filter: read compile_commands.json,
-- keep the entries in scope, write the result and its meta file. Every
-- input arrives in `job` (built by pipeline.lua) and nothing is read from
-- scoper's state, so the same code runs in this Neovim and in the
-- background process pipeline.lua starts (cdb_worker.lua) to keep expensive
-- database parsing/filtering out of the main loop during ordinary reloads.

local Host = require("scoper.host")
local Scope = require("scoper.scope")
local Path = require("scoper.path")
local Util = require("scoper.util")

local M = {}

-- A cheap generation identity for source files and immutable output objects.
-- Include ctime/inode as well as mtime/size: same-size edits and atomic source
-- replacement must not reuse metadata from an earlier file generation.
local stamp_fields = { "size", "mtime_sec", "mtime_nsec", "ctime_sec", "ctime_nsec", "ino", "dev" }
function M.stamp(path)
  local stat = Host.uv.fs_stat(path)
  if not stat or stat.type ~= "file" then return nil end
  return {
    size = stat.size,
    mtime_sec = stat.mtime.sec,
    mtime_nsec = stat.mtime.nsec,
    ctime_sec = stat.ctime.sec,
    ctime_nsec = stat.ctime.nsec,
    -- Avoid JSON number rounding of large Windows file IDs between runs.
    ino = ("%.0f"):format(stat.ino),
    dev = ("%.0f"):format(stat.dev),
  }
end

function M.same_stamp(left, right)
  if type(left) ~= "table" or type(right) ~= "table" then return false end
  for _, field in ipairs(stamp_fields) do
    if left[field] ~= right[field] then return false end
  end
  return true
end

local function source_changed(job)
  return not M.same_stamp(job.meta.source, M.stamp(job.cc))
end

local function stale_result()
  return { info = "compile_commands.json changed while filtering", stale_source = true }
end

-- Bound GC work to the size of this job and respect the host's GC setting.
function M.step_gc(size)
  if collectgarbage("isrunning") then
    collectgarbage("step", math.min(4096, math.ceil(size / 1024)))
  end
end

local function read_file(path, size)
  local fd = Host.uv.fs_open(path, "r", 0)
  if not fd then return nil end
  local content = Host.uv.fs_read(fd, size, 0)
  Host.uv.fs_close(fd)
  if content and #content == size then return content end
end

-- A stat sandwich prevents recording a newer file's identity for older bytes.
local function intact_object(path, expected)
  local before = M.stamp(path)
  if not before or before.size ~= #expected + 1 then return nil end
  local bytes = read_file(path, before.size)
  if not bytes or bytes:sub(-1) ~= "\n" or bytes:find(expected, 1, true) ~= 1 then return nil end
  local after = M.stamp(path)
  if M.same_stamp(before, after) then return after end
end

-- ---------------------------------------------------------------------------
-- The entries whose file `in_scope(path)` accepts.
--
-- A compile_commands entry's `file` may be relative — per the JSON Compilation
-- Database spec it is then relative to that entry's own `directory`, NOT to
-- nvim's cwd. We resolve against `directory` first so databases that emit a
-- relative `file` (some generators do) classify correctly. Absolute `file`
-- values are passed through unchanged.
-- ---------------------------------------------------------------------------
function M.filter(entries, in_scope, project_root)
  local kept, directory_cache = {}, {}
  local last_file, last_directory, keep
  for _, e in ipairs(entries) do
    if type(e.file) == "string" then
      -- Adjacent compile variants often share a translation unit. Membership
      -- depends only on its path and the fixed scope, independent of argv.
      if e.file ~= last_file or e.directory ~= last_directory then
        local file = e.file
        if type(e.directory) == "string" then
          file = Path.absolute(file, e.directory, nil, directory_cache)
        end
        if project_root and not Path.is_absolute(file) then
          file = Path.absolute(file, project_root)
        end
        last_file, last_directory, keep = e.file, e.directory, in_scope(file)
      end
      if keep then kept[#kept + 1] = e end
    end
  end
  return kept
end

local function string_list(values)
  if not Host.is_list(values) then return false end
  for _, value in ipairs(values) do
    if type(value) ~= "string" then return false end
  end
  return true
end

-- Why `entries` isn't a JSON Compilation Database, or nil if it is: a list
-- of objects, each with a string `file` and `directory` and a string
-- `command` or a list of string `arguments`. A bad database is reported
-- and the previous filtered output is left in place.
function M.invalid(entries)
  if not Host.is_list(entries) then return "the top level is not a list" end
  for i, e in ipairs(entries) do
    if type(e) ~= "table" then return ("entry %d is not an object"):format(i) end
    if type(e.file) ~= "string" or type(e.directory) ~= "string" then
      return ("entry %d has no file or directory"):format(i)
    end
    if type(e.command) ~= "string" and not string_list(e.arguments) then
      return ("entry %d has neither a command nor a list of arguments"):format(i)
    end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- Run one filter job:
--   job.cc          source compile_commands.json
--   job.root        project root the scope's paths are relative to
--   job.scope       { include, exclude }
--   job.out_dir     where compile_commands.json + .scoper-meta.json go
--   job.meta        source path/generation and context fingerprint to record
--                   in the advisory meta file (see pipeline.lua)
--   job.old_digest  sha256 of the current output, nil when there is none
--
-- Returns a table: { dir, info, changed } when the filter applied,
-- { info } when it couldn't (dir nil), plus `warn` for a message the
-- caller should show (the worker has no UI).
-- ---------------------------------------------------------------------------
function M.run(job)
  if source_changed(job) then return stale_result() end
  local ok, entries = false, nil
  do
    local contents = read_file(job.cc, job.meta.source.size)
    if contents and not contents:find("\0", 1, true) then
      if contents:sub(1, 3) == "\239\187\191" then contents = contents:sub(4) end
      ok, entries = pcall(Host.json.decode, contents)
    end
  end
  if source_changed(job) then return stale_result() end
  if not ok or type(entries) ~= "table" then
    return { info = "compile_commands.json is not valid JSON" }
  end
  local bad = M.invalid(entries)
  if bad then return { info = "compile_commands.json is not a compilation database: " .. bad } end

  if job.require_native_directory then
    for _, entry in ipairs(entries) do
      local dir = entry.directory
      if
        not Path.is_absolute(Path.normalize(dir))
        or (not Path.is_windows and dir:match("^[/\\][/\\]"))
      then
        return { info = "compilation directory needs a native absolute path: " .. dir }
      end
    end
  end
  local total = #entries
  if job.kind ~= "copy" then
    entries = M.filter(entries, Scope.compile(job.scope, job.root, true, job.brackets), job.root)
  end
  local kept = #entries
  if kept < total then M.step_gc(job.meta.source.size * (total - kept) / total) end
  -- Workers run in separate Lua processes with different table iteration orders.
  -- Canonicalize object keys so identical commands reuse the same object.
  local encoded = Host.json.encode(entries, { sort_keys = true })
  -- Did the database clangd will read actually change? Source-database
  -- edits affecting only entries outside this scope rewrite nothing, so
  -- automatic reload can skip restarting clangd. Different scope contents
  -- use separate directories. The meta file hashes the current output.
  local digest = Host.sha256(encoded)
  local changed = digest ~= job.old_digest
  -- Content-addressed outputs are immutable to cooperating writers. A newer
  -- source generation can update the advisory metadata pointer without
  -- changing the file an older clangd instance is already reading.
  local result_dir = job.out_dir .. "/objects/" .. digest
  local out_path = result_dir .. "/compile_commands.json"
  if source_changed(job) then return stale_result() end

  local made, mkdir_error = Util.ensure_directory(result_dir)
  if not made then
    return {
      info = "cannot create filter cache: " .. tostring(mkdir_error),
      warn = "Scoper: cannot create filter cache: " .. tostring(mkdir_error),
    }
  end

  -- Publish the complete object via a same-directory temporary file + rename.
  -- Other editors/clangd must not observe a partially written database. Actual
  -- filesystem notifications vary by platform; correctness relies on complete
  -- publication and generation checks, not a particular watcher event sequence.
  local out_stamp = intact_object(out_path, encoded)
  if not out_stamp then
    local ok_w, w_err = Util.atomic_write(out_path, { encoded })
    -- Windows can refuse replacement while a peer has the winning object open.
    -- Reuse it only after verifying the complete bytes and generation.
    out_stamp = intact_object(out_path, encoded)
    if not ok_w and not out_stamp then
      return {
        info = "filter " .. w_err,
        warn = "Scoper: failed to install filtered compile_commands: " .. w_err,
      }
    end
    if not out_stamp then
      return {
        info = "filtered database changed during publication",
        stale_output = true,
      }
    end
  end

  if source_changed(job) then return stale_result() end

  -- Best-effort: a failed meta write just means the next run re-filters.
  local meta =
    Host.merge(job.meta, { digest = digest, out_stamp = out_stamp, kept = kept, total = total })
  Util.atomic_write(job.out_dir .. "/.scoper-meta.json", { Host.json.encode(meta) })

  if source_changed(job) then return stale_result() end

  return {
    dir = result_dir,
    out_stamp = out_stamp,
    reason = job.kind == "copy" and "selected" or "filtered",
    source = job.cc,
    kept = kept,
    total = total,
    context = job.context,
    info = ("%d/%d entries kept → %s"):format(kept, total, out_path),
    changed = changed,
  }
end

return M
