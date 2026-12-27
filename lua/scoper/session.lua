-- lua/scoper/session.lua
--
-- All mutable state for Scoper. Two layers:
--
--   1. In-memory state (M.state)  – the source of truth at runtime
--   2. JSON on disk               – persisted per-project (keyed by cwd hash)
--
-- The default store uses stdpath("data")/scoper/<project-hash>.json.
-- Store.open also honors an explicit directory and project migration markers.
--
-- Data shape:
-- {
--   schema_version = 1,
--   active  = "frontend",            -- name of currently active scope
--   enabled = true,                   -- whether scope filtering is on
--   database_path = "/build/compile_commands.json", -- optional project-wide selection
--   scopes  = {
--     frontend = {
--       include = { "src/frontend", "shared/" },        -- allow-list
--       exclude = { "**/node_modules/**", "**/dist/**" } -- deny-list (globs)
--     },
--     ...
--   }
-- }
--
-- Includes are stored as cwd-relative paths when possible. Excludes are
-- glob patterns, kept verbatim.

local Host = require("scoper.host")
local Path = require("scoper.path")
local Scope = require("scoper.scope")
local Store = require("scoper.store")

-- Resolve a prospective configuration before installing it. In particular a
-- user resolver can inspect the currently loaded snapshot even on first setup.
local function resolve_root(resolver, cwd)
  cwd = Path.normalize(cwd)
  local chosen = resolver
  if type(resolver) == "function" then chosen = resolver(cwd) end
  if chosen == nil or chosen == false or chosen == "" then return cwd end
  assert(type(chosen) == "string", "Scoper project.root must resolve to a path string")
  return Path.selection(chosen, cwd)
end

local function new(options)
  local M = {}

  -- ---------------------------------------------------------------------------
  -- Defaults
  -- ---------------------------------------------------------------------------

  -- Excludes every new scope starts with, including the "default" scope of a
  -- project that has no state file yet. setup() sets it from
  -- `default_excludes`.
  M.default_excludes = {}
  M.project_defaults = {}

  local function fresh_scope()
    return { include = {}, exclude = Host.copy(M.default_excludes) }
  end

  local function fresh_state()
    local seed = M.project_defaults
    local scopes = {}
    for name, scope in pairs(seed.scopes or { default = {} }) do
      scopes[name] = {
        include = Host.copy(scope.include or {}),
        exclude = Host.copy(scope.exclude or M.default_excludes),
      }
    end
    return {
      schema_version = Store.SCHEMA_VERSION,
      active = seed.active or Scope.fallback_name(scopes),
      enabled = seed.enabled == true,
      scopes = scopes,
    }
  end

  M.state = fresh_state()

  -- Project/application state. Disk ownership belongs to store.lua and matching
  -- belongs to scope.lua. Legacy state/accessors remain for existing callers;
  -- new consumers use snapshot() and supported mutators.
  local root, root_resolver, store
  local revision = 0
  local result = { applied = false, persisted = true, reason = "initial" }
  local dirty = false
  -- Only unsaved sessions are retained. This is recovery within this editor,
  -- not a second concurrently active project or an automatic disk-state merge.
  local unsaved = {}

  function M.resolve_root(cwd)
    return resolve_root(root_resolver, cwd or Path.cwd())
  end

  function M.configure_project(resolver)
    assert(
      resolver == nil or type(resolver) == "string" or type(resolver) == "function",
      "Scoper project.root must be a path or function"
    )
    root_resolver = resolver
  end

  function M.root()
    return root or M.resolve_root()
  end

  -- Use the key captured when the store opened, even if an alias has
  -- since changed. Observation and explicit reload resolve it again.
  function M.project_key()
    return store and store.key or Path.project_key(M.root())
  end

  local function ensure_store()
    if not store then
      root = M.resolve_root()
      store = Store.open(root, fresh_state, options)
    end
    return store
  end

  local function present()
    for _, message in ipairs(ensure_store().messages()) do
      options.notify(message.message, message.level)
    end
  end

  function M.last_result()
    return Host.copy(result)
  end

  local function unapplied(reason, err)
    result = { applied = false, persisted = not dirty, reason = reason, error = err }
    return M.last_result()
  end

  local refresh_fields = { "scope", "enabled", "database" }

  local function fire_change(reason, fields, refreshed, persistence)
    local outcome = Host.copy(persistence or result)
    revision = revision + 1
    options.changed({
      root = M.root(),
      scope = M.state.active,
      revision = revision,
      reason = reason or "scope",
      changed = Host.copy(refreshed and refresh_fields or fields or { "scope" }),
      database = M.database(),
      persistence = Host.copy(outcome),
    })
    return outcome
  end

  local function refuse_after_sync(refreshed, reason, err)
    local persistence = result
    local outcome = unapplied(reason, err)
    if refreshed then fire_change("refresh", refresh_fields, nil, persistence) end
    return outcome
  end

  local function read_state(source)
    local state = ensure_store().load(source, options.read_only)
    present()
    return state
  end

  local function load_store(next_root, next_store, quiet)
    local same_store = store and store.path() == next_store.path()
    root, store = next_root, next_store
    local loaded = read_state()
    if not loaded and same_store then
      -- Even a forced reload needs a usable replacement. Retain edits and
      -- the new store's save block until the on-disk error is resolved.
      result =
        { applied = false, persisted = false, reason = store.reason(), error = store.error() }
      return M.last_result()
    end
    unsaved[store.path()] = nil
    M.state = loaded or fresh_state()
    dirty = false
    result = {
      applied = true,
      persisted = loaded ~= nil,
      reason = loaded and "loaded" or store.reason(),
      error = store.error(),
    }
    if not quiet then return fire_change("load", { "project", "scope", "database" }) end
    revision = revision + 1
    return M.last_result()
  end

  function M.load(opts)
    opts = opts or {}
    local next_root = opts.root and Path.selection(opts.root, Path.cwd()) or M.resolve_root()
    return load_store(next_root, Store.open(next_root, fresh_state, options), opts.quiet)
  end

  function M.reload(opts)
    opts = Host.copy(opts or {})
    if dirty and not opts.force then
      return unapplied(
        "unsaved",
        "local scope changes are not saved; use force=true to discard them"
      )
    end
    opts.root = M.root()
    return M.load(opts)
  end

  function M.has_unsaved(project)
    local path = Store.open(project, fresh_state, options).path()
    return (store and store.path() == path and dirty) or unsaved[path] ~= nil
  end

  function M.initialize(next_root)
    next_root = next_root and Path.selection(next_root, Path.cwd()) or M.resolve_root()
    local next_store = Store.open(next_root, fresh_state, options)
    if
      store
      and store.path() == next_store.path()
      and (dirty or store.activation == next_store.activation)
    then
      return M.last_result()
    end
    if store and dirty then
      unsaved[store.path()] = { state = M.state, store = store, result = result }
    end
    local previous = unsaved[next_store.path()]
    if not previous then return load_store(next_root, next_store) end
    unsaved[next_store.path()] = nil
    root, store = next_root, previous.store
    M.state, result, dirty = previous.state, previous.result, true
    return fire_change("restore_unsaved", { "project", "scope", "database" })
  end

  function M.follow_cwd()
    return M.initialize()
  end

  function M.save()
    local ok, err, reason = ensure_store().save(M.state)
    result = { applied = true, persisted = ok, reason = reason, error = err }
    dirty = not ok
    present()
    return ok, M.last_result()
  end

  -- ---------------------------------------------------------------------------
  -- Accessors
  -- ---------------------------------------------------------------------------
  function M.active_name()
    return M.state.active
  end

  function M.active_scope()
    return M.state.scopes[M.state.active]
  end

  -- Legacy mutable scope accessor (or nil). New consumers use copied snapshots
  -- and supported mutators so revisions and persistence cannot be bypassed.
  function M.scope(name)
    return M.state.scopes[name]
  end

  function M.scope_names()
    local names = Host.keys(M.state.scopes)
    table.sort(names)
    return names
  end

  function M.is_enabled()
    return M.state.enabled == true
  end

  -- ---------------------------------------------------------------------------
  -- Mutators. All of them save and fire ScoperChanged on success.
  -- ---------------------------------------------------------------------------

  -- Re-read the state file if another instance changed its contents.
  -- No event: the mutation that follows fires ScoperChanged itself.
  local function sync()
    ensure_store()
    -- A failed publication must not let a later refresh replace local edits.
    -- A successful retry or an explicit forced reload resolves this state.
    if dirty or options.fixed_snapshot then return end
    if store.error() then return end
    local source = store.source()
    if source.error then
      read_state(source) -- report the unsafe read without replacing local edits
      result =
        { applied = false, persisted = false, reason = store.reason(), error = store.error() }
    elseif source.version ~= store.version() then
      local refreshed = read_state(source)
      if refreshed then
        M.state = refreshed
        result = { applied = true, persisted = true, reason = "refreshed" }
        return true
      else
        result =
          { applied = false, persisted = false, reason = store.reason(), error = store.error() }
      end
    end
  end

  -- Explicit project-file import: replace matching named definitions, retaining
  -- unmentioned scopes and the independently selected local database.
  function M.apply_project_defaults()
    if dirty then
      return unapplied("unsaved", "save or recover unsaved scope changes before importing")
    end
    local refreshed = sync()
    if store.error() then return unapplied("storage_error", store.error()) end
    local seed, normalized = M.project_defaults, fresh_state()
    if seed.scopes then
      for name in pairs(seed.scopes) do
        M.state.scopes[name] = normalized.scopes[name]
      end
    end
    if seed.active then M.state.active = seed.active end
    if seed.enabled ~= nil then M.state.enabled = seed.enabled end
    M.save()
    return fire_change("project_config", { "scope" }, refreshed)
  end

  -- A picker can outlive a project/scope switch. Refresh before capturing or
  -- checking its target, including changes saved by another editor meanwhile.
  function M.context()
    -- A canceled picker has no subsequent mutator to announce a refresh.
    if sync() then fire_change("refresh", refresh_fields) end
    return {
      root = M.project_key(),
      scope = M.active_name(),
      revision = revision,
      database = M.database(),
    }
  end

  function M.database()
    return M.state.database_path
  end

  local function unchanged(equal)
    return equal
      and not dirty
      and store
      and not store.error()
      and store.version()
      and not store.version():match("^missing:")
  end

  function M.set_database(path)
    assert(path == nil or type(path) == "string", "database selection must be a path or nil")
    local refreshed = sync()
    local next_path = path and path ~= "" and Path.selection(path, M.root()) or nil
    if unchanged(next_path == M.database()) then
      return refuse_after_sync(refreshed, "unchanged")
    end
    M.state.database_path = next_path
    M.save()
    return fire_change("database", { "database" }, refreshed)
  end

  -- Compare incoming absolute buffer names and persisted relative includes
  -- in the same spelling. Expand environment variables only for user input.
  local function include_paths()
    local aliases, cwd = {}, M.root()
    local function absolute(path, input)
      local raw = Path.absolute(path, cwd, input and { expand_env = true } or nil)
      return Path.expand_short(raw, aliases), raw
    end
    return Path.expand_short(cwd, aliases), absolute
  end

  -- Add directory/path entries to the active scope's include list. Duplicates
  -- are silently skipped. Paths are stored as cwd-relative when possible;
  -- ~ and $VARS in them are expanded.
  --
  -- Returns the number added, missing literal paths (files or directories), and
  -- the structured publication result. Missing paths remain selected because a
  -- generated file/directory may appear later; globs are not existence-checked.
  function M.add_paths(paths)
    local refreshed = sync()
    if type(paths) == "string" then paths = { paths } end
    local scope = M.active_scope()
    if not scope then return 0, {}, refuse_after_sync(refreshed, "missing_scope") end

    local cwd, absolute = include_paths()
    local seen = {}
    for _, existing in ipairs(scope.include) do
      seen[Path.fold(absolute(existing))] = true
    end
    local added, missing = 0, {}
    for _, p in ipairs(paths) do
      local abs, raw = absolute(p, true)
      local key = Path.fold(abs)
      if not seen[key] then
        local stored = Path.relative(abs, cwd)
        -- Only absolute expressions resolve existing bracket components as
        -- literals. Relativizing one would silently turn it into a class.
        if
          Path.is_absolute(stored)
          or (stored:find("[", 1, true) and Path.is_absolute(Path.normalize(p)))
        then
          stored = raw
        end
        seen[key] = true
        table.insert(scope.include, stored)
        added = added + 1
        if not Path.is_glob(p) and not Host.uv.fs_stat(raw) then table.insert(missing, stored) end
      end
    end

    if added > 0 then
      M.save()
      return added, missing, fire_change(nil, nil, refreshed)
    end
    return added, missing, refuse_after_sync(refreshed, "unchanged")
  end

  -- Remove paths from the active scope's include list. Matches both stored
  -- form and normalized absolute form.
  function M.remove_paths(paths)
    local refreshed = sync()
    if type(paths) == "string" then paths = { paths } end
    local scope = M.active_scope()
    if not scope then return 0, refuse_after_sync(refreshed, "missing_scope") end

    local _, absolute = include_paths()
    local targets = {}
    for _, p in ipairs(paths) do
      targets[Path.fold(absolute(p, true))] = true
    end

    local removed = 0
    local kept = {}
    for _, stored in ipairs(scope.include) do
      if targets[Path.fold(absolute(stored))] then
        removed = removed + 1
      else
        table.insert(kept, stored)
      end
    end
    scope.include = kept

    if removed > 0 then
      M.save()
      return removed, fire_change(nil, nil, refreshed)
    end
    return removed, refuse_after_sync(refreshed, "unchanged")
  end

  -- Add exclude pattern(s) — glob strings. Returns the number added and the
  -- list of rejected patterns the shared matcher cannot parse, followed by the
  -- structured publication result. Backend-specific acceptance is not enough.
  function M.add_excludes(patterns)
    local refreshed = sync()
    if type(patterns) == "string" then patterns = { patterns } end
    local scope = M.active_scope()
    if not scope then return 0, {}, refuse_after_sync(refreshed, "missing_scope") end
    local seen = {}
    for _, existing in ipairs(scope.exclude) do
      seen[existing] = true
    end
    local added, invalid = 0, {}
    for _, p in ipairs(patterns) do
      -- Reject nil, empty, and whitespace-only patterns. The whitespace
      -- case slips through `p ~= ""` and would corrupt the exclude list if a
      -- user typed `:ScoperExclude   ` (just spaces).
      if type(p) == "string" and p:match("%S") and not seen[p] then
        if Path.valid_glob(p) then
          seen[p] = true
          table.insert(scope.exclude, p)
          added = added + 1
        else
          table.insert(invalid, p)
        end
      end
    end
    if added > 0 then
      M.save()
      return added, invalid, fire_change(nil, nil, refreshed)
    end
    return added, invalid, refuse_after_sync(refreshed, #invalid > 0 and "invalid" or "unchanged")
  end

  function M.remove_excludes(patterns)
    local refreshed = sync()
    if type(patterns) == "string" then patterns = { patterns } end
    local scope = M.active_scope()
    if not scope then return 0, refuse_after_sync(refreshed, "missing_scope") end
    local set = {}
    for _, p in ipairs(patterns) do
      set[p] = true
    end
    local removed = 0
    local kept = {}
    for _, p in ipairs(scope.exclude) do
      if set[p] then
        removed = removed + 1
      else
        table.insert(kept, p)
      end
    end
    scope.exclude = kept
    if removed > 0 then
      M.save()
      return removed, fire_change(nil, nil, refreshed)
    end
    return removed, refuse_after_sync(refreshed, "unchanged")
  end

  -- Empty the active scope's includes (keeps excludes).
  function M.clear_active()
    local refreshed = sync()
    local scope = M.active_scope()
    if not scope then return refuse_after_sync(refreshed, "missing_scope") end
    if unchanged(#scope.include == 0) then return refuse_after_sync(refreshed, "unchanged") end
    scope.include = {}
    M.save()
    return fire_change(nil, nil, refreshed)
  end

  -- Create a new scope (seeded with default_excludes) and switch to it.
  -- Returns false if the name is taken or unusable.
  --
  -- Keep names simple to type and complete in commands: word characters plus
  -- '.', '-', '_', excluding traversal components. pipeline.cache_dir separately
  -- encodes Windows device names, trailing dots, and overlong components so
  -- existing logical names remain readable on every platform.
  function M.new_scope(name)
    local refreshed = sync()
    if not name or name == "" then
      local err = "name required"
      return false, err, refuse_after_sync(refreshed, "invalid", err)
    end
    if not Scope.valid_name(name) then
      local err = "invalid name (use letters, digits, '.', '-', '_')"
      return false, err, refuse_after_sync(refreshed, "invalid", err)
    end
    if M.state.scopes[name] then
      local err = "scope already exists"
      return false, err, refuse_after_sync(refreshed, "exists", err)
    end
    M.state.scopes[name] = fresh_scope()
    M.state.active = name
    M.save()
    return true, nil, fire_change(nil, nil, refreshed)
  end

  function M.delete_scope(name)
    local refreshed = sync()
    if not M.state.scopes[name] then
      local err = "no such scope"
      return false, err, refuse_after_sync(refreshed, "missing_scope", err)
    end
    if Host.count(M.state.scopes) == 1 then
      local err = "cannot delete the last scope"
      return false, err, refuse_after_sync(refreshed, "last_scope", err)
    end
    M.state.scopes[name] = nil
    if M.state.active == name then M.state.active = Scope.fallback_name(M.state.scopes) end
    M.save()
    return true, nil, fire_change(nil, nil, refreshed)
  end

  function M.set_active(name)
    local refreshed = sync()
    if not M.state.scopes[name] then
      local err = "no such scope"
      return false, err, refuse_after_sync(refreshed, "missing_scope", err)
    end
    if unchanged(M.active_name() == name) then
      return true, nil, refuse_after_sync(refreshed, "unchanged")
    end
    M.state.active = name
    M.save()
    return true, nil, fire_change(nil, nil, refreshed)
  end

  local function set_enabled(on, refreshed)
    if unchanged(M.state.enabled == (on == true)) then
      return refuse_after_sync(refreshed, "unchanged")
    end
    M.state.enabled = on == true
    M.save()
    return fire_change("enabled", { "enabled" }, refreshed)
  end

  function M.set_enabled(on)
    return set_enabled(on, sync())
  end

  function M.toggle()
    -- Read another instance's saved value before computing its inverse.
    local refreshed = sync()
    return set_enabled(not M.is_enabled(), refreshed)
  end

  -- ---------------------------------------------------------------------------
  -- Stateless matching remains available under the old name for compatibility.
  M.build_matcher = Scope.compile

  function M.matcher(cwd)
    local definition = M.active_scope()
    if not M.is_enabled() or not definition then
      return function()
        return true
      end
    end
    return Scope.compile(definition, cwd or M.root())
  end

  function M.is_in_scope(path, cwd)
    return M.matcher(cwd)(path)
  end

  function M.query()
    return Scope.query(M.active_scope(), M.root(), M.is_enabled())
  end

  function M.snapshot()
    return {
      root = M.root(),
      scope = M.active_name(),
      revision = revision,
      enabled = M.is_enabled(),
      definition = Host.copy(M.active_scope()),
      database = M.database(),
      result = M.last_result(),
      unsaved = dirty,
    }
  end

  -- Directory-only legacy accessor. New search adapters use query().roots.
  function M.active_dirs()
    local out = {}
    for _, entry in ipairs((M.active_scope() or {}).include or {}) do
      local absolute = Path.absolute(entry, M.root())
      if Path.is_dir(absolute) then out[#out + 1] = absolute end
    end
    return out
  end

  function M.store()
    return ensure_store()
  end

  return M
end

return { new = new, resolve_root = resolve_root }
