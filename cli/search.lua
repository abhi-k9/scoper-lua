local uv = require("uv")
local Json = require("cli.json")
local Path = require("scoper.path")
local M = {}
local function executable()
  local name = Path.is_windows and "rg.exe" or "rg"
  local bundled = Path.absolute(name, require("cli.host").dirname(uv.exepath()))
  local found = uv.fs_stat(bundled)
  if found and found.type == "file" then return bundled end
  if not Path.is_windows then return name end
  -- Resolve Windows PATH explicitly so CreateProcess never adds the project
  -- directory ahead of the user's configured search locations.
  for dir in (os.getenv("PATH") or ""):gmatch("[^;]+") do
    local directory = dir:gsub('^"(.*)"$', "%1")
    local candidate = Path.absolute(name, Path.absolute(directory))
    local stat = uv.fs_stat(candidate)
    if stat and stat.type == "file" then return candidate end
  end
end

local function spawn(options, on_exit)
  local program = executable()
  if not program then return nil, "ripgrep is unavailable" end
  if Path.is_windows and (os.getenv("PATH") or "") == "" then
    -- libuv 1.48 performs a second GetEnvironmentVariableW call even for
    -- absolute executables. An inherited empty PATH can return zero without
    -- an error and skip CreateProcess. An explicit child block avoids it.
    options.env = { "PATH=" }
    for key, value in pairs(uv.os_environ()) do
      if key:upper() ~= "PATH" then options.env[#options.env + 1] = key .. "=" .. value end
    end
  end
  return uv.spawn(program, options, on_exit)
end

function M.binary(value)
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
  local success = false
  local handle = spawn({ args = { "--version" }, stdio = { nil, nil, nil } }, function(code, sig)
    success = code == 0 and sig == 0
  end)
  if not handle then return false end
  uv.run()
  handle:close()
  uv.run()
  return success
end

-- Read both streams concurrently. Stop the child on cancellation or a failed
-- consumer write, then drain and reap it before returning the final status.
local function run(root, args, separator, row, flush)
  local stdout, stderr = uv.new_pipe(false), uv.new_pipe(false)
  local child, exit, signal, failure
  local fragments, diagnostic = {}, ""
  local spawn_error, spawn_code
  child, spawn_error, spawn_code = spawn(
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
    return nil, spawn_error or "ripgrep is unavailable", 4, spawn_code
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
  -- A pipe read may contain many rows or end halfway through one. Flush
  -- completed rows together so the first results are visible during the search.
  local function read_chunk(data)
    -- Only scan new bytes. A long matching line can span hundreds of reads.
    local start = 1
    while true do
      local finish = data:find(separator, start, true)
      if not finish then break end
      local record = data:sub(start, finish - 1)
      if #fragments > 0 then
        fragments[#fragments + 1] = record
        record = table.concat(fragments)
        fragments = {}
      end
      row(record)
      start = finish + 1
    end
    if start <= #data then fragments[#fragments + 1] = data:sub(start) end
    if flush and start > 1 then flush() end
  end
  stdout:read_start(function(err, data)
    if err then stop(err) end
    if not data then
      stdout:close()
    elseif not failure then
      local ok, why = pcall(read_chunk, data)
      if not ok then stop(why) end
    end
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
    local status = ("ripgrep failed (exit %s, signal %s)"):format(tostring(exit), tostring(signal))
    return nil, diagnostic ~= "" and diagnostic or status, 5
  end
  if #fragments > 0 then return nil, "incomplete ripgrep record", 5 end
  return true
end
function M.run(project, op, input, emit, flush, encoded_match)
  local fail = require("cli.project").fail
  local grep = op == "grep"
  local rg_json = grep and require("cli.rg_json")
  local args = { "--no-config", "--color", "never" }
  if grep then
    args[#args + 1] = "--json"
    args[#args + 1] = "--smart-case"
    if input.literal then args[#args + 1] = "--fixed-strings" end
    args[#args + 1] = "-e"
    args[#args + 1] = input.pattern
  else
    -- File enumeration has no file contents to search in parallel.
    args[#args + 1] = "--threads"
    args[#args + 1] = "1"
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
  -- Ripgrep groups matching lines after the file's begin event. Test the path
  -- once there, so overlapping roots suppress the second visit to a file while
  -- every match from its first visit is still emitted.
  local accept = false
  local function eligible(path)
    local key = seen and Path.key(path)
    if seen and seen[key] then return false end
    if not query.matches(path) then return false end
    if seen then seen[key] = true end
    return true
  end
  local function handle(line)
    if not grep then
      if eligible(line) then record(line) end
      return
    end
    -- rg also emits per-file statistics, including for rejected files.
    -- Its compact event tag lets us skip payloads that cannot produce a row.
    local tag = line:match('^{"type":"(%w+)"')
    if tag and tag ~= "begin" and (tag ~= "match" or not accept) then return end
    if tag == "begin" then
      local path = rg_json.begin(line)
      if path then
        accept = eligible(path)
        return
      end
    elseif tag == "match" then
      local row = rg_json.match(line, encoded_match)
      if row then
        count = count + 1
        if encoded_match then
          encoded_match(row)
        else
          emit(row)
        end
        return
      end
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
  end

  -- Pass explicit operands through unchanged (including ignored files selected
  -- under another root). Keep argv bounded after Windows quoting/UTF-16, and
  -- retry a rejected batch individually if the process environment limits it.
  local fixed = #args
  local fixed_bytes = 0
  for _, arg in ipairs(args) do
    fixed_bytes = fixed_bytes + #arg + 3
  end
  local first, single = 1, false
  while first <= #roots do
    local next_root, bytes = first, fixed_bytes
    repeat
      local path = roots[next_root]
      args[#args + 1] = path
      bytes = bytes + #path + 3
      next_root = next_root + 1
    until not roots[next_root] or single or bytes + #roots[next_root] + 3 > 8192
    accept = false
    local ok, err, status, code = run(project.root, args, grep and "\n" or "\0", handle, flush)
    for i = #args, fixed + 1, -1 do
      args[i] = nil
    end
    if ok then
      first = next_root
    elseif (code == "E2BIG" or code == "ENAMETOOLONG") and next_root > first + 1 then
      -- A spawn error occurs before any rows are emitted. Retrying from first
      -- is safe here, whereas retrying a running child could duplicate results.
      single = true
    else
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
