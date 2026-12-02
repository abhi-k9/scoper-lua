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
-- ---------------------------------------------------------------------------
-- Compute the cache directory for the filtered output. Per-project (cwd
-- hash), scope name, and scope contents. Two Neovim instances may retain
-- different includes/excludes under the same name; their clangd clients
-- must never watch a shared file that either instance can overwrite.
-- ---------------------------------------------------------------------------
local function cache_dir(fingerprint)
  -- Same identity as store.lua's state path: util.cwd_hash of Path.key(root)
  -- (case-insensitive on Windows), so the state file and this cache
  -- always agree on which project they belong to.
  local hash = Util.cwd_hash(Path.key(State.root()))
  -- Preserve readable cache paths for ordinary names. Legacy logical names
  -- such as CON or frontend. must remain loadable, but Windows rejects those
  -- components (including device names with extensions); long names also
  -- exceed the component limit on Unix. Encode only those cache components.
  local name = State.active_name()
  local scope = name:gsub("[^%w_%-%.]", "_")
  local stem = (scope:match("^[^%.]+") or ""):upper()
  if
    #scope > 255
    or scope:sub(-1) == "."
    or stem == "CON"
    or stem == "PRN"
    or stem == "AUX"
    or stem == "NUL"
    or stem:match("^COM[1-9]$")
    or stem:match("^LPT[1-9]$")
  then
    scope = "scope-" .. vim.fn.sha256(name):sub(1, 32)
  end
  return Path.normalize(
    vim.fn.stdpath("cache") .. "/scoper/" .. hash .. "/" .. scope .. "/" .. fingerprint:sub(1, 32)
  )
end

local function read_json(path)
  local ok, v = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
  end)
  return ok and type(v) == "table" and v or nil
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
      -- The synchronous reader has released the decoded command tables.
      -- Do a proportional, capped GC step here before returning to editor callbacks.
      if job.meta.source and collectgarbage("isrunning") then
        collectgarbage("step", math.min(4096, math.ceil(job.meta.source.size / 1024)))
      end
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

-- The cheap half of the filter: the state checks and the freshness cache.
-- Returns a finished result ({ dir, info, changed, stale }, as returned
-- by cdb.run) or nil plus the job for cdb.run.
function prepare(opts, selection)
  local mode = M.mode()
  if mode == "disabled" or mode == "native" then
    return { info = mode, reason = mode }, nil, { candidates = {}, reason = mode }
  end
  selection = selection or M.resolve()
  local cc = selection.path
  local scope = vim.deepcopy(State.active_scope())
  local scoped = mode == "filtered"
    and State.is_enabled()
    and scope
    and (#scope.include > 0 or #scope.exclude > 0)
  -- clangd accepts a directory, not an arbitrary filename. Publish a full,
  -- immutable copy when the selected source has a different basename.
  local renamed = cc and vim.fs.basename(cc) ~= "compile_commands.json"
  local copy = renamed and not scoped
  if mode == "selected" and not copy then
    return { info = selection.reason, reason = cc and "selected" or "unavailable", source = cc },
      nil,
      selection
  end
  if not copy and not State.is_enabled() then
    return { info = "disabled", reason = "scope_disabled" }, nil, selection
  end
  if not copy and (not scope or (#scope.include == 0 and #scope.exclude == 0)) then
    return { info = "active scope is empty", reason = "empty_scope" }, nil, selection
  end
  if not cc then return { info = selection.reason, reason = "unavailable" }, nil, selection end
  scope = scope or { include = {}, exclude = {} }

  -- -------------------------------------------------------------------
  -- Freshness cache. setup() applies the clangd cmd at startup, so
  -- without a cache repeated preparation would readfile + decode + filter +
  -- rewrite the compile database even when nothing changed.
  --
  -- Identity includes the project, source path, integration mode and scope
  -- contents. Source generation is checked by timestamps, inode and size;
  -- include/exclude lists are fingerprinted because scope edits retain names.
  -- A tiny meta file next to the output records those inputs and a
  -- sha256 of the output; matching input/output generation stamps allow a
  -- stat-only warm hit. Any ordinary source rewrite, scope edit
  -- (fingerprint), scope switch (different dir), or deleted cache
  -- (missing output) invalidates naturally. Kept/total counts are stored
  -- too so the skip path can report the same message as a real run.
  -- -------------------------------------------------------------------
  local brackets = Path.capture_brackets(scope.include)
  local fingerprint = vim.fn.sha256(vim.json.encode({
    -- Literal bracket ancestors in absolute glob includes changed in version 8.
    8,
    Path.key(State.root()),
    cc,
    mode,
    scope.include,
    scope.exclude,
    brackets or false,
    -- Renamed sources can require either operation in the same integration mode.
    renamed and (copy and "copy" or "filter") or nil,
  }, { sort_keys = true }))
  local out_dir = cache_dir(fingerprint)
  local meta_path = out_dir .. "/.scoper-meta.json"
  local source = Cdb.stamp(cc)
  local meta = read_json(meta_path)
  local digest = meta and meta.digest
  local valid_meta = type(digest) == "string"
    and #digest == 64
    and digest:match("^[0-9a-f]+$")
    and type(meta.kept) == "number"
    and meta.kept >= 0
    and meta.kept % 1 == 0
    and type(meta.total) == "number"
    and meta.total >= meta.kept
    and meta.total % 1 == 0
    and meta.fingerprint == fingerprint
  local result_dir = valid_meta and out_dir .. "/objects/" .. digest or nil
  local out_path = result_dir and result_dir .. "/compile_commands.json" or nil
  -- Ordinary same-size rewrites also change mtime/ctime or inode identity.
  -- Keep warm hits stat-only; the publisher hashes each object when reusing it.
  local have_intact_out = out_path and Cdb.same_stamp(meta.out_stamp, Cdb.stamp(out_path))
  if have_intact_out and meta.src == cc and Cdb.same_stamp(meta.source, source) then
    return {
      dir = result_dir,
      info = ("%d/%d entries kept → %s (cached)"):format(
        meta.kept or 0,
        meta.total or 0,
        out_path
      ),
      changed = false,
      reason = copy and "selected" or "cached",
      source = cc,
      kept = meta.kept,
      total = meta.total,
    },
      nil,
      selection
  end
  if opts and opts.stale_ok then
    if not have_intact_out then
      return { info = "filter pending", stale = true, reason = "pending", source = cc },
        nil,
        selection
    end
    return {
      dir = result_dir,
      info = ("previous filter result → %s (refresh pending)"):format(out_path),
      changed = false,
      stale = true,
      reason = "stale",
      source = cc,
      kept = meta.kept,
      total = meta.total,
    },
      nil,
      selection
  end

  return nil,
    {
      cc = cc,
      kind = copy and "copy" or "filter",
      context = M.context_key(selection, brackets),
      brackets = brackets,
      root = State.root(),
      scope = { include = scope.include, exclude = scope.exclude },
      out_dir = out_dir,
      -- The inputs that produced the output (see the cache block above).
      meta = {
        src = cc,
        source = source,
        fingerprint = fingerprint,
      },
      old_digest = have_intact_out and meta.digest or nil,
    },
    selection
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
  return { vim.v.progpath, "--clean", "--headless", "-l", worker_script, job_path, result_path }
end

M._worker_timeout = 120000

local job_seq, warned_fallback = 0, false

-- Calls cb(result) on the main loop, exactly once.
local function run_in_background(job, cb, opts)
  job_seq = job_seq + 1
  local base = ("%s/.scoper-job-%d-%d"):format(job.out_dir, vim.fn.getpid(), job_seq)
  local job_path, result_path = base .. ".json", base .. ".result.json"
  local started = vim.uv.hrtime()
  local function cleanup(outcome)
    os.remove(job_path)
    os.remove(result_path)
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
  local wrote, write_result = pcall(vim.fn.writefile, { vim.json.encode(job) }, job_path)
  if not wrote or write_result ~= 0 then return run_here("can't write " .. job_path) end
  local timeout = runtime._worker_timeout
  local ok, err = pcall(function()
    local cmd = runtime._worker_cmd(job_path, result_path)
    vim.system(cmd, { text = true, timeout = timeout }, function(proc)
      vim.schedule(function()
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
