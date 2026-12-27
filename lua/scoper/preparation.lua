local Host = require("scoper.host")
local Path = require("scoper.path")
local Util = require("scoper.util")
local Cdb = require("scoper.cdb")
local M = {}
-- ---------------------------------------------------------------------------
-- Compute the cache directory for the filtered output. Per-project (cwd
-- hash), scope name, and scope contents. Two Neovim instances may retain
-- different includes/excludes under the same name; their clangd clients
-- must never watch a shared file that either instance can overwrite.
-- ---------------------------------------------------------------------------
local function project_dir(key, cache)
  return Path.normalize(cache .. "/" .. Util.cwd_hash(key))
end

local function index_path(project, cc)
  return project .. "/.rows-" .. Host.sha256(cc):sub(1, 32)
end

function M.index_path(root, cache, cc)
  return index_path(project_dir(Path.project_key(root), cache), cc)
end

local function cache_dir(state, cache, fingerprint, key)
  -- Same identity as store.lua's state path: util.cwd_hash of Path.project_key(root)
  -- (case-insensitive on Windows), so the state file and this cache
  -- always agree on which project they belong to.
  -- Preserve readable cache paths for ordinary names. Legacy logical names
  -- such as CON or frontend. must remain loadable, but Windows rejects those
  -- components (including device names with extensions); long names also
  -- exceed the component limit on Unix. Encode only those cache components.
  local name = state.active_name()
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
    scope = "scope-" .. Host.sha256(name):sub(1, 32)
  end
  local project = project_dir(key, cache)
  return project .. "/" .. scope .. "/" .. fingerprint:sub(1, 32), project
end

function M.read_json(path)
  local ok, v = pcall(function()
    return Host.json.decode(Host.read_bytes(path))
  end)
  return ok and type(v) == "table" and v or nil
end

-- The cheap half of the filter: the state checks and the freshness cache.
-- Returns a finished result ({ dir, info, changed, stale }, as returned
-- by cdb.run) or nil plus the job for cdb.run.
function M.plan(state, cache, mode, selection, context_key, opts)
  if mode == "disabled" or mode == "native" then
    return { info = mode, reason = mode }, nil, { candidates = {}, reason = mode }
  end
  local cc = selection.path
  local scope = state.active_scope()
  local scoped = mode == "filtered"
    and state.is_enabled()
    and scope
    and (#scope.include > 0 or #scope.exclude > 0)
  -- clangd accepts a directory, not an arbitrary filename. Publish a full,
  -- immutable copy when the selected source has a different basename.
  local renamed = cc and cc:match("[^/]+$") ~= "compile_commands.json"
  local copy = renamed and not scoped
  if mode == "selected" and not copy then
    return { info = selection.reason, reason = cc and "selected" or "unavailable", source = cc },
      nil,
      selection
  end
  if not copy and not state.is_enabled() then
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
  local key = Path.project_key(state.root())
  local fingerprint = Host.sha256(Host.json.encode({
    -- Version 10 validates both command forms and rejects NUL in paths.
    10,
    key,
    cc,
    mode,
    scope.include,
    scope.exclude,
    brackets or false,
    -- Renamed sources can require either operation in the same integration mode.
    renamed and (copy and "copy" or "filter") or nil,
  }, { sort_keys = true }))
  local out_dir, project_cache = cache_dir(state, cache, fingerprint, key)
  local meta_path = out_dir .. "/.scoper-meta.json"
  local source = Cdb.stamp(cc)
  local meta = M.read_json(meta_path)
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
      out_stamp = meta.out_stamp,
      source_stamp = source,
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
      context = context_key(selection, brackets),
      brackets = brackets,
      root = state.root(),
      -- Only a cold job outlives this plan. Keep an independent copy of
      -- the two lists consumed by the worker, without unrelated extensions.
      scope = Host.copy({ include = scope.include, exclude = scope.exclude }),
      out_dir = out_dir,
      -- Different scopes share only validated source locations, never outputs.
      index_path = index_path(project_cache, cc),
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

return M
