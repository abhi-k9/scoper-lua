local uv = require("uv")
local Json = require("cli.json")
local Path = require("scoper.path")
local M = {}
local function executable()
  local bundled =
    Path.absolute(Path.is_windows and "rg.exe" or "rg", require("cli.host").dirname(uv.exepath()))
  local found = uv.fs_stat(bundled)
  return found and found.type == "file" and bundled or "rg"
end

local function binary(value)
  if Json.valid_utf8(value) then return value end
  return { bytes = require("openssl").base64(value, true):gsub("%s", "") }
end
function M.path(value)
  if
    type(value) == "table"
    and type(value.bytes) == "string"
    and require("cli.host").count(value) == 1
  then
    local ok, bytes = pcall(require("openssl").base64, value.bytes, false)
    if ok and bytes and require("openssl").base64(bytes, true):gsub("%s", "") == value.bytes then
      return bytes
    end
  end
  if type(value) ~= "string" then
    require("cli.project").fail("expected a path string or base64 bytes")
  end
  return value
end
function M.available()
  local handle = uv.spawn(
    executable(),
    { args = { "--version" }, stdio = { nil, nil, nil } },
    function() end
  )
  if not handle then return false end
  uv.run()
  handle:close()
  uv.run()
  return true
end

-- Read both streams concurrently. Stop the child on cancellation or a failed
-- consumer write, then drain and reap it before returning the final status.
local function run(root, args, separator, row)
  local stdout, stderr = uv.new_pipe(false), uv.new_pipe(false)
  local child, exit, signal, failure, carry, diagnostic = nil, nil, nil, nil, "", ""
  child = uv.spawn(
    executable(),
    { args = args, cwd = root, stdio = { nil, stdout, stderr }, hide = true },
    function(code, sig)
      exit, signal = code, sig
      child:close()
    end
  )
  if not child then
    stdout:close()
    stderr:close()
    uv.run()
    return nil, "ripgrep is unavailable", 4
  end
  local watchers = {}
  local function stop(err)
    if not failure then
      failure = tostring(err)
      if not child:is_closing() then child:kill("sigkill") end
    end
  end
  for _, sig in ipairs({ "sigint", "sigterm" }) do
    local watch = uv.new_signal()
    if watch:start(sig, function()
      stop("cancelled")
    end) then
      watch:unref()
      watchers[#watchers + 1] = watch
    else
      watch:close()
    end
  end
  stdout:read_start(function(err, data)
    if err then stop(err) end
    if not data then
      stdout:close()
      return
    end
    if failure then return end
    local bytes, start = carry .. data, 1
    while true do
      local finish = bytes:find(separator, start, true)
      if not finish then break end
      local ok, why = pcall(row, bytes:sub(start, finish - 1))
      if not ok then
        stop(why)
        return
      end
      start = finish + 1
    end
    carry = bytes:sub(start)
  end)
  stderr:read_start(function(err, data)
    if err then stop(err) end
    if data then
      diagnostic = (diagnostic .. data):sub(-8192)
    else
      stderr:close()
    end
  end)
  uv.run()
  for _, watch in ipairs(watchers) do
    watch:stop()
    watch:close()
  end
  uv.run()
  if failure then return nil, failure, failure == "cancelled" and 130 or 5 end
  if exit ~= 0 and exit ~= 1 or signal ~= 0 then
    return nil, diagnostic ~= "" and diagnostic or "ripgrep failed", 5
  end
  if carry ~= "" then return nil, "incomplete ripgrep record", 5 end
  return true
end
function M.run(project, op, input, emit)
  local fail = require("cli.project").fail
  local grep = op == "grep"
  local args = { "--no-config", "--color", "never", "--threads", "1" }
  if grep then
    args[#args + 1] = "--json"
    args[#args + 1] = "--smart-case"
    if input.literal then args[#args + 1] = "--fixed-strings" end
    args[#args + 1] = "-e"
    args[#args + 1] = input.pattern
  else
    args[#args + 1] = "--files"
    args[#args + 1] = "--null"
  end
  args[#args + 1] = "--"
  local query
  if input.scope then
    local definition = project.session.scope(input.scope)
    if not definition then fail("unknown scope", "missing_scope") end
    query = require("scoper.scope").query(definition, project.root, true)
  else
    query = project.session.query()
  end
  local roots = query.roots or { project.root }
  if #roots == 0 then return 0 end
  local seen = #roots > 1 and {} or nil
  local count = 0
  local function record(data)
    count = count + 1
    emit(data)
  end
  -- One operand per child also accommodates scopes exceeding the Windows
  -- command-line limit and explicit ignored files underneath another root.
  for _, operand in ipairs(roots) do
    args[#args + 1] = operand
    local accept = false
    local function eligible(path)
      local key = Path.key(path)
      if seen and seen[key] then return false end
      if not query.matches(path) then return false end
      if seen then seen[key] = true end
      return true
    end
    local ok, err, status = run(project.root, args, grep and "\n" or "\0", function(line)
      if not grep then
        if eligible(line) then record({ type = "file", path = binary(line) }) end
        return
      end
      local event = Json.decode(line)
      local data = event.data
      if event.type == "begin" then
        accept = eligible(data.path.text or M.path(data.path))
      elseif event.type == "match" and accept then
        record({
          type = "match",
          path = data.path.text or data.path,
          line = data.line_number,
          column = data.submatches[1].start + 1,
          text = data.lines.text or data.lines,
          spans = data.submatches,
        })
      end
    end)
    args[#args] = nil
    if not ok then
      fail(
        err,
        status == 4 and "missing_dependency" or (status == 130 and "cancelled" or "search_failed"),
        status
      )
    end
  end
  return count
end
return M
