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
local boundary = grammar(false) * lpeg.Cp()
local canonical = grammar(true) * -P(1)
local M = {}
local CHUNK = 256 * 1024
function M.encode_file(path, classify, require_native, invalid)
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
    local output, total = {}, 0
    if nonspace() ~= "]" then
      while true do
        local limit = boundary:match(data, pos)
        while not limit and not eof do
          more(math.max(CHUNK, #data - pos + 1))
          limit = boundary:match(data, pos)
        end
        assert(limit, "invalid JSON compilation record")
        local raw = data:sub(pos, limit - 1)
        assert(not raw:find("\0", 1, true), "raw NUL in compilation record")
        local entry = Host.json.decode(raw)
        total = total + 1
        local bad = invalid(entry, total)
        if bad then error(bad, 0) end
        if require_native then
          local dir = Path.normalize(entry.directory)
          assert(
            Path.is_absolute(dir) and (Path.is_windows or not dir:match("^[/\\][/\\]")),
            "compilation directory needs a native absolute path: " .. dir
          )
        end
        if not classify or classify(entry) then
          output[#output + 1] = assert(canonical:match(raw), "invalid JSON record")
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
    return "[" .. table.concat(output, ",") .. "]", #output, total
  end
  local ok, encoded, kept, total = pcall(read)
  Host.uv.fs_close(fd)
  if not ok then return nil, tostring(encoded) end
  return encoded, kept, total
end
return M
