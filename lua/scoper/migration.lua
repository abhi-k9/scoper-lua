-- The legacy project lock also serializes activation, rollback and writers
-- using a previously opened session. The original document remains in place.
local Host = require("scoper.host")
local Path = require("scoper.path")
local Util = require("scoper.util")
local StateJson = require("scoper.state_json")
local Scope = require("scoper.scope")
local M = {}

local function regular(path)
  local st, err, code = Host.uv.fs_lstat(path)
  if not st and (code == "ENOENT" or code == "ENOTDIR") then return nil end
  assert(st and st.type == "file", err or ("expected a regular file: " .. path))
  return Host.read_bytes(path)
end
local function marker(store)
  return store.path() .. ".migration.json"
end
local function read_marker(store)
  local data = regular(marker(store))
  if not data and store.previous_path then
    -- Importing the old short-name file after a migration would silently
    -- revive the pre-migration copy. Require reconciliation of that store.
    local prior = regular(store.previous_path .. ".migration.json")
    assert(
      not prior or Host.json.decode(prior).active == false,
      "previous short-name store has a migration; reconcile before saving: " .. store.previous_path
    )
  end
  if not data then return nil end
  assert(not data:find("\0", 1, true), "invalid state migration marker")
  local value = Host.json.decode(data)
  if value.version == 1 and value.active == false and type(value.generation) == "string" then
    return nil, data
  end
  assert(
    value.version == 1
      and type(value.target) == "string"
      and not value.target:find("%z")
      and Path.is_absolute(value.target)
      and type(value.source_digest) == "string"
      and type(value.target_digest) == "string",
    "invalid state migration marker"
  )
  return value, data
end
local function validate(bytes)
  assert(
    type(bytes) == "string" and not bytes:find("\0", 1, true),
    "missing or invalid source state"
  )
  local doc = StateJson.decode((bytes:gsub("^\239\187\191", "")))
  assert(
    type(doc) == "table" and not StateJson.is_number(doc) and not Host.is_list(doc),
    "invalid state object"
  )
  assert(doc.schema_version == nil or doc.schema_version == 1, "unsupported state schema")
  assert(type(doc.scopes) == "table" and next(doc.scopes), "invalid scopes")
  assert(type(doc.active) == "string" and doc.scopes[doc.active], "invalid active scope")
  assert(type(doc.enabled) == "boolean", "invalid enabled flag")
  assert(
    doc.database_path == nil
      or (type(doc.database_path) == "string" and not doc.database_path:find("%z")),
    "invalid database selection"
  )
  for name, scope in pairs(doc.scopes) do
    assert(
      Scope.valid_name(name) and type(scope) == "table" and not Host.is_list(scope),
      "invalid scope"
    )
    for _, key in ipairs({ "include", "exclude" }) do
      assert(Host.is_list(scope[key]), "invalid scope path list")
      for _, v in ipairs(scope[key]) do
        assert(type(v) == "string" and #v > 0 and not v:find("%z"), "invalid scope path")
      end
    end
  end
  doc.schema_version = 1
  return doc
end
local function locked(store, fn)
  assert(Util.ensure_directory(Host.dirname(store.path())))
  local lock, err = store.acquire()
  assert(lock, err)
  local ok, a, b, c = pcall(fn)
  store.release(lock)
  if not ok then error(a, 0) end
  return a, b, c
end
function M.open(Store, root, fresh, directory)
  local origin = Store.new(root, fresh, directory)
  local ok, target, stamp = pcall(function()
    local active, marker_bytes = read_marker(origin)
    if not active then return origin, marker_bytes end
    local current = Store.new(root, fresh, active.target, { validate_active = validate })
    assert(not read_marker(current), "migration target has its own active migration")
    return current, marker_bytes
  end)
  if not ok then return Store.new(root, fresh, directory, { unavailable = tostring(target) }) end
  target.activation = stamp or ""
  local save = target.save
  local function unchanged()
    local _, current = read_marker(origin)
    return current == stamp
  end
  target.save = function(state)
    if target == origin then return save(state, unchanged) end
    local lock_ok, saved, err, reason = pcall(locked, origin, function()
      if not unchanged() then
        return false, "state migration changed; reload before saving", "conflict"
      end
      -- The target can itself have been migrated after this session opened.
      -- Recheck under its writer lock before publishing to a superseded file.
      return save(state, function()
        return not read_marker(target)
      end)
    end)
    if not lock_ok then return false, tostring(saved), "busy" end
    return saved, err, reason
  end
  return target
end
-- Windows may have both an older, case-sensitive filename and a current
-- one. Migration and diagnosis must agree about which bytes are authoritative.
local function original(origin)
  local source = origin.path()
  local old = regular(source)
  if origin.legacy_path ~= source then
    local other = regular(origin.legacy_path)
    assert(not (old and other and old ~= other), "ambiguous legacy state")
    if not old and other then return other, origin.legacy_path end
  end
  return old, source
end

-- Advisory only. Never acquire locks, create directories or repair state here.
-- The real migration repeats all checks under both writer locks.
function M.diagnose(root, directory, dest)
  local Store = require("scoper.store")
  local origin = Store.new(root, function() end, directory)
  local report = { source = origin.path(), marker = marker(origin), active = false }
  local function finish(status, guidance, healthy)
    report.status, report.guidance, report.healthy = status, guidance, healthy == true
    return report
  end
  local stage = "invalid_marker"
  local function inspect()
    local activation = read_marker(origin)
    report.active = activation ~= nil
    local destination = activation and activation.target or dest or Host.portable_dir("state")
    local target = Store.new(root, function() end, destination)
    report.target = target.path()
    stage = "invalid_source"
    local source, path = original(origin)
    report.source, report.source_exists = path, source ~= nil
    local doc = source and validate(source)
    if activation and (not source or Host.sha256(source) ~= activation.source_digest) then
      return finish(
        "source_changed",
        "Keep both copies. Compare the original with its cutover backup and reconcile edits before rollback."
      )
    end
    if activation and dest and Path.key(dest) ~= Path.key(destination) then
      return finish(
        "different_target",
        "Inspect the active target before choosing another destination."
      )
    end
    if Path.key(origin.path()) == Path.key(target.path()) then
      if activation or dest then
        return finish(
          "same_store",
          "Choose a different target. Inspect any self-referencing migration marker before writing."
        )
      end
      report.target = nil
    else
      stage = "invalid_target_marker"
      if read_marker(target) then
        return finish(
          "chained",
          "Inspect the target as its own state directory. Reconcile or roll back the second migration first."
        )
      end
      stage = "invalid_target"
      local bytes = regular(target.path())
      report.target_exists = bytes ~= nil
      if activation and not bytes then
        return finish(
          "missing_target",
          "Restore the active file from a verified backup, then reload. Keep the original and marker together."
        )
      end
      local other = bytes and validate(bytes)
      if activation then
        report.rollback_safe = Host.sha256(bytes) == activation.target_digest
        if not report.rollback_safe then
          return finish(
            "active_edited",
            "Keep using the original state directory. Reconcile target edits before rollback.",
            true
          )
        end
        return finish(
          "active",
          "Use the original state directory. To undo the move, preview state migrate --from DIR --rollback --dry-run.",
          true
        )
      end
      if other and not doc then
        return finish(
          "target_only",
          "Check the project root and state directory before creating new scopes. Only the destination contains state."
        )
      end
      if other and StateJson.encode(doc) ~= StateJson.encode(other) then
        return finish(
          "divergent",
          "Back up both files and reconcile their scopes before migration. Preview with state migrate --dry-run."
        )
      end
      if other then
        return finish(
          "matching",
          "Both copies agree. Preview migration with state migrate --dry-run before activating the target.",
          true
        )
      end
    end
    if doc then return finish("local", "The original store is in use.", true) end
    return finish(
      "empty",
      "No saved state yet. Check the project root if you expected saved scopes.",
      true
    )
  end
  local ok, result = pcall(inspect)
  if ok then return result end
  report.detail = tostring(result)
  return finish(
    stage,
    "Preserve the files. Check permissions, JSON and schema at the reported location before reloading."
  )
end

function M.run(root, from, dest, dry_run, rollback)
  from = Path.normalize(from)
  if dest then dest = Path.normalize(dest) end
  local Store = require("scoper.store")
  local origin = Store.new(root, function() end, from)
  local active = read_marker(origin)
  if active and not dest then dest = active.target end
  dest = dest or Host.portable_dir("state")
  assert(
    Path.is_absolute(from) and Path.is_absolute(dest),
    "migration directories must be absolute"
  )
  local target = Store.new(root, function() end, dest)
  local function plan()
    local activation, prior = read_marker(origin)
    assert(
      not activation or Path.key(activation.target) == Path.key(dest),
      "a different target is active"
    )
    if not rollback then
      assert(not read_marker(target), "migration target has its own active migration")
    end
    local old, source = original(origin)
    local doc = validate(old)
    local converted = StateJson.encode(doc) .. "\n"
    local existing = regular(target.path())
    -- Canonical encoding ignores object key order and preserves the JSON type
    -- and digits of each large ID when checking for a conflicting target.
    local same = existing and StateJson.encode(validate(existing)) .. "\n" == converted
    local report = {
      source = source,
      target = target.path(),
      schema = 1,
      root = root,
      target_exists = existing ~= nil,
      dry_run = dry_run,
      action = rollback and "rollback" or "activate",
    }
    if activation then
      assert(
        existing and Host.sha256(old) == activation.source_digest,
        "migration source changed or target is missing"
      )
      if not rollback then
        report.action = "already_active"
        return report
      end
      assert(
        Host.sha256(existing) == activation.target_digest,
        "target changed after cutover; reconcile before rollback"
      )
      if not dry_run then
        assert(Util.atomic_write(marker(origin), {
          Host.json.encode({
            version = 1,
            active = false,
            generation = Host.sha256(Host.json.encode(activation)),
          }),
        }))
      end
      return report
    end
    assert(not rollback, "project has no active migration")
    assert(existing == nil or same, "target contains divergent state")
    if not dry_run then
      if not existing then assert(Util.atomic_write(target.path(), { converted:sub(1, -2) })) end
      local verified = assert(regular(target.path()))
      assert(
        StateJson.encode(validate(verified)) .. "\n" == converted,
        "migration verification failed"
      )
      assert(Util.atomic_write(marker(origin), {
        Host.json.encode({
          version = 1,
          target = dest,
          generation = Host.sha256(prior or "initial"),
          source_digest = Host.sha256(old),
          target_digest = Host.sha256(verified),
        }),
      }))
    end
    return report
  end
  assert(Path.key(origin.path()) ~= Path.key(target.path()), "source and target are identical")
  if dry_run then return plan() end
  return locked(origin, function()
    return locked(target, plan)
  end)
end
return M
