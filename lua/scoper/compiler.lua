-- Lexical hints for an explicitly requested compilation record. Never perform
-- shell expansion, probe an executable or follow an @file. Keep the original
-- operands even when the line cannot be interpreted safely.
local M = {}

local function split(line, windows)
  local words, word, quote, started = {}, {}, nil, false
  local function put(s)
    word[#word + 1], started = s, true
  end
  local function finish()
    if started then words[#words + 1] = table.concat(word) end
    word, started = {}, false
  end
  local i = 1
  while i <= #line do
    local c = line:sub(i, i)
    if c:find("[\r\n%z]") then return end
    if not quote and c:match("%s") then
      if started then finish() end
    elseif windows and c == "\\" then
      -- CRT convention: only backslashes immediately before " are special.
      local last = line:match("^\\+()", i)
      if line:sub(last, last) == '"' then
        local n = last - i
        put(string.rep("\\", math.floor(n / 2)))
        if n % 2 == 1 then
          put('"')
          last = last + 1
        end
      else
        put(line:sub(i, last - 1))
      end
      i = last - 1
    elseif not windows and c == "\\" and quote ~= "'" then
      local next_char = line:sub(i + 1, i + 1)
      if next_char == "" or next_char:find("[\r\n%z]") then return end
      if not quote or next_char:find('[\\"$`]') then
        put(next_char)
        i = i + 1
      else
        put(c)
      end
    elseif quote and c == quote then
      if windows and line:sub(i + 1, i + 1) == '"' then return end
      quote = nil
    elseif not quote and (c == '"' or (not windows and c == "'")) then
      quote, started = c, true
    elseif
      (not quote and c:find("[;&|<>()]"))
      or (not windows and quote ~= "'" and c:find("[$`]"))
      or (windows and (c:find("[%%!^]") or (not quote and c == "'")))
    then
      return
    else
      put(c)
    end
    i = i + 1
  end
  if quote then return end
  finish()
  return words
end

local wrappers = { ccache = true, sccache = true, distcc = true, icecc = true, gomacc = true }
local function basename(s)
  return s:lower():gsub("%.exe$", ""):match("[^/\\]+$")
end

local prefixes = {
  { "-isystem", "system_includes" },
  { "/external:I", "system_includes" },
  { "-I", "includes" },
  { "/I", "includes" },
  { "-D", "defines" },
  { "/D", "defines" },
  { "-U", "undefines" },
  { "/U", "undefines" },
  { "-std=", "standards" },
  { "--std=", "standards" },
  { "/std:", "standards" },
}
local function option(arg, msvc)
  if not msvc and arg:sub(1, 1) == "/" then return end
  if arg:match("^/INCREMENTAL") or arg:match("^/DEBUG") or arg:match("^/IMPLIB") then return end
  for _, pair in ipairs(prefixes) do
    local prefix = pair[1]
    if arg:sub(1, #prefix) == prefix then return pair[2], arg:sub(#prefix + 1) end
  end
  if arg == "-std" or arg == "--std" or arg == "/std" then return "standards", "" end
end

function M.describe(row)
  local info = {
    file = row.file,
    directory = row.directory,
    command = row.command,
    arguments = row.arguments,
    output = type(row.output) == "string" and row.output or nil,
    wrappers = {},
    defines = {},
    undefines = {},
    includes = {},
    system_includes = {},
    standards = {},
    flags = {},
    response_files = {},
    warnings = {},
  }
  local function warn(message)
    info.warnings[#info.warnings + 1] = message
  end
  -- Prefer the lossless argv form. A command string can only give hints.
  local argv = row.arguments
  if not argv then
    local executable = row.command:lower():match("^%s*([^%s]+)")
    local name = executable and basename(executable)
    local windows = name == "cl"
      or name == "clang-cl"
      or row.directory:match("^%a:[/\\]")
      or row.directory:match("^[/\\][/\\]")
      or row.command:match('^%s*"?%a:[/\\]')
      or row.command:match('^%s*"?\\\\')
    info.syntax = windows and "windows" or "posix"
    argv = split(row.command, windows)
    if not argv then
      warn("Ambiguous command syntax or expansion. See the raw command.")
      return info
    end
    info.tokens = argv
  elseif row.command then
    warn("Both forms recorded. Showing hints from arguments.")
  end
  local i = 1
  while argv[i] and wrappers[basename(argv[i])] do
    info.wrappers[i], i = argv[i], i + 1
  end
  local driver = argv[i]
  if
    not driver
    or driver == ""
    or driver:find("^[-@]")
    or driver:find("=")
    or basename(driver) == "env"
  then
    warn("Cannot identify a driver. See the recorded invocation.")
    return info
  end
  info.compiler = driver
  local name = basename(driver)
  local msvc = name == "cl" or name == "clang-cl" or name == "icl" or name == "icx-cl"
  i = i + 1
  while i <= #argv do
    local arg = argv[i]
    if arg == "--" or (msvc and arg:lower() == "/link") then break end
    local key, value = option(arg, msvc)
    if key then
      if value == "" then
        i = i + 1
        value = argv[i]
      end
      if value and value ~= "" then
        local list = info[key]
        list[#list + 1] = value
      else
        warn("Missing operand for " .. arg)
      end
    elseif arg:sub(1, 1) == "@" then
      info.response_files[#info.response_files + 1] = arg
    elseif (arg:match("^-") or (msvc and arg:match("^/"))) and arg ~= row.file then
      info.flags[#info.flags + 1] = arg
    end
    i = i + 1
  end
  if #info.response_files > 0 then warn("Response files were not read.") end
  if #info.standards > 1 then warn("Multiple standards recorded. No winner assumed.") end
  return info
end

return M
