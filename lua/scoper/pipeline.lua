-- Database selection, filtering, immutable cache and background delivery.
-- This module consumes captured scope data; clangd configuration belongs to lsp.lua.
local State = require("scoper.state")
local Path = require("scoper.path")
local Util = require("scoper.util")
local Cdb = require("scoper.cdb")
local Database = require("scoper.database")
local Preparation = require("scoper.preparation")
local read_json = Preparation.read_json
local M = {}

local function config()
  return require("scoper").config or {}
end
function M.mode()
  return (config().lsp or {}).mode or "filtered"
end
function M.resolve(context)
  local opts = vim.deepcopy(config().compilation_database or {})
  local selected = State.database()
  if selected then
    opts.path, opts.resolver = selected, nil
  end
  if opts.resolver then context = context or State.snapshot() end
  local ok, result =
    pcall(Database.resolve, State.root(), opts, context, (config().lsp or {}).mode == nil)
  local selection = ok and result
    or { candidates = {}, reason = "database resolution failed: " .. tostring(result) }
  return vim.deepcopy(selection)
end
-- Reuse a resolution only within the same operation. Independent callers still
-- resolve afresh, including arbitrary resolver callbacks and external changes.
function M.context_key(selection, brackets)
  local snap = State.snapshot()
  selection = selection or M.resolve(snap)
  local lsp = config().lsp or {}
  return vim.fn.sha256(vim.json.encode({
    snap.root,
    snap.scope,
    snap.revision or 0,
    snap.enabled == true,
    snap.definition or vim.NIL,
    M.mode(),
    selection.path or vim.NIL,
    selection.requested or vim.NIL,
    lsp.cmd or vim.NIL,
    lsp.clangd_args or vim.NIL,
    lsp.extra_args or vim.NIL,
    lsp.query_drivers or vim.NIL,
    brackets or (snap.definition and Path.capture_brackets(snap.definition.include)),
  }, { sort_keys = true })),
    selection
end

local prepare, finish

-- ---------------------------------------------------------------------------
-- Filter compile_commands.json, write the result, return either:
--   * out_dir, info, changed — filter applied. out_dir is the path to
--                     pass to clangd via --compile-commands-dir; `changed`
--                     says whether the database clangd reads differs from
--                     what was there before.
--   * nil, info     — no filter applied (by design or by impossibility).
--                     `info` says ONLY why; the caller (clangd_cmd) is
--                     responsible for deciding what to do next (point
--                     clangd at the unfiltered file vs. fall back to
--                     built-in discovery) and appending that decision
--                     to the message.
--
-- With `opts.stale_ok`, preparation does not parse the database: a previous
-- intact object can be returned with a pending refresh. With no intact object,
-- the result is nil, "filter pending"; the fourth value requests a later refresh.
--
-- The `info` strings carry no "Scoper LSP: " prefix and no
-- speculation about clangd's behavior; the notify path adds the prefix
-- once and clangd_cmd appends the actual disposition.
--
-- Runs the filter in THIS Neovim; reloads use M._filter_async instead.
-- ---------------------------------------------------------------------------
function M.write_filtered_compile_commands(opts)
  local selection, failure
  for _ = 1, 2 do
    local res, job
    res, job, selection = prepare(opts, selection)
    if job then
      res = Cdb.run(job)
      if res.dir then res.source_stamp = job.meta.source end
      -- Reclaim temporary record buffers before returning to editor callbacks.
      if job.meta.source then Cdb.step_gc(job.meta.source.size) end
    end
    local same_context = true
    if job then
      -- Source stamps alone do not detect a resolver selecting another build.
      -- Keep this resolution for a retry or finish instead of discovering again.
      local context
      context, selection = M.context_key()
      same_context = job.context == context
    end
    if not same_context then
      failure = "project, scope or database selection kept changing while filtering"
    elseif res.stale_output then
      failure = "filtered database kept changing during publication"
    elseif
      not res.stale_source and (not job or Cdb.same_stamp(job.meta.source, Cdb.stamp(job.cc)))
    then
      return finish(res, selection)
    else
      failure = "compile_commands.json kept changing while filtering"
    end
  end
  return finish({ info = failure }, selection)
end

function prepare(opts, selection)
  local mode = M.mode()
  if mode ~= "disabled" and mode ~= "native" then selection = selection or M.resolve() end
  return Preparation.plan(
    State,
    vim.fn.stdpath("cache") .. "/scoper",
    mode,
    selection,
    M.context_key,
    opts
  )
end

-- A cache hit updates the filter result without launching a worker. Keep
-- the last worker outcome separately so status() can still report it.
local last_worker, latest_worker
local live_workers = {}
local function worker_status()
  local worker = latest_worker
  if not worker or not live_workers[worker] then return vim.deepcopy(last_worker) end
  return {
    outcome = worker.cancelled and "cancelling" or "running",
    ms = math.floor((vim.uv.hrtime() - worker.started) / 1e6),
    source = worker.source,
  }
end

function finish(res, selection)
  local context
  context, selection = M.context_key(selection)
  M._last_result = vim.tbl_extend("force", vim.deepcopy(res), {
    context_key = context,
    mode = M.mode(),
    selection = vim.deepcopy(selection),
    reason = res.reason or (res.dir and "filtered" or "unavailable"),
    freshness = res.stale and "pending"
      or ((res.dir or res.reason == "selected") and "ready" or "unfiltered"),
    at = os.date("%Y-%m-%d %H:%M:%S"),
  })
  if res.warn then vim.notify(res.warn, vim.log.levels.WARN) end
  return res.dir, res.info, res.changed, res.stale, selection, context
end
function M.status()
  local mode = M.mode()
  if mode == "disabled" or mode == "native" then
    return {
      mode = mode,
      reason = mode,
      freshness = mode,
      selection = {
        candidates = {},
        reason = mode == "native" and "native discovery" or "disabled",
      },
      worker = worker_status(),
    }
  end
  local last = M._last_result or {}
  local selection = M.resolve()
  if last.context_key ~= M.context_key(selection) then last = {} end
  -- A watcher may be debouncing, or absent in manual mode. Do not present
  -- a previously validated object as ready after a source rewrite or eviction.
  local freshness = last.freshness
  if
    last.dir
    and freshness == "ready"
    and (
      not Cdb.same_stamp(last.source_stamp, Cdb.stamp(last.source))
      or not Cdb.same_stamp(last.out_stamp, Cdb.stamp(last.dir .. "/compile_commands.json"))
    )
  then
    freshness = "stale"
  end
  return vim.tbl_extend("force", vim.deepcopy(last), {
    mode = mode,
    selection = selection,
    reason = last.reason or selection.reason,
    freshness = freshness or "unprepared",
    worker = worker_status(),
  })
end

-- ---------------------------------------------------------------------------
-- The companion CLI and the headless Neovim fallback both run cdb.run.
-- The job and result travel as JSON files next to the cache. Legacy reloads
-- may fall back to synchronous work after worker startup/failure, warning once.
-- opts.no_sync (used by the strict startup gate) reports failure instead.
-- A worker timeout reports no prepared output; lsp.lua chooses the fallback.
-- ---------------------------------------------------------------------------
local worker_script =
  Path.normalize(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/cdb_worker.lua")

function M._worker_cmd(job_path, result_path)
  local executable = require("scoper.companion").resolve(config().executable)
  if executable then return { executable, "worker", job_path, result_path } end
  return { vim.v.progpath, "--clean", "--headless", "-l", worker_script, job_path, result_path }
end

local WORKER_TIMEOUT_MS = 120000

local warned_fallback = false
function M.cancel_workers(user_request, except_context)
  local cancelled = false
  for worker in pairs(live_workers) do
    if not worker.cancelled and worker.context ~= except_context then
      worker.cancelled = true
      worker.user_request = user_request
      if worker.process then pcall(worker.process.kill, worker.process, 9) end
      cancelled = true
    end
  end
  return cancelled
end

-- Calls cb(result) on the main loop, exactly once. A new operation can
-- supersede old requests before their process exit callbacks are delivered.
local function run_in_background(job, cb, opts)
  local started = vim.uv.hrtime()
  local worker = { started = started, source = job.cc, context = job.context }
  latest_worker = worker
  local directory, job_path, result_path
  local function cleanup(outcome)
    live_workers[worker] = nil
    if directory then
      os.remove(job_path)
      os.remove(result_path)
      vim.uv.fs_rmdir(directory)
    end
    if worker == latest_worker then
      last_worker = { outcome = outcome, ms = math.floor((vim.uv.hrtime() - started) / 1e6) }
      latest_worker = nil
    end
  end
  local function run_here(why)
    if opts and opts.no_sync then
      cleanup("failed (" .. why .. ")")
      return cb({ info = "background preparation failed: " .. why, reason = "worker_failed" })
    end
    -- A project or scope switch can supersede a worker before its failure
    -- arrives. Avoid parsing that entire database on the editor thread.
    if job.context ~= M.context_key() then
      cleanup("superseded")
      return cb({ obsolete = true })
    end
    cleanup("failed (" .. why .. "), filtered in this Neovim")
    if not warned_fallback then
      warned_fallback = true
      vim.notify(
        "Scoper LSP: background filter failed (" .. why .. "); filtering in this Neovim instead",
        vim.log.levels.WARN
      )
    end
    local ok, res = pcall(Cdb.run, job)
    cb(ok and res or { info = "filter failed: " .. tostring(res) })
  end

  local made, mkdir_error = Util.ensure_directory(job.out_dir)
  if not made then
    cleanup("failed (cannot create cache directory)")
    return cb({
      info = "cannot create filter cache: " .. tostring(mkdir_error),
      warn = "Scoper LSP: cannot create filter cache: " .. tostring(mkdir_error),
    })
  end
  directory = vim.uv.fs_mkdtemp(job.out_dir .. "/.scoper-job-XXXXXX")
  if not directory then return run_here("cannot create private worker directory") end
  job_path, result_path = directory .. "/request.json", directory .. "/result.json"
  local wrote, write_error = Util.atomic_write(job_path, { vim.json.encode(job) })
  if not wrote then return run_here(write_error) end
  local timeout = WORKER_TIMEOUT_MS
  if opts and opts.no_sync then
    timeout = math.min(timeout, (config().lsp or {}).prepare_timeout_ms or 5000)
  end
  local ok, err = pcall(function()
    local cmd = M._worker_cmd(job_path, result_path)
    live_workers[worker] = true
    worker.process = vim.system(cmd, { text = true, timeout = timeout }, function(proc)
      vim.schedule(function()
        if worker.cancelled then
          cleanup("cancelled")
          return cb({ obsolete = true, cancelled = worker.user_request })
        end
        if proc.code == 0 and (proc.signal or 0) == 0 then
          local res = read_json(result_path)
          if not res or type(res.info) ~= "string" then return run_here("invalid worker result") end
          if res.dir ~= nil then
            -- A cache cleanup or concurrent repair can replace the object
            -- between worker verification and delivery on the main loop.
            if type(res.dir) ~= "string" or res.context ~= job.context then
              return run_here("worker output unavailable or changed")
            end
            local stamp = Cdb.stamp(res.dir .. "/compile_commands.json")
            if not stamp then return run_here("worker output unavailable or changed") end
            if not Cdb.same_stamp(res.out_stamp, stamp) then
              cleanup("output replaced")
              return cb({ stale_output = true })
            end
          end
          cleanup("ok")
          return cb(res)
        end
        if proc.code == 124 then
          cleanup("timed out")
          return cb({
            info = ("filter timed out after %g s"):format(timeout / 1000),
          })
        end
        run_here(("exit %d: %s"):format(proc.code, vim.trim(proc.stderr or "")))
      end)
    end)
  end)
  if not ok then run_here(tostring(err)) end
end

-- Normally prepares in a worker, with the compatibility fallback described
-- above. Calls cb(dir, info, changed, stale) when done, or immediately for a
-- warm/no-preparation result. Obsolete context results set the fifth value;
-- successful delivery also provides the validated selection and context key.
function M._filter_async(cb, opts)
  local function deliver(res, selection)
    local dir, info, changed, stale, resolved, context = finish(res, selection)
    return cb(dir, info, changed, stale, nil, resolved, context, nil, res.reason)
  end
  local function attempt(retries, selection)
    local res, job, prepared = prepare(opts, selection)
    -- Keep same-context startup/reload consumers independent. Superseded
    -- builds must not occupy the worker slot until the timeout.
    if next(live_workers) then
      M.cancel_workers(false, job and job.context or M.context_key(prepared))
    end
    if res then return deliver(res, prepared) end
    run_in_background(job, function(r)
      if r.obsolete then
        return cb(
          nil,
          r.cancelled and "preparation cancelled" or "project, scope or database selection changed",
          false,
          true,
          true,
          nil,
          nil,
          r.cancelled
        )
      end
      local current, resolved = M.context_key()
      if job.context ~= current then
        -- The old operation must neither publish status for the new context
        -- nor hand a stale output to a restart caller.
        return cb(nil, "project, scope or database selection changed", false, true, true)
      end
      if r.stale_output then
        -- Another publisher can install the same content-addressed object
        -- before delivery. Recheck the metadata or verify it in a new worker.
        if retries > 0 then return attempt(retries - 1, resolved) end
        return deliver({ info = "filtered database kept changing before delivery" }, resolved)
      end
      if r.stale_source or not Cdb.same_stamp(job.meta.source, Cdb.stamp(job.cc)) then
        if retries > 0 then return attempt(retries - 1, resolved) end
        return deliver({ info = "compile_commands.json kept changing while filtering" }, resolved)
      end
      if r.dir then r.source_stamp = job.meta.source end
      deliver(r, resolved)
    end, opts)
  end
  attempt(1, opts and opts.selection)
end

return M
