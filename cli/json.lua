-- Preserve JSON null and the empty object/array distinction across Lua hosts.
local encode_scalar = require("cli.vendor.encoder")()
local Codec = require("scoper.json_codec")
local M = { null = newproxy(), raw = Codec.raw, scalar = encode_scalar }
local object = {}
function M.object()
  return setmetatable({}, object)
end
local decode_value = require("scoper.vendor.decoder")(M.object)

local lpeg = require("lpeg")
local utf8 = require("scoper.json_tokens")(lpeg).utf8
function M.valid_utf8(text)
  return utf8:match(text) ~= nil
end

function M.decode(text)
  assert(M.valid_utf8(text), "invalid UTF-8")
  return decode_value(text, nil, M.null)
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

M.encode = Codec.encoder(M.is_list, encode_scalar, M.null)
return M
