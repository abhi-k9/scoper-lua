-- One replaceable index per compilation database. It contains byte ranges
-- and decoded path operands only. Compiler arguments stay in the source.
-- Every new scope still evaluates its own captured predicate in source order.
local Host = require("scoper.host")
local Util = require("scoper.util")
local Records = require("scoper.records")
local has_buffer, Buffer = pcall(require, "string.buffer")
local M = {}

local LIMIT = 8 * 1024 * 1024
local HEADER = 2 * (64 + 1) -- two newline-terminated SHA-256 hex strings
local DIRECTORY = string.byte("+")
local CHUNK = 256 * 1024

-- Include the validation policy. A CLI request requiring native directories
-- must never rely on a previous editor's more permissive validation.
local function generation(job)
  return Host.sha256(Host.json.encode({
    1,
    job.cc,
    job.meta.source,
    job.require_native_directory == true,
  }, { sort_keys = true }))
end

local function contents(path, limit)
  local stat = Host.uv.fs_lstat(path)
  if not stat or stat.type ~= "file" or stat.size > limit then return end
  local fd = Host.uv.fs_open(path, "r", 0)
  if not fd then return end
  local bytes = Host.uv.fs_read(fd, stat.size, 0)
  Host.uv.fs_close(fd)
  if bytes and #bytes == stat.size then return bytes end
end

-- Read ahead for dense matches without loading the entire database. Skipping
-- a row skips both its JSON parse and path extraction, even on a shared page.
local function select_rows(fd, data, keep, size)
  local start, chunk, total, previous = 0, "", 0, 0
  local append, finish = Records.writer()
  local pos, directory = 1, nil
  while pos <= #data do
    -- A directory header applies to all following entries until it changes.
    if data:byte(pos) == DIRECTORY then
      directory, pos = data:match("^%+([^\n]*)\n()", pos)
    end
    local offset, length, file, next_pos = data:match("^(%d+) (%d+) ([^\n]*)\n()", pos)
    offset, length = tonumber(offset), tonumber(length)
    assert(directory and next_pos and offset >= previous and length > 0 and offset + length <= size)
    previous, pos, total = offset + length, next_pos, total + 1
    if keep({ file = file, directory = directory }, offset, length) then
      if offset + length > start + #chunk then
        start = offset
        chunk = assert(Host.uv.fs_read(fd, math.max(CHUNK, length), start))
      end
      local first = offset - start + 1
      assert(first + length - 1 <= #chunk)
      append(Records.canonical_row(chunk, first, length))
    end
  end
  local output, count = finish()
  return output, count, total
end

local function reuse(job, keep, id)
  local bytes = contents(job.index_path, LIMIT + HEADER)
  if not bytes or #bytes <= HEADER then return end
  local key, digest, first = bytes:match("^([a-f0-9]+)\n([a-f0-9]+)\n()")
  if key ~= id or first ~= HEADER + 1 then return end
  local data = bytes:sub(first)
  if Host.sha256(data) ~= digest then return end
  local fd = Host.uv.fs_open(job.cc, "r", 0)
  if not fd then return end
  local ok, output, count, total = pcall(select_rows, fd, data, keep, job.meta.source.size)
  Host.uv.fs_close(fd)
  if ok then return output, count, total end
end

-- Read-only consumers may build a projection of locations in source order.
-- On failure discard even a partial projection before streaming the source.
function M.visit(job, visit)
  local function skip(entry, offset, length)
    visit(entry, offset, length)
    return false
  end
  local ok, output = pcall(reuse, job, skip, generation(job))
  return ok and output ~= nil
end

-- The sidecar is advisory. A partial write, race with a new generation or
-- unreadable index costs one full validation. A reader sees a complete file
-- with a matching generation and checksum or ignores it.
function M.filter(job, keep)
  local id = generation(job)
  local ok, output, count, total = pcall(reuse, job, keep, id)
  if ok and output then return output, count, total, "reused" end

  -- LuaJIT's buffer avoids interning one concatenated string per command.
  -- Other Lua builds can still consume the index or stream without one.
  local buffer = has_buffer and Buffer.new()
  local directory
  local function remember(entry, offset, length)
    if not buffer then return end
    if entry.directory ~= directory then
      directory = entry.directory
      if directory:find("\n", 1, true) then
        buffer = nil
        return
      end
      buffer:put("+", directory, "\n")
    end
    if entry.file:find("\n", 1, true) then
      buffer = nil
      return
    end
    buffer:put(offset, " ", length, " ", entry.file, "\n")
    if #buffer > LIMIT then buffer = nil end
  end
  output, count, total =
    Records.encode_file(job.cc, keep, job.require_native_directory, buffer and remember)
  if output and buffer and #buffer > 0 then
    local body = tostring(buffer)
    local function publish()
      if not Util.ensure_directory(Host.dirname(job.index_path)) then return false end
      return Util.atomic_write(
        job.index_path,
        { id, Host.sha256(body), body:sub(1, -2) },
        false,
        job.staging_dir
      )
    end
    local written, installed = pcall(publish)
    if written and installed then return output, count, total, "built" end
  end
  return output, count, total, "skipped"
end

return M
