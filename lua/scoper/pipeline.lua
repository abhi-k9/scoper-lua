-- Database selection, filtering, immutable cache and background delivery.
-- This module consumes captured scope data; clangd configuration belongs to lsp.lua.
local State = require("scoper.state")
local Path = require("scoper.path")
local Util = require("scoper.util")
local Cdb = require("scoper.cdb")
local M = {}
local runtime = M
function M.bind(owner)
  runtime = owner or M
end
local Database = require("scoper.database")
local function config()
  return require("scoper").config or {}
end
function M.mode()
  return (config().lsp or {}).mode or "filtered"
end
function M.resolve(context)
  local opts = vim.deepcopy(config().compilation_database or {})
  local selected = State.database and State.database()
  if selected then
    opts.path, opts.resolver = selected, nil
  end
  context = context
    or (State.snapshot and State.snapshot())
    or { root = State.root(), scope = State.active_name() }
  local ok, result =
    pcall(Database.resolve, State.root(), opts, context, (config().lsp or {}).mode == nil)
  local selection = ok and result
    or { candidates = {}, reason = "database resolution failed: " .. tostring(result) }
  return vim.deepcopy(selection)
end
-- Reuse a resolution only within the same operation. Independent callers still
-- resolve afresh, including arbitrary resolver callbacks and external changes.
function M.context_key(selection, brackets)
  local snap = State.snapshot and State.snapshot()
    or { root = State.root(), scope = State.active_name(), definition = State.active_scope() }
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
local Preparation = require("scoper.preparation")
local read_json = Preparation.read_json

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
      -- The synchronous reader has released the decoded command tables.
      -- Do a proportional, capped GC step here before returning to editor callbacks.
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

-- For :DiagnosticDump-style reports: the last filter result, and how the
-- last background run ended.
M._last_result = nil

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
  runtime._last_filter = vim.deepcopy(M._last_result)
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
      worker = vim.deepcopy(runtime._last_worker),
    }
  end
  local last = M._last_result or {}
  local selection = M.resolve()
  if last.context_key ~= M.context_key(selection) then last = {} end
  return vim.tbl_extend("force", vim.deepcopy(last), {
    mode = mode,
    selection = selection,
    reason = last.reason or selection.reason,
    freshness = last.freshness or "unprepared",
    worker = vim.deepcopy(runtime._last_worker),
  })
end

-- ---------------------------------------------------------------------------
-- Background preparation normally runs cdb.run in a separate headless editor.
-- The job and result travel as JSON files next to the cache. Legacy reloads
-- may fall back to synchronous work after worker startup/failure, warning once.
-- opts.no_sync (used by the strict startup gate) reports failure instead.
-- A worker timeout reports no prepared output; lsp.lua chooses the fallback.
-- ---------------------------------------------------------------------------
local worker_script =
  Path.normalize(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/cdb_worker.lua")

-- A function so lsp_spec can make the process fail.
function M._worker_cmd(job_path, result_path)
  local executable = require("scoper.companion").resolve(config().executable)
  if executable then return { executable, "worker", job_path, result_path } end
  return { vim.v.progpath, "--clean", "--headless", "-l", worker_script, job_path, result_path }
end

M._worker_timeout = 120000

local live_workers = {}
local warned_fallback = false
function M.cancel_workers()
  for worker in pairs(live_workers) do
    worker.cancelled = true
    if worker.process then pcall(worker.process.kill, worker.process, 9) end
  end
end

-- Calls cb(result) on the main loop, exactly once.
local function run_in_background(job, cb, opts)
  local worker = {}
  local directory, job_path, result_path
  local started = vim.uv.hrtime()
  local function cleanup(outcome)
    live_workers[worker] = nil
    if directory then
      os.remove(job_path)
      os.remove(result_path)
      vim.uv.fs_rmdir(directory)
    end
    runtime._last_worker = { outcome = outcome, ms = math.floor((vim.uv.hrtime() - started) / 1e6) }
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
  local timeout = runtime._worker_timeout
  if opts and opts.no_sync then
    timeout = math.min(timeout, (config().lsp or {}).prepare_timeout_ms or 5000)
  end
  local ok, err = pcall(function()
    local cmd = runtime._worker_cmd(job_path, result_path)
    live_workers[worker] = true
    worker.process = vim.system(cmd, { text = true, timeout = timeout }, function(proc)
      vim.schedule(function()
        if worker.cancelled then
          cleanup("cancelled")
          return cb({ obsolete = true })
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
    return cb(dir, info, changed, stale, nil, resolved, context)
  end
  local function attempt(retries, selection)
    local res, job, prepared = prepare(opts, selection)
    if res then return deliver(res, prepared) end
    run_in_background(job, function(r)
      local current, resolved = M.context_key()
      if r.obsolete or job.context ~= current then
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
      deliver(r, resolved)
    end, opts)
  end
  attempt(1, opts and opts.selection)
end

return M
