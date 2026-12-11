-- Use the original JSON number spelling where binary64 cannot represent an
-- integer exactly. The private metatable distinguishes tokens from user data
-- with the same keys and survives both hosts' deep-copy operations.
local M = {}
local raw_token = {
  __tostring = function(value)
    return value.lexeme
  end,
}
-- Only call with a validated token or an internally generated JSON value.
function M.raw(json)
  return setmetatable({ lexeme = json }, raw_token)
end
function M.exact_number(unsigned, negative)
  -- Include long decimal/exponent spellings, which can also denote integers.
  return M.raw(negative and "-" .. unsigned or unsigned)
end
function M.is_raw(value)
  return getmetatable(value) == raw_token
end

-- Stable object key order, with array order and duplicate entries preserved.
function M.encoder(is_list, encode_scalar, null)
  return function(value)
    local output = {}
    local function emit(item)
      if getmetatable(item) == raw_token then
        output[#output + 1] = item.lexeme
      elseif type(item) ~= "table" then
        output[#output + 1] = encode_scalar(item, null)
      elseif is_list(item) then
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
end
return M
