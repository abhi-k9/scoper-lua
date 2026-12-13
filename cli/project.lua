local Host = require("cli.host")
local Json = require("cli.json")
local Path = require("scoper.path")
local Project = require("scoper.project_config")
local M = {}
function M.fail(message, code, status)
  error({ message = message, code = code or "invalid_input", status = status or 2 }, 0)
end
function M.text(value, name)
  if type(value) ~= "string" or #value == 0 or value:find("%z") then
    M.fail(name .. " requires a nonempty string without NUL")
  end
  return value
end
local function token(store)
  return Host.sha256((store.version() or "") .. "\0" .. store.activation)
end
function M.open(root, directory, read_only)
  local doc, err = Project.read(root)
  if not doc then M.fail(tostring(err), "invalid_project_config") end
  local defaults, user_err = Project.user()
  if not defaults then M.fail(tostring(user_err), "invalid_user_config") end
  local config = Project.merge(Host.copy(defaults.settings or {}), doc.settings or {})
  Project.merge(config, defaults.overrides or {})
  local session = require("scoper.session").new({
    state_dir = directory,
    fixed_snapshot = true,
    read_only = read_only,
    notify = function(message)
      io.stderr:write(message, "\n")
    end,
    changed = function() end,
  })
  session.configure_project(root)
  session.default_excludes = config.default_excludes or {}
  session.project_defaults = doc
  local outcome = session.load({ quiet = true })
  if not outcome.persisted then M.fail(outcome.error or outcome.reason, outcome.reason, 4) end
  return {
    session = session,
    config = config,
    doc = doc,
    root = root,
    cache = Host.portable_dir("cache"),
    store = session.store(),
  }
end
local function selection(project)
  local opts = Host.copy(project.config.compilation_database or {})
  if project.session.database() then opts.path = project.session.database() end
  return require("scoper.database").resolve(project.root, opts, nil, false)
end
local function database(project, op, fallback)
  local mode = (project.config.lsp or {}).mode or "filtered"
  local selected = selection(project)
  if op == "database.list" or op == "database.current" then return selected end
  if mode == "native" or mode == "disabled" then
    return { mode = mode, directory = Json.null, argv = {} }
  end
  local function unavailable(message, code)
    local source = selected.path or selected.requested
    if source then message = source .. ": " .. message end
    message = message
      .. (
        code == "prepare_failed" and ". Regenerate the database and retry database prepare."
        or ". Run database list, then database select PATH."
      )
    if not fallback then M.fail(message, code, 4) end
    local canonical = selected.path and selected.path:match("[^/]+$") == "compile_commands.json"
    local directory = canonical and Host.dirname(selected.path) or nil
    return {
      mode = mode,
      directory = directory or Json.null,
      freshness = "unavailable",
      disposition = directory and "full_database" or "native",
      diagnostic = message,
      argv = directory and { "--compile-commands-dir=" .. directory } or {},
    }
  end
  if not selected.path then
    return unavailable(
      selected.reason,
      selected.ambiguous and "ambiguous_database" or "missing_database"
    )
  end
  local result
  for _ = 1, 2 do
    local job
    result, job = require("scoper.preparation").plan(
      project.session,
      project.cache,
      mode,
      selected,
      function()
        return token(project.store)
      end
    )
    if job then
      job.require_native_directory = true
      result = require("scoper.cdb").run(job)
    end
    if not result.stale_source and not result.stale_output then break end
  end
  local dir = result.dir
  if not dir then
    if
      result.reason == "empty_scope"
      or result.reason == "scope_disabled"
      or result.reason == "selected"
    then
      dir = Host.dirname(selected.path)
    else
      return unavailable(result.info or selected.reason, "prepare_failed")
    end
  end
  return {
    mode = mode,
    directory = dir,
    source = selected.path,
    row_index = result.row_index,
    kept = result.kept,
    total = result.total,
    freshness = "ready",
    kind = (result.dir and result.reason ~= "selected") and "filtered" or "selected",
    argv = { "--compile-commands-dir=" .. dir },
  }
end

local methods = {
  ["scope.create"] = "new_scope",
  ["scope.select"] = "set_active",
  ["scope.delete"] = "delete_scope",
  ["include.add"] = "add_paths",
  ["include.remove"] = "remove_paths",
  ["include.clear"] = "clear_active",
  ["exclude.add"] = "add_excludes",
  ["exclude.remove"] = "remove_excludes",
  ["scope.enable"] = "set_enabled",
  ["scope.disable"] = "set_enabled",
  ["scope.toggle"] = "toggle",
  ["database.select"] = "set_database",
  ["database.clear"] = "set_database",
}
M.methods = methods
function M.run(project, op, input, expected)
  local state, store = project.session, project.store
  local current = token(store)
  if expected ~= nil and expected ~= current then
    M.fail("project state changed; read it again", "state_conflict", 3)
  end
  if op == "scope.toggle" and not expected then M.fail("toggle needs if_version from status") end
  local name = input.name
  if methods[op] then
    for _, path in ipairs(input.paths or { input.path }) do
      if not Json.valid_utf8(path) then M.fail("schema v1 requires UTF-8 for saved paths") end
    end
  end
  if op == "scope.list" then
    return { names = state.scope_names(), active = state.active_name(), version = current }
  end
  if op == "scope.show" then
    local scope = state.scope(name or state.active_name())
    if not scope then M.fail("unknown scope", "missing_scope") end
    return { name = name or state.active_name(), definition = scope, version = current }
  end
  if op == "exclude.list" or op == "include.list" then
    return { paths = state.active_scope()[op:match("^[^.]+")], version = current }
  end
  if op == "project.info" or op == "status" or op == "lsp.info" then
    local result = state.snapshot()
    result.version, result.state_path, result.cache, result.project_config =
      current, store.path(), project.cache, Project.path(project.root)
    result.selection, result.mode =
      selection(project), (project.config.lsp or {}).mode or "filtered"
    return result
  end
  if op == "cache.info" then return { directory = project.cache } end
  if op == "config.show" then
    return {
      settings = next(project.config) and project.config or Json.object(),
      project = Project.path(project.root),
      user = Host.portable_dir("config") .. "/config.json",
    }
  end
  if op == "config.export" then
    local ok, err = Project.export_session(state, project.doc.settings, input.overwrite)
    if not ok then M.fail(tostring(err), "export_failed", 5) end
    return { path = Project.path(project.root) }
  end
  if methods[op] then
    local arg
    if op == "scope.create" or op == "scope.select" or op == "scope.delete" then
      arg = M.text(name, "name")
    elseif op == "database.select" then
      arg = M.text(input.path, "path")
    elseif op == "scope.enable" or op == "scope.disable" then
      arg = op == "scope.enable"
    elseif op:match("%.add$") or op:match("%.remove$") then
      arg = input.paths
      if not Json.is_list(arg) or #arg == 0 then M.fail("paths must be a nonempty list") end
      for _, path in ipairs(arg) do
        M.text(path, "path")
        if op == "exclude.add" and (not path:match("%S") or not Path.valid_glob(path)) then
          M.fail("invalid exclude: " .. path)
        end
      end
    end
    -- Only bulk edits report per-operand changes. Capture membership before
    -- the edit without copying the entire scope and its extension fields.
    local kind = input.paths and op:match("^[^.]+")
    local seen = {}
    if kind then
      for _, path in ipairs(state.active_scope()[kind]) do
        -- Stored names are literal, even if an environment variable now exists.
        local key = kind == "include" and Path.fold(Path.absolute(path, project.root)) or path
        seen[key] = true
      end
    end
    local first, second = state[methods[op]](arg)
    local result = state.last_result()
    if not result.persisted then
      local code = result.reason == "conflict" and "state_conflict" or result.reason
      M.fail(result.error or code, code, (code == "busy" or code == "state_conflict") and 3 or 5)
    end
    if not result.applied and result.reason ~= "unchanged" then
      M.fail(result.error or result.reason, result.reason)
    end
    result.version, result.scope = token(store), state.active_name()
    if type(first) == "number" then
      result.count = first
      if type(second) == "table" and Json.is_list(second) then result.missing = second end
      local items = {}
      local adding = op:match("%.add$") ~= nil
      for _, path in ipairs(arg) do
        local k = kind == "include"
            and Path.fold(Path.absolute(path, project.root, { expand_env = true }))
          or path
        items[#items + 1] = { path = path, changed = (seen[k] == true) ~= adding }
        seen[k] = adding
      end
      result.items = items
    end
    return result
  end
  if op:match("^database%.") or op == "lsp.clangd-config" then
    return database(project, op, input.fallback)
  end
  M.fail("unknown operation", "unsupported_operation")
end

-- Open failures are part of the report. They must not hide the storage paths
-- needed to recover from a broken migration or a malformed configuration.
function M.doctor(root, directory, dest)
  if dest and not Path.is_absolute(Path.normalize(dest)) then
    M.fail("doctor --to requires an absolute directory")
  end
  local storage =
    require("scoper.migration").diagnose(root, directory, dest and Path.normalize(dest))
  local ok, result = pcall(function()
    return M.run(M.open(root, directory, true), "status", {})
  end)
  if not ok then
    result =
      { root = root, load_error = type(result) == "table" and result.message or tostring(result) }
  end
  result.storage = storage
  result.runtime = jit.version
  result.ripgrep = require("cli.search").available(root)
  return result
end

return M
