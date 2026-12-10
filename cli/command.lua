local Json = require("cli.json")
local M = {}
local version = { version = "0.1.0", protocols = { 1 }, capabilities = { "scope.match", "scope.query" } }
local usage = [[Usage: scoper version [--json]
       scoper api --protocol 1 < request.json
       scoper help
]]

local function fail(message, code, status)
  error({ message = message, code = code or "invalid_input", status = status or 2 }, 0)
end

local function object(value, name, fields)
  if type(value) ~= "table" or Json.is_list(value) then fail(name .. " must be an object") end
  for key in pairs(value) do
    if not fields[key] then fail(name .. " contains an unknown field: " .. key) end
  end
end

local function path_value(value, name)
  if type(value) ~= "string" or value == "" or value:find("%z") then
    fail(name .. " must be a nonempty path without NUL")
  end
end

local function strings(value, name)
  if not Json.is_list(value) then fail(name .. " must be an array") end
  for _, entry in ipairs(value) do path_value(entry, name) end
end

local function execute(request)
  object(request, "request", { protocol = true, id = true, op = true, project_root = true, input = true })
  if request.protocol ~= 1 then fail("expected protocol 1", "unsupported_protocol") end
  if request.op ~= "scope.match" and request.op ~= "scope.query" then
    fail("unknown operation", "unsupported_operation")
  end
  local Path = require("scoper.path")
  local Scope = require("scoper.scope")
  path_value(request.project_root, "project_root")
  local root = Path.normalize(request.project_root)
  if not Path.is_absolute(root) then fail("project_root must be absolute") end
  local input = request.input
  object(input, "input", { snapshot = true, paths = request.op == "scope.match" })
  local snapshot = input.snapshot
  object(snapshot, "snapshot", { scope = true, enabled = true, definition = true })
  if type(snapshot.enabled) ~= "boolean" then fail("snapshot.enabled must be boolean") end
  if snapshot.scope ~= nil and type(snapshot.scope) ~= "string" then fail("invalid scope name") end
  local definition = snapshot.definition
  object(definition, "definition", { include = true, exclude = true })
  strings(definition.include, "include")
  strings(definition.exclude, "exclude")
  for _, pattern in ipairs(definition.exclude) do
    if not Path.valid_glob(pattern) then fail("invalid exclude: " .. pattern) end
  end
  if request.op == "scope.match" then
    strings(input.paths, "paths")
    local matches = snapshot.enabled and Scope.compile(definition, root)
    local results = {}
    for i, path in ipairs(input.paths) do results[i] = not matches or matches(path) end
    return { matches = results }
  end
  local query = Scope.query(definition, root, snapshot.enabled)
  return { restricted = query.restricted, roots = query.roots or Json.null,
    missing = query.missing, excludes = query.excludes }
end

function M.run(args)
  local id
  local machine = args[1] == "api" or args[#args] == "--json"
  local ok, result = pcall(function()
    if (not args[1] or args[1] == "help" or args[1] == "--help") and #args <= 1 then
      io.write(usage)
      return
    end
    if args[1] == "version" and (#args == 1 or (#args == 2 and args[2] == "--json")) then
      if machine then return version end
      io.write("Scoper ", version.version, "\n")
      return
    end
    if args[1] ~= "api" or args[2] ~= "--protocol" or #args ~= 3 then fail(usage, "usage") end
    if args[3] ~= "1" then fail("expected --protocol 1", "unsupported_protocol") end
    local limit = 1024 * 1024
    local bytes = io.read(limit + 1) or ""
    if #bytes > limit then fail("request exceeds 1 MiB", "request_too_large") end
    local parsed, request = pcall(Json.decode, bytes)
    if not parsed then fail("invalid JSON request", "invalid_json") end
    if type(request) == "table" and request.id ~= nil then
      if type(request.id) ~= "string" then fail("id must be a string") end
      id = request.id
    end
    return execute(request)
  end)
  if not ok then
    if type(result) ~= "table" then result = { code = "internal_error", message = tostring(result), status = 5 } end
    if machine then
      io.write(Json.encode({ protocol = 1, id = id, ok = false,
        error = { code = result.code, message = result.message } }), "\n")
    else
      io.stderr:write(result.message, "\n")
    end
    return result.status
  end
  if machine and result then
    io.write(Json.encode({ protocol = 1, id = id, ok = true, result = result }), "\n")
  end
  return 0
end

return M
