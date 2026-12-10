-- Preserve JSON null and the empty object/array distinction across Lua hosts.
local decode_value = require("cli.vendor.decoder")()
local encode_scalar = require("cli.vendor.encoder")()
local M = { null = newproxy() }
local object = {}

local function mark(value)
  if type(value) ~= "table" then return value end
  if value[0] == nil then
    setmetatable(value, object)
  else
    value[0] = nil
  end
  for _, child in pairs(value) do
    mark(child)
  end
  return value
end

local lpeg = require("lpeg")
local scalar = lpeg.utfR(0, 0xd7ff) + lpeg.utfR(0xe000, 0x10ffff)
local utf8 = scalar ^ 0 * -lpeg.P(1)
function M.valid_utf8(text)
  return utf8:match(text) ~= nil
end

function M.decode(text)
  assert(M.valid_utf8(text), "invalid UTF-8")
  return mark(decode_value(text, nil, M.null, true))
end

function M.is_list(value)
  if type(value) ~= "table" or getmetatable(value) == object then return false end
  local n = 0
  for key in pairs(value) do
    if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then return false end
    n = n + 1
  end
  return n == #value
end

function M.object()
  return setmetatable({}, object)
end

-- Stable object key order, with array order and duplicate entries preserved.
function M.encode(value)
  local output = {}
  local function emit(item)
    if type(item) ~= "table" then
      output[#output + 1] = encode_scalar(item, M.null)
    elseif M.is_list(item) then
      output[#output + 1] = "["
      for i, child in ipairs(item) do
        if i > 1 then output[#output + 1] = "," end
        emit(child)
      end
      output[#output + 1] = "]"
    else
      local keys = {}
      for key in pairs(item) do
        keys[#keys + 1] = key
      end
      table.sort(keys)
      output[#output + 1] = "{"
      for i, key in ipairs(keys) do
        if i > 1 then output[#output + 1] = "," end
        output[#output + 1] = encode_scalar(key) .. ":"
        emit(item[key])
      end
      output[#output + 1] = "}"
    end
  end
  emit(value)
  return table.concat(output)
end

return M
