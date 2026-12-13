-- Read one compilation command at a time. Keep numeric lexemes intact when
-- canonicalizing extension fields, including integers beyond Lua's precision.
local Host = require("scoper.host")
local Path = require("scoper.path")
local lpeg = Host.lpeg
local P, S, C, Ct, V = lpeg.P, lpeg.S, lpeg.C, lpeg.Ct, lpeg.V
local spaces = S(" \t\r\n") ^ 0
local string_token = P('"') * ((P("\\") * P(1)) + (1 - S('"\\'))) ^ 0 * P('"')
local scalar = string_token + (1 - S('{}[],:" \r\n\t')) ^ 1
local function members(parts)
  table.sort(parts, function(a, b)
    return a[1] < b[1]
  end)
  for i, pair in ipairs(parts) do
    parts[i] = pair[1] .. ":" .. pair[2]
  end
  return "{" .. table.concat(parts, ",") .. "}"
end
local function array(parts)
  return "[" .. table.concat(parts, ",") .. "]"
end
local function grammar(capture)
  local function list(item)
    return (item * (spaces * "," * spaces * item) ^ 0) ^ -1
  end
  local item = string_token
  local primitive = scalar
  if capture then
    item = C(item)
    primitive = C(primitive)
  end
  local pair = item * spaces * ":" * spaces * V("value")
  if capture then pair = Ct(pair) end
  local fields, values = list(pair), list(V("value"))
  if capture then
    fields = Ct(fields) / members
    values = Ct(values) / array
  end
  return P({
    "value",
    value = primitive
      + P("{") * spaces * fields * spaces * "}"
      + P("[") * spaces * values * spaces * "]",
  })
end
-- The general reader uses this grammar twice. First locate the end of one
-- record so Host.json.decode can validate it. For a retained record, run the
-- capturing form over the original bytes to sort keys and keep number spellings.
local boundary = grammar(false) * lpeg.Cp()
local canonical = grammar(true) * -P(1)
-- Common generator records have only the five standard string/argv fields.
-- Scan these directly in the input buffer. Outputs use exactly the same key
-- ordering, string escapes and array delimiters as the general canonicalizer.
-- Unicode escapes, duplicate keys and extensions take the full decoder path.
local quoted = require("scoper.json_tokens")(lpeg).quoted
local strip = (S(" \t\r\n") ^ 1 / "") ^ -1
local argv =
  lpeg.Cs(P("[") * strip * (quoted * (strip * "," * strip * quoted) ^ 0) ^ -1 * strip * "]")
local colon = spaces * ":" * spaces
local key = C(P("command") + "directory" + "file" + "output")
local field = P('"') * key * '"' * colon * C(quoted)
  + P('"') * C(P("arguments")) * '"' * colon * argv
-- Ct collects alternating field names and JSON values, still quoted as they
-- appeared in the source. Cp returns the byte position just after the object.
local flat = P("{")
  * spaces
  * Ct(field * (spaces * "," * spaces * field) ^ 0)
  * spaces
  * "}"
  * lpeg.Cp()
local function path_text(token)
  if token:find("\\", 1, true) then return Host.json.decode(token) end
  return token:sub(2, -2)
end
local function standard_entry(fields)
  local entry = {}
  for i = 1, #fields, 2 do
    local name = fields[i]
    if entry[name] then return end
    entry[name] = fields[i + 1]
  end
  if entry.directory and entry.file and (entry.command or entry.arguments) then return entry end
end
local function standard_json(entry)
  local args, cmd = entry.arguments, entry.command
  local suffix = entry.output and ',"output":' .. entry.output .. "}" or "}"
  -- The command fields sort before directory and file. Preserve both when
  -- supplied, including the original quoting of every argument.
  if args and cmd then args = args .. ',"command":' .. cmd end
  return (args and '{"arguments":' or '{"command":')
    .. (args or cmd)
    .. ',"directory":'
    .. entry.directory
    .. ',"file":'
    .. entry.file
    .. suffix
end

local function string_list(values)
  if not Host.is_list(values) then return false end
  for _, value in ipairs(values) do
    if type(value) ~= "string" then return false end
  end
  return true
end

-- The fast path checks field types in the grammar. Apply the same rules to
-- decoded records with extension fields or escaped keys, before scope matching.
local function invalid_entry(e, i)
  if type(e) ~= "table" or Host.is_list(e) then return ("entry %d is not an object"):format(i) end
  if type(e.file) ~= "string" or type(e.directory) ~= "string" then
    return ("entry %d has no file or directory"):format(i)
  end
  local command, arguments = type(e.command) == "string", string_list(e.arguments)
  if not command and not arguments then
    return ("entry %d has neither a command nor a list of arguments"):format(i)
  end
  -- clangd can prefer argv even when a command string is present. Validate
  -- every supplied form before allowing any scope to reuse this generation.
  if e.arguments ~= nil and not arguments then
    return ("invalid arguments in entry %d"):format(i)
  end
  if e.command ~= nil and not command then return ("invalid command in entry %d"):format(i) end
end

local M = {}
local CHUNK = 256 * 1024
local DIRECTORY_LIMIT, TOKEN_LIMIT = 16, 4096
-- Avoid keeping a table of all retained strings alive while assembling a
-- dense database. Both readers share the exact same array framing.
local has_buffer, Buffer = pcall(require, "string.buffer")
function M.writer()
  local count = 0
  if has_buffer then
    local buffer = Buffer.new():put("[")
    return function(row)
      if count > 0 then buffer:put(",") end
      buffer:put(row)
      count = count + 1
    end, function()
      local encoded = tostring(buffer:put("]"))
      buffer:free()
      return encoded, count
    end
  end
  local rows = {}
  return function(row)
    rows[#rows + 1] = row
  end, function()
    return "[" .. table.concat(rows, ",") .. "]", #rows
  end
end

-- Indexed ranges have already passed schema validation. Canonicalize with the
-- same grammar as a full scan so the object digest is independent of cache use.
function M.canonical_row(data, pos, length)
  local fields, limit = flat:match(data, pos)
  local entry = fields and limit == pos + length and standard_entry(fields)
  if entry then return standard_json(entry) end
  return assert(canonical:match(data:sub(pos, pos + length - 1)), "invalid indexed record")
end

function M.encode_file(path, classify, require_native, remember)
  local fd, err = Host.uv.fs_open(path, "r", 0)
  if not fd then return nil, err end
  local function read()
    local data, offset, pos, eof = "", 0, 1, false
    local function more(size)
      local chunk = assert(Host.uv.fs_read(fd, size, offset))
      offset = offset + #chunk
      data = data:sub(pos) .. chunk
      pos, eof = 1, #chunk == 0
    end
    local function nonspace()
      while true do
        pos = spaces:match(data, pos)
        if pos <= #data or eof then return data:sub(pos, pos) end
        more(CHUNK)
      end
    end
    more(CHUNK)
    if data:sub(1, 3) == "\239\187\191" then pos = 4 end
    assert(nonspace() == "[", "the top level is not a list")
    pos = pos + 1
    local append, finish = M.writer()
    local total, directories, cached = 0, {}, 0
    -- Direct CLI preparation additionally requires native absolute paths.
    -- Validate each recurring decoded directory once, including extensions.
    local native_dirs = require_native and {}
    local validated, last_directory = 0, nil
    if nonspace() ~= "]" then
      while true do
        local fields, limit = flat:match(data, pos)
        local standard = fields and standard_entry(fields)
        local entry, raw
        total = total + 1
        if standard then
          -- The scope predicate needs only these two decoded paths. Keep command
          -- strings and argv as JSON so filtering cannot rewrite compiler inputs.
          local token = standard.directory
          local directory = directories[token]
          if not directory then
            directory = path_text(token)
            -- Windows generators often emit the same escaped directory in
            -- every row. Bound both key count and size for unusual inputs.
            if cached < DIRECTORY_LIMIT and #token <= TOKEN_LIMIT then
              directories[token], cached = directory, cached + 1
            end
          end
          entry = { file = path_text(standard.file), directory = directory }
        else
          limit = boundary:match(data, pos)
          -- A single compiler invocation can cross several reads. Retain its
          -- unfinished bytes and grow the read size to avoid rescanning a long
          -- argument list once for every fixed-size chunk.
          while not limit and not eof do
            more(math.max(CHUNK, #data - pos + 1))
            limit = boundary:match(data, pos)
          end
          assert(limit, "invalid JSON compilation record")
          raw = data:sub(pos, limit - 1)
          assert(not raw:find("\0", 1, true), "raw NUL in compilation record")
          entry = Host.json.decode(raw)
          local bad = invalid_entry(entry, total)
          if bad then error(bad, 0) end
        end
        assert(
          not entry.file:find("\0", 1, true) and not entry.directory:find("\0", 1, true),
          "NUL in compilation path"
        )
        if
          native_dirs
          and entry.directory ~= last_directory
          and not native_dirs[entry.directory]
        then
          last_directory = entry.directory
          local dir = Path.normalize(entry.directory)
          assert(
            Path.is_absolute(dir) and (Path.is_windows or not dir:match("^[/\\][/\\]")),
            "compilation directory needs a native absolute path: " .. dir
          )
          if validated < DIRECTORY_LIMIT and #entry.directory <= TOKEN_LIMIT then
            native_dirs[entry.directory], validated = true, validated + 1
          end
        end
        -- Validate before filtering. A malformed row outside the active scope
        -- must still fail preparation and leave the last published output usable.
        -- offset is the first unread byte. more() retains the unfinished
        -- record, so this also works for a row spanning several chunks.
        if remember then remember(entry, offset - #data + pos - 1, limit - pos) end
        if not classify or classify(entry) then
          append(
            standard and standard_json(standard)
              or assert(canonical:match(raw), "invalid JSON record")
          )
        end
        pos = limit
        local delimiter = nonspace()
        if delimiter == "]" then break end
        assert(delimiter == ",", "expected ',' between compilation records")
        pos = pos + 1
        nonspace()
      end
    end
    pos = pos + 1
    assert(nonspace() == "", "unexpected bytes after compilation database")
    local output, count = finish()
    return output, count, total
  end
  local ok, encoded, kept, total = pcall(read)
  Host.uv.fs_close(fd)
  if not ok then return nil, tostring(encoded) end
  return encoded, kept, total
end
return M
