-- The bundled rg writes compact JSON. Forward its validated text and spans
-- without decoding and re-escaping every string. Other rg versions, byte
-- payloads and Unicode escapes fall through to the general event decoder.
local lpeg = require("lpeg")
local P, C = lpeg.P, lpeg.C
local quoted = require("scoper.json_tokens")(lpeg).quoted
local number = P("0") + lpeg.R("19") * lpeg.R("09") ^ 0
local function text(key)
  return P('"' .. key .. '":{"text":') * C(quoted) * "}"
end
local begin = P('{"type":"begin","data":{') * text("path") * "}}" * -P(1)
local match_prefix = P('{"type":"match","data":{')
  * text("path")
  * ","
  * text("lines")
  * ',"line_number":'
  * C(number)
  * ',"absolute_offset":'
  * number
  * ',"submatches":'
local span = P('{"match":{"text":') * quoted * '},"start":'
local finish_span = P(',"end":') * number * "}"
-- Capture the whole submatches array for machine output and the first start
-- offset separately. Ripgrep counts bytes from zero. Scoper columns start at one.
local spans =
  C(P("[") * span * C(number) * finish_span * (P(",") * span * number * finish_span) ^ 0 * "]")
local event = match_prefix * spans * "}}" * -P(1)
local M = {}
local function unquote(raw)
  if raw:find("\\", 1, true) then return require("cli.json").decode(raw) end
  return raw:sub(2, -2)
end
function M.begin(line)
  local raw = begin:match(line)
  return raw and unquote(raw)
end
function M.match(line, machine)
  local path, contents, lineno, submatches, start = event:match(line)
  -- A 15-digit byte offset and its successor both fit exactly in binary64.
  -- Returning nil hands unfamiliar layouts or larger offsets back to search.lua.
  if path and #start <= 15 then
    if not machine then
      return {
        path = unquote(path),
        text = unquote(contents),
        line = tonumber(lineno),
        column = tonumber(start) + 1,
      }
    end
    return '{"column":'
      .. (tonumber(start) + 1)
      .. ',"line":'
      .. lineno
      .. ',"path":'
      .. path
      .. ',"spans":'
      .. submatches
      .. ',"text":'
      .. contents
      .. ',"type":"match"}'
  end
end
return M
