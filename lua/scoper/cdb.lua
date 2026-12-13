-- Run a job captured by preparation.plan. The editor, headless worker and
-- companion CLI all use this code without consulting live editor state.
-- records.lua validates each command before handing its paths to the scope
-- predicate. Only a complete, current result can become a cache object.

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

-- Verify the winning object's bytes without allocating a second database.
-- Handle short reads and check the final newline written by atomic_write.
local function matches(fd, expected)
  local offset = 0
  while offset < #expected do
    local chunk = Host.uv.fs_read(fd, math.min(256 * 1024, #expected - offset), offset)
    if not chunk or #chunk == 0 or chunk ~= expected:sub(offset + 1, offset + #chunk) then
      return false
    end
    offset = offset + #chunk
  end
  return Host.uv.fs_read(fd, 1, offset) == "\n"
end

-- A stat sandwich prevents recording a newer file's identity for older bytes.
local function intact_object(path, expected)
  local before = M.stamp(path)
  if not before or before.size ~= #expected + 1 then return nil end
  local fd = Host.uv.fs_open(path, "r", 0)
  if not fd then return end
  local valid = matches(fd, expected)
  Host.uv.fs_close(fd)
  if not valid then return end
  local after = M.stamp(path)
  if M.same_stamp(before, after) then return after end
end

-- Match validated records one at a time. A relative file belongs to its
-- command's directory. Two commands can name the same file in different
-- directories, so the cached scope decision needs both fields.
function M.classifier(in_scope, project_root)
  local previous_file, previous_dir, keep
  -- Alternating builds of a translation unit need independent lexical
  -- parent caches. Keep the original single-slot behavior for overflow.
  local caches, count, overflow = {}, 0, {}
  return function(entry)
    if entry.file ~= previous_file or entry.directory ~= previous_dir then
      local directory_cache = caches[entry.directory]
      if not directory_cache then
        if count < 16 then
          directory_cache, count = {}, count + 1
          caches[entry.directory] = directory_cache
        else
          directory_cache = overflow
        end
      end
      local path = Path.absolute(entry.file, entry.directory, nil, directory_cache)
      if project_root and not Path.is_absolute(path) then
        path = Path.absolute(path, project_root)
      end
      previous_file, previous_dir, keep = entry.file, entry.directory, in_scope(path)
    end
    return keep
  end
end

-- ---------------------------------------------------------------------------
-- Run one filter job:
--   job.cc          source compile_commands.json
--   job.root        project root the scope's paths are relative to
--   job.scope       { include, exclude }
--   job.out_dir     cache directory for immutable objects and .scoper-meta.json
--   job.meta        source path/generation and context fingerprint to record
--                   in the advisory meta file (see preparation.lua)
--   job.old_digest  sha256 of the current output, nil when there is none
--
-- Returns a table: { dir, info, changed } when the filter applied,
-- { info } when it couldn't (dir nil), plus `warn` for a message the
-- caller should show (the worker has no UI).
-- ---------------------------------------------------------------------------
function M.run(job)
  if source_changed(job) then return stale_result() end
  local keep
  if job.kind ~= "copy" then
    keep = M.classifier(Scope.compile(job.scope, job.root, true, job.brackets), job.root)
  end
  local encoded, kept, total, index
  if keep and job.index_path and job.meta.source.size >= 256 * 1024 then
    encoded, kept, total, index = require("scoper.row_index").filter(job, keep)
  else
    encoded, kept, total =
      require("scoper.records").encode_file(job.cc, keep, job.require_native_directory)
  end
  if source_changed(job) then return stale_result() end
  if not encoded then
    return {
      reason = "invalid_database",
      source = job.cc,
      info = "compile_commands.json is not valid JSON or is not a compilation database: "
        .. tostring(kept),
    }
  end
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

  -- Stage a complete file before linking or renaming it into place. Worker
  -- scratch space is private so a kill cannot strand a large hidden copy.
  -- Other editors/clangd must not observe a partially written database. Actual
  -- filesystem notifications vary by platform; correctness relies on complete
  -- publication and generation checks, not a particular watcher event sequence.
  local absent = not Host.uv.fs_lstat(out_path)
  local out_stamp = intact_object(out_path, encoded)
  if not out_stamp then
    local ok_w, w_err = Util.atomic_write(out_path, { encoded }, absent, job.staging_dir)
    -- Windows can refuse replacement while a peer has the winning object open.
    -- Reuse it only after verifying the complete bytes and generation.
    out_stamp = intact_object(out_path, encoded) or intact_object(out_path, encoded)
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
  local Lock = require("scoper.lock")
  local lock = Lock.acquire(job.out_dir .. "/.scoper-meta.lock")
  if lock then
    local ok, why = pcall(function()
      if not source_changed(job) then
        Util.atomic_write(
          job.out_dir .. "/.scoper-meta.json",
          { Host.json.encode(meta) },
          false,
          job.staging_dir
        )
      end
    end)
    Lock.release(lock)
    if not ok then return { info = "metadata publication failed: " .. tostring(why) } end
  end

  if source_changed(job) then return stale_result() end

  return {
    dir = result_dir,
    out_stamp = out_stamp,
    reason = job.kind == "copy" and "selected" or "filtered",
    source = job.cc,
    kept = kept,
    total = total,
    context = job.context,
    row_index = index,
    info = ("%d/%d entries kept → %s"):format(kept, total, out_path),
    changed = changed,
  }
end

return M
