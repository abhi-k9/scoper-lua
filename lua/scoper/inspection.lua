-- On-demand exact lookup. The session owner supplies the resolution and
-- captures the plan on delivery. Only read() needs the database contents.
local Host = require("scoper.host")
local Path = require("scoper.path")
local Cdb = require("scoper.cdb")
local Scope = require("scoper.scope")
local Preparation = require("scoper.preparation")
local M = {}
local MAX_BYTES = 1024 * 1024
local MAX_ARGUMENTS = 16384

local errors = {
  invalid_path = "Provide a source path or open a named source buffer.",
  ambiguous_database = "Multiple databases found. Select a build first.",
  missing_database = "No readable database selected. Generate compile_commands.json or select a build.",
  invalid_database = "Cannot read a valid compilation database. Check the generated JSON and retry.",
  stale = "Project, scope or database changed. Refresh the inspection.",
  too_large = "Matching commands exceed the inspection limit. Narrow the build database.",
  worker_failed = "Inspection worker failed or timed out. Retry the inspection.",
}
function M.error(code)
  return { code = code, message = errors[code] }
end

function M.request(root, cache, selection, path)
  if type(path) ~= "string" or path == "" or path:find("%z") then
    return nil, M.error("invalid_path")
  end
  local cc = selection.path
  if not cc then
    return nil, M.error(selection.ambiguous and "ambiguous_database" or "missing_database")
  end
  local stamp = Cdb.stamp(cc)
  if not stamp then return nil, M.error("missing_database") end
  return {
    root = root,
    cc = cc,
    path = Path.absolute(path, root),
    meta = { source = stamp },
    index_path = Preparation.index_path(root, cache, cc),
  }
end

function M.current(job)
  return Cdb.same_stamp(job.meta.source, Cdb.stamp(job.cc))
end

-- Only an interactive worker retains a projection, for one generation.
-- Bound both path bytes and Lua table count. On overflow finish the scan
-- for this target alone. No command strings enter the retained index.
local function projection(target, key, retain)
  local rows = retain and {} or nil
  local matches, count, bytes, matched_bytes = {}, 0, 0, 0
  local function visit(entry, offset, length)
    local name = key(entry)
    if rows then
      count, bytes = count + 1, bytes + #name
      if count > 65536 or bytes > 8 * 1024 * 1024 then rows = nil end
    end
    local ranges
    if name == target then
      matched_bytes = matched_bytes + length
      if matched_bytes <= MAX_BYTES then ranges = matches end
    elseif rows then
      ranges = rows[name] or {}
    end
    if ranges then
      ranges[#ranges + 1], ranges[#ranges + 2] = offset, length
      if rows then rows[name] = ranges end
    end
  end
  return visit,
    function()
      if matched_bytes > MAX_BYTES then return end
      return matches, rows
    end
end

local function skip()
  return false
end

local function locate(job, key, target, retain)
  local visit, finish = projection(target, key, retain)
  local method = "index"
  if not require("scoper.row_index").visit(job, visit) then
    -- A corrupt sidecar might already have supplied a prefix of the rows.
    visit, finish = projection(target, key, retain)
    method = "stream"
    if not require("scoper.records").encode_file(job.cc, skip, false, visit) then
      return nil, M.error("invalid_database")
    end
  end
  local ranges, rows = finish()
  if not ranges then return nil, M.error("too_large") end
  return ranges, rows, method
end

local function read_matches(fd, ranges, key, target)
  if #ranges > 8192 then return nil, M.error("too_large") end
  local entries, size, operands = {}, 0, 0
  for i = 1, #ranges, 2 do
    local length = ranges[i + 1]
    size = size + length
    if size > MAX_BYTES then return nil, M.error("too_large") end
    local bytes = assert(Host.uv.fs_read(fd, length, ranges[i]))
    assert(#bytes == length)
    local row = Host.json.decode(bytes)
    assert(key(row) == target)
    -- Bound the number of display lines even for many tiny JSON strings.
    if row.arguments and #row.arguments > MAX_ARGUMENTS then return nil, M.error("too_large") end
    local entry = require("scoper.compiler").describe(row)
    operands = operands + #(entry.arguments or entry.tokens or {})
    if operands > MAX_ARGUMENTS then return nil, M.error("too_large") end
    entries[#entries + 1] = entry
  end
  return entries
end

-- A reader belongs to one process. Pass false in a single-shot CLI.
function M.reader(retain)
  local previous, locations, partial
  return function(job)
    if not M.current(job) then return nil, M.error("stale") end
    local aliases = {}
    local function identity(path)
      return Path.fold(Path.expand_short(path, aliases))
    end
    local key = Cdb.classifier(identity, job.root)
    local target = identity(job.path)
    local ranges, method
    local same = previous
      and previous.root == job.root
      and previous.cc == job.cc
      and Cdb.same_stamp(previous.meta.source, job.meta.source)
    if same and (not partial or locations[target]) then
      ranges, method = locations[target] or {}, "memory"
    else
      -- Above the projection cap remember only the latest exact query.
      -- A different target still gets a complete scan, without rebuilding
      -- and dropping a large partial table on every request.
      local project = retain and not same
      if previous then
        locations, previous = nil, nil
        Cdb.step_gc(job.meta.source.size)
      end
      local ok, found, rows, source = pcall(locate, job, key, target, project)
      if not M.current(job) then return nil, M.error("stale") end
      if not ok then return nil, M.error("invalid_database") end
      if not found then return nil, rows end
      ranges, method = found, source
      if retain then
        locations, previous, partial = rows or { [target] = found }, job, not rows
      end
    end
    local fd = Host.uv.fs_open(job.cc, "r", 0)
    if not fd then return nil, M.error("stale") end
    local ok, entries, err = pcall(read_matches, fd, ranges, key, target)
    Host.uv.fs_close(fd)
    if not M.current(job) then return nil, M.error("stale") end
    if not ok then return nil, M.error("invalid_database") end
    if err then return nil, err end
    return { entries = entries, lookup = method }
  end
end

-- Query the same cheap preparation plan used by clangd without ever running
-- its job. Membership is deduced only for an intact, current filtered object.
-- Exact matches have the same lexical key and hence the same scope decision.
function M.report(job, result, state, cache, mode)
  local plan = Preparation.plan(
    state,
    cache,
    mode,
    { path = job.cc },
    function() end,
    { stale_ok = true }
  )
  local scope, enabled = state.active_scope(), state.is_enabled()
  local decision = Scope.explain(scope or {}, job.root, job.path, enabled)
  local report = {
    root = job.root,
    path = job.path,
    scope = state.active_name(),
    enabled = enabled,
    mode = mode,
    decision = decision,
    database = job.cc,
    source_stamp = job.meta.source,
    effective_stamp = plan and not plan.stale and plan.out_stamp or nil,
    lookup = result.lookup,
    preparation = plan and plan.reason or "pending",
    entries = result.entries,
    count = #result.entries,
    in_original = #result.entries > 0,
  }
  if plan and plan.dir and not plan.stale then
    report.effective_database = plan.dir .. "/compile_commands.json"
    if plan.reason == "cached" then report.in_filtered = report.in_original and decision.matched end
  elseif
    plan
    and (
      plan.reason == "selected"
      or plan.reason == "scope_disabled"
      or plan.reason == "empty_scope"
    )
  then
    report.effective_database = job.cc
  end
  if not M.current(job) then return nil, M.error("stale") end
  return report
end

return M
