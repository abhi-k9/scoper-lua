-- Shared LPeg patterns for fast UTF-8 validation and common JSON strings.
-- A Unicode escape falls through to the full decoder for surrogate handling.
return function(lpeg)
  local R, P, S = lpeg.R, lpeg.P, lpeg.S
  local non_ascii = lpeg.utfR(0x80, 0xd7ff) + lpeg.utfR(0xe000, 0x10ffff)
  -- These ASCII ranges are the bytes allowed literally inside a quoted JSON
  -- string. Control bytes below space, the quote and the backslash need escapes.
  local unescaped = R(" !", "#[", "]\127") ^ 1
  return {
    utf8 = (R("\0\127") ^ 1 + non_ascii) ^ 0 * -P(1),
    quoted = P('"') * (unescaped + non_ascii + P("\\") * S('"\\/bfnrt')) ^ 0 * '"',
  }
end
