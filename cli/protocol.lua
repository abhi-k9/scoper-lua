-- Command, project and search adapters share one error contract. Byte paths
-- belong at this boundary, never in the UTF-8 state or configuration codecs.
local Json = require("cli.json")
local M = {}

function M.fail(message, code, status)
  error({ message = message, code = code or "invalid_input", status = status or 2 }, 0)
end

function M.text(value, name)
  if type(value) ~= "string" or value == "" or value:find("%z") then
    M.fail(name .. " requires a nonempty string without NUL")
  end
  return value
end

local function base64(bytes)
  return (require("openssl").base64(bytes, true):gsub("%s", ""))
end

function M.path(value)
  if type(value) == "string" then return value end
  if
    type(value) == "table"
    and type(value.bytes) == "string"
    and next(value) == "bytes"
    and not next(value, "bytes")
  then
    local ok, bytes = pcall(require("openssl").base64, value.bytes, false)
    if ok and bytes and base64(bytes) == value.bytes then return bytes end
  end
  M.fail("expected a path string or base64 bytes")
end

-- Project roots, discovery results and diagnostic paths can also contain
-- non-UTF-8 bytes on Unix. Encode them just like ripgrep's binary records.
-- Object keys are protocol constants or come from validated UTF-8 documents.
M.encode = require("scoper.json_codec").encoder(Json.is_list, function(value, null)
  if null and type(value) == "string" and not Json.valid_utf8(value) then
    return Json.encode({ bytes = base64(value) })
  end
  return Json.scalar(value, null)
end, Json.null)

function M.diagnostic(message)
  if Json.valid_utf8(message) then return message end
  -- An error message must remain a string even for a malformed argv byte.
  return (
    message:gsub("[\128-\255]", function(byte)
      return ("\\x%02x"):format(byte:byte())
    end)
  )
end

return M
