-- Declarative project settings. Only explicitly allowed data reaches setup;
-- executable paths, compiler trust and Lua callbacks remain local settings.
local Host = require("scoper.host")
local Path = require("scoper.path")
local Scope = require("scoper.scope")
local M = {}
local LIMIT = 1024 * 1024

local function text(value)
  assert(
    type(value) == "string" and value ~= "" and not value:find("%z"),
    "expected nonempty string"
  )
end
local function list(value, validate)
  assert(type(value) == "table" and Host.is_list(value), "expected an array")
  assert(#value <= 4096, "too many list entries")
  for _, item in ipairs(value) do
    text(item)
    if validate then assert(validate(item), "invalid glob: " .. item) end
  end
end
local function enum(value, choices)
  assert(Host.contains(choices, value), "invalid value: " .. tostring(value))
end
local function boolean(value)
  assert(type(value) == "boolean", "expected boolean")
end

function M.validate(doc, json_shapes)
  -- Trusted Lua options use {} for an empty dictionary. Decoded JSON
  -- preserves the distinction between an empty object and an empty array.
  local function object(value, name, fields)
    assert(
      type(value) == "table" and (not json_shapes or not Host.is_list(value)),
      name .. " must be an object"
    )
    for key in pairs(value) do
      assert(fields[key], name .. ": unsupported field " .. tostring(key))
    end
  end
  object(
    doc,
    "project config",
    { version = true, settings = true, scopes = true, active = true, enabled = true }
  )
  assert(doc.version == 1, "unsupported project config version")
  local settings = doc.settings == nil and Host.object() or doc.settings
  object(
    settings,
    "settings",
    { default_excludes = true, picker = true, compilation_database = true, lsp = true }
  )
  if settings.default_excludes ~= nil then list(settings.default_excludes, Path.valid_glob) end
  if settings.picker ~= nil then enum(settings.picker, { "auto", "fzf", "telescope" }) end
  if settings.compilation_database ~= nil then
    local db = settings.compilation_database
    object(db, "compilation_database", { path = true, candidates = true })
    if db.path ~= nil and db.path ~= false then text(db.path) end
    if db.candidates ~= nil then
      list(db.candidates)
      assert(#db.candidates <= 256, "too many database candidates")
    end
  end
  if settings.lsp ~= nil then
    local lsp = settings.lsp
    object(lsp, "lsp", {
      mode = true,
      startup = true,
      watch = true,
      debounce_ms = true,
      prepare_timeout_ms = true,
      shutdown_timeout_ms = true,
      exit_timeout_ms = true,
    })
    if lsp.mode ~= nil then enum(lsp.mode, { "disabled", "native", "selected", "filtered" }) end
    if lsp.startup ~= nil then enum(lsp.startup, { "fallback", "prepare" }) end
    if lsp.watch ~= nil then boolean(lsp.watch) end
    for _, key in ipairs({
      "debounce_ms",
      "prepare_timeout_ms",
      "shutdown_timeout_ms",
      "exit_timeout_ms",
    }) do
      local n = lsp[key]
      if n ~= nil then
        assert(
          type(n) == "number" and n >= 1 and n <= 600000 and n % 1 == 0,
          key .. " must be 1..600000"
        )
      end
    end
  end
  if doc.scopes ~= nil then
    assert(type(doc.scopes) == "table" and next(doc.scopes), "scopes must be a nonempty object")
    for name, scope in pairs(doc.scopes) do
      assert(Scope.valid_name(name), "invalid scope name")
      object(scope, "scope " .. name, { include = true, exclude = true })
      if scope.include ~= nil then
        list(scope.include, function(path)
          return not Path.is_glob(path) or Path.valid_glob(Path.normalize(path))
        end)
      end
      if scope.exclude ~= nil then list(scope.exclude, Path.valid_glob) end
    end
  end
  if doc.active ~= nil then
    text(doc.active)
    assert(doc.scopes and doc.scopes[doc.active], "active must name a configured scope")
  end
  if doc.enabled ~= nil then boolean(doc.enabled) end
  return doc
end

function M.path(root)
  return Path.absolute(".scoper.json", root)
end

-- Compare the object and generation, ignoring access-time changes caused by
-- this read. Concurrent edits/replacements must not be accepted as one snapshot.
local function same_file(a, b)
  return a
    and b
    and a.type == "file"
    and b.type == "file"
    and a.dev == b.dev
    and a.ino == b.ino
    and a.size == b.size
    and Host.equal(a.mtime, b.mtime)
    and Host.equal(a.ctime, b.ctime)
end

function M.read(root)
  return M.read_file(M.path(root))
end

function M.read_file(path, validate)
  local stat, err, code = Host.uv.fs_lstat(path)
  if not stat then
    if code == "ENOENT" then return {} end
    return nil, err
  end
  if stat.type ~= "file" then return nil, ".scoper.json must be a regular file (no symlinks)" end
  if stat.size > LIMIT then return nil, ".scoper.json exceeds 1 MiB" end
  local ok, doc = pcall(function()
    -- A bounded read also covers a file growing after the size check.
    local fd = assert(Host.uv.fs_open(path, "r", 0))
    local opened = Host.uv.fs_fstat(fd)
    local contents, read_err = Host.uv.fs_read(fd, stat.size, 0)
    local after = Host.uv.fs_fstat(fd)
    Host.uv.fs_close(fd)
    assert(contents, read_err)
    assert(
      same_file(stat, opened)
        and same_file(opened, after)
        and same_file(after, Host.uv.fs_lstat(path)),
      "project config changed while reading; reload to retry"
    )
    assert(#contents <= LIMIT, ".scoper.json exceeds 1 MiB")
    assert(#contents == opened.size, "incomplete project config read")
    -- The JSON decoder accepts a complete prefix before a raw NUL.
    assert(not contents:find("\0", 1, true), "raw NUL in project config")
    return (validate or M.validate)(Host.json.decode(contents), true)
  end)
  if not ok then return nil, tostring(doc) end
  return doc
end

function M.user()
  return M.read_file(Host.portable_dir("config") .. "/config.json", function(doc)
    assert(
      type(doc) == "table" and not Host.is_list(doc) and doc.version == 1,
      "invalid user config"
    )
    for key in pairs(doc) do
      assert(
        key == "version" or key == "settings" or key == "overrides",
        "unknown user setting: " .. key
      )
    end
    for _, key in ipairs({ "settings", "overrides" }) do
      M.validate({ version = 1, settings = doc[key] }, true)
    end
    return doc
  end)
end

-- The saved state can contain fields owned by other tools. Only the public
-- scope definition belongs in a strict, shareable project config.
function M.export_session(session, settings, overwrite)
  local scopes = Host.object()
  for name, definition in pairs(session.state.scopes) do
    scopes[name] = { include = definition.include, exclude = definition.exclude }
  end
  return M.export(session.root(), {
    version = 1,
    scopes = scopes,
    active = session.active_name(),
    enabled = session.is_enabled(),
    settings = settings,
  }, overwrite)
end

function M.export(root, doc, overwrite)
  local ok, err = pcall(M.validate, doc, true)
  if not ok then return false, tostring(err) end
  local encoded = Host.json.encode(doc, { indent = "  ", sort_keys = true }) .. "\n"
  if not Host.json.valid_utf8(encoded) then return false, "config requires UTF-8" end
  if #encoded > LIMIT then return false, "export exceeds 1 MiB" end
  local path = M.path(root)
  local stat, stat_err, code = Host.uv.fs_lstat(path)
  if not stat and code ~= "ENOENT" then return false, stat_err end
  if stat and (not overwrite or stat.type ~= "file") then
    return false, "config exists or is not a regular file; use ! to replace a regular file"
  end
  -- Publish a complete file. A hard link gives no-clobber creation even if
  -- another editor creates the target concurrently. Unsupported filesystems
  -- fail explicitly rather than falling back to overwriting another file.
  local temp = path .. ".tmp." .. Host.uv.os_getpid() .. "." .. Host.uv.hrtime()
  local fd, open_err = Host.uv.fs_open(temp, "wx", 384)
  if not fd then return false, open_err end
  local written, write_err = Host.uv.fs_write(fd, encoded, 0)
  local closed, close_err = Host.uv.fs_close(fd)
  local published, publish_err
  if written == #encoded and closed then
    if overwrite then
      published, publish_err = Host.uv.fs_rename(temp, path)
    else
      published, publish_err = Host.uv.fs_link(temp, path)
    end
  end
  Host.uv.fs_unlink(temp)
  return published == true,
    write_err or close_err or publish_err or (not published and "incomplete write" or nil)
end

-- Dictionary settings merge; list values, including {}, replace as a unit.
local dictionaries =
  { project_config = true, project = true, compilation_database = true, lsp = true }
function M.merge(base, overrides)
  for key, value in pairs(overrides) do
    if
      type(value) == "table"
      and type(base[key]) == "table"
      and (dictionaries[key] or (not Host.is_list(value) and not Host.is_list(base[key])))
    then
      M.merge(base[key], value)
    else
      base[key] = Host.copy(value)
    end
  end
  return base
end

return M
