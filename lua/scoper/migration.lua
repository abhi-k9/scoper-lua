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
    local old = regular(origin.path())
    local source = origin.path()
    if origin.legacy_path ~= source then
      local other = regular(origin.legacy_path)
      assert(not (old and other and old ~= other), "ambiguous legacy state")
      if not old then
        old, source = other, origin.legacy_path
      end
    end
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
