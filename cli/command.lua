local Json = require("cli.json")
local M = {}
local Arguments = require("cli.arguments")
local Path = require("scoper.path")
local Scope = require("scoper.scope")
local Project = require("cli.project")
local Host = require("cli.host")
local Protocol = require("cli.protocol")
local fail = Protocol.fail
local function object(value, name, fields)
  if type(value) ~= "table" or Json.is_list(value) then fail(name .. " must be an object") end
  for key in pairs(value) do
    if not fields[key] then fail(name .. " contains an unknown field: " .. key) end
  end
end

local path_value = Protocol.text

local function strings(value, name)
  if not Json.is_list(value) then fail(name .. " must be an array") end
  for _, entry in ipairs(value) do
    path_value(entry, name)
  end
end

local function validate_snapshot(snapshot)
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
end

local function match(op, root, input, definition, enabled, format)
  if op == "scope.explain" then
    local result = Scope.explain(definition, root, input.path, enabled)
    if format ~= "json" then return Scope.describe(result) end
    return result
  end
  if op == "scope.match" then
    local matches = enabled and Scope.compile(definition, root)
    local results = {}
    for i, path in ipairs(input.paths) do
      results[i] = not matches or matches(path)
    end
    return { matches = results }
  end
  local query = Scope.query(definition, root, enabled)
  return {
    restricted = query.restricted,
    roots = query.roots or Json.null,
    missing = query.missing,
    excludes = query.excludes,
  }
end

local fields = {
  doctor = { to = "path?" },
  ["database.prepare"] = { fallback = "boolean?" },
  ["lsp.clangd-config"] = { fallback = "boolean?" },
  ["scope.create"] = { name = "string" },
  ["scope.delete"] = { name = "string" },
  ["scope.select"] = { name = "string" },
  ["scope.show"] = { name = "string?" },
  ["database.select"] = { path = "path" },
  ["include.add"] = { paths = "paths" },
  ["include.remove"] = { paths = "paths" },
  ["exclude.add"] = { paths = "paths" },
  ["exclude.remove"] = { paths = "paths" },
  ["config.export"] = { overwrite = "boolean?" },
  ["files"] = { scope = "string?" },
  ["grep"] = { pattern = "string", literal = "boolean?", scope = "string?" },
  ["state.migrate"] = { from = "path", to = "path?", dry_run = "boolean?", rollback = "boolean?" },
  ["completion"] = { shell = "string" },
  ["compile-info"] = { path = "path" },
  ["scope.explain"] = { snapshot = "object?", path = "path" },
  ["scope.match"] = { snapshot = "object?", paths = "paths" },
  ["scope.query"] = { snapshot = "object?" },
}
local function validate(op, input)
  local spec = fields[op] or {}
  if type(input) ~= "table" or (Json.is_list(input) and next(input) ~= nil) then
    fail("input must be an object")
  end
  for key in pairs(input) do
    if not spec[key] then fail("unexpected input field: " .. tostring(key)) end
  end
  for key, kind in pairs(spec) do
    local value = input[key]
    if value ~= nil or kind:sub(-1) ~= "?" then
      kind = kind:gsub("%?$", "")
      if kind == "paths" then
        if not Json.is_list(value) then fail(key .. " must be an array") end
        for i, v in ipairs(value) do
          value[i] = Protocol.path(v)
          path_value(value[i], key)
        end
      elseif kind == "path" then
        input[key] = Protocol.path(value)
        path_value(input[key], key)
      elseif kind == "string" then
        if type(value) ~= "string" or value:find("%z") then
          fail(key .. " must be a string without NUL")
        end
      elseif kind == "object" then
        if type(value) ~= "table" or Json.is_list(value) then fail(key .. " must be an object") end
      elseif type(value) ~= kind then
        fail("invalid " .. key)
      end
    end
  end
end
local function capabilities()
  local ops = Host.keys(Arguments.operations)
  table.sort(ops)
  -- Accept legacy jobs without index_path as well as the new validation policy.
  ops[#ops + 1] = "cdb.worker.v1"
  ops[#ops + 1] = "cdb.worker.v2"
  return { version = "0.2.1", protocols = { 1 }, capabilities = ops }
end
local function write(bytes)
  assert(io.stdout:write(bytes))
  assert(io.stdout:flush())
end
local function display(value)
  if type(value) == "string" then return value end
  return Json.encode(value)
end
local function execute(op, root, input, options)
  if op == "help" then
    if options.format == "json" then return { usage = Arguments.usage } end
    write(Arguments.usage)
    return
  end
  if op == "version" then
    if options.format == "json" then return capabilities() end
    write("Scoper " .. capabilities().version .. "\n")
    return
  end
  if not Arguments.operations[op] then fail("unknown operation", "unsupported_operation") end
  validate(op, input)
  if op == "completion" then return require("cli.completion")(input.shell) end
  if op == "doctor" then return Project.doctor(root, options.state_dir, input.to) end
  if op == "state.migrate" then
    local ok, result = pcall(
      require("scoper.migration").run,
      root,
      input.from,
      input.to,
      input.dry_run == true,
      input.rollback == true
    )
    if not ok then fail(tostring(result), "migration_conflict", 3) end
    return result
  end
  if input.snapshot then
    validate_snapshot(input.snapshot)
    return match(op, root, input, input.snapshot.definition, input.snapshot.enabled, options.format)
  end
  local project = Project.open(root, options.state_dir, op == "compile-info")
  if op == "compile-info" then
    local report = Project.inspect(project, input.path)
    if options.format == "json" then return report end
    return table.concat(require("scoper.inspection_text").lines(report), "\n")
  end
  if op == "scope.match" or op == "scope.query" or op == "scope.explain" then
    local state = project.session
    return match(op, root, input, state.active_scope(), state.is_enabled(), options.format)
  end
  if op == "files" or op == "grep" then
    local format, records = options.format, {}
    if format == "jsonl" then
      write(Protocol.encode({
        type = "header",
        protocol = 1,
        project_root = root,
        version = Project.token(project.store),
      }) .. "\n")
    end
    local search = require("cli.search")
    local chunks = {}
    local function flush()
      if #chunks == 0 then return end
      assert(io.stdout:write(table.concat(chunks)))
      chunks = {}
      assert(io.stdout:flush())
    end
    -- JSONL can write a complete match as one line. The JSON response collects
    -- matches into an array, where a raw value embeds the object without quoting it.
    local function encoded_row(encoded)
      if format == "json" then
        records[#records + 1] = Json.raw(encoded)
      else
        chunks[#chunks + 1] = encoded .. "\n"
      end
    end
    local function emit(row)
      if op == "files" then
        if format ~= "json" and format ~= "jsonl" then
          chunks[#chunks + 1] = row .. (format == "null" and "\0" or "\n")
          return
        end
        row = { type = "file", path = row }
      end
      if format == "json" then
        records[#records + 1] = row
      elseif format == "jsonl" then
        encoded_row(Protocol.encode(row))
      else
        local text = Protocol.path(row.text)
        if text:sub(-1) ~= "\n" then text = text .. "\n" end
        chunks[#chunks + 1] = ("%s:%d:%d:%s"):format(
          Protocol.path(row.path),
          row.line,
          row.column,
          text
        )
      end
    end
    local count = search.run(
      project,
      op,
      input,
      emit,
      format ~= "json" and flush,
      (format == "json" or format == "jsonl") and encoded_row
    )
    if format == "jsonl" then
      write(Protocol.encode({ type = "summary", count = count }) .. "\n")
    end
    local exit = op == "grep" and count == 0 and 1 or 0
    if format == "json" then return { records = records, count = count }, exit end
    return nil, exit
  end
  return Project.run(project, op, input, options.version)
end
function M.run(args)
  local format, id
  local api = args[1] == "api"
  if api then format = "json" end
  local ok, result, status = pcall(function()
    if args[1] == "worker" and #args == 3 then
      local job = Json.decode(Host.read_bytes(args[2]))
      local result = require("scoper.cdb").run(job)
      assert(require("scoper.util").atomic_write(args[3], { Json.encode(result) }))
      return
    end
    local op, root, input, options
    if api then
      if #args ~= 3 or args[2] ~= "--protocol" or args[3] ~= "1" then
        fail("expected api --protocol 1", "unsupported_protocol")
      end
      local bytes = io.read(1048577) or ""
      if #bytes > 1048576 then fail("request exceeds 1 MiB", "request_too_large") end
      local parsed, request = pcall(Json.decode, bytes)
      if not parsed then fail("invalid JSON request", "invalid_json") end
      object(request, "request", {
        protocol = true,
        id = true,
        op = true,
        project_root = true,
        input = true,
        if_version = true,
      })
      if request.id ~= nil and type(request.id) ~= "string" then fail("id must be a string") end
      id = request.id
      if request.protocol ~= 1 then fail("expected protocol 1", "unsupported_protocol") end
      path_value(request.project_root, "project_root")
      if not Path.is_absolute(Path.normalize(request.project_root)) then
        fail("project_root must be absolute")
      end
      root = Path.selection(request.project_root, Path.cwd())
      input = request.input
      if type(input) ~= "table" or Json.is_list(input) then fail("input must be an object") end
      op, options = request.op, { format = "json", version = request.if_version }
      if op == "help" then
        fail("use scoper --help outside the protocol", "unsupported_operation")
      end
    else
      if args[1] == "--help" then args[1] = "help" end
      op, input, options = Arguments.parse(args, fail)
      format = options.format
      if options.root then path_value(options.root, "--project-root") end
      root = Path.selection(options.root or ".", Path.cwd())
      if options.state_dir then
        path_value(options.state_dir, "--state-dir")
        options.state_dir = Path.absolute(options.state_dir, Path.cwd())
      end
    end
    if options.version ~= nil and type(options.version) ~= "string" then
      fail("if_version must be a string")
    end
    return execute(op, root, input, options)
  end)
  if not ok then
    if type(result) ~= "table" then
      result = { message = tostring(result), code = "io_error", status = 5 }
    end
    format = format or Arguments.error_format(args)
    if format == "json" or format == "jsonl" then
      write(Protocol.encode({
        protocol = 1,
        id = id,
        ok = false,
        type = format == "jsonl" and "error" or nil,
        error = { code = result.code, message = Protocol.diagnostic(result.message) },
      }) .. "\n")
    else
      io.stderr:write(result.message, "\n")
    end
    return result.status
  end
  if result ~= nil then
    if format == "json" then
      write(Protocol.encode({ protocol = 1, id = id, ok = true, result = result }) .. "\n")
    else
      write(display(result) .. "\n")
    end
  end
  return status or 0
end
return M
