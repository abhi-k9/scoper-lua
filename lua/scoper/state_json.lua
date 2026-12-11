local Host = require("scoper.host")
local Codec = require("scoper.json_codec")
-- A scope edit rewrites the whole state file, including fields owned by other
-- tools. At 2^53, adjacent integer IDs can become the same Lua number. The
-- decoder hands their original JSON text to exact_number so a save can replay it.
local decode = require("scoper.vendor.decoder")(Host.object, Codec.exact_number)
local M = { is_number = Codec.is_raw }
function M.decode(text)
  if Host.json.valid_utf8 then assert(Host.json.valid_utf8(text), "invalid UTF-8") end
  return decode(text, nil, Host.null)
end
M.encode = Codec.encoder(Host.is_list, function(value)
  return Host.json.encode(value)
end)
return M
