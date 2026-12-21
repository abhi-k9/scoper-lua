local M = {}
local fields = {
  ["scope.create"] = "name",
  ["scope.show"] = "name?",
  ["scope.select"] = "name",
  ["scope.delete"] = "name",
  ["include.add"] = "paths+",
  ["include.remove"] = "paths+",
  ["exclude.add"] = "paths+",
  ["exclude.remove"] = "paths+",
  ["database.select"] = "path",
  ["scope.match"] = "paths+",
  ["compile-info"] = "path",
  ["scope.explain"] = "path",
  ["grep"] = "pattern",
  ["completion"] = "shell",
}
local operations =
  [[project.info status doctor scope.list scope.show scope.create scope.select scope.delete scope.enable scope.disable scope.toggle include.add include.remove include.list include.clear exclude.add exclude.remove exclude.list files grep database.list database.current database.select database.clear database.prepare compile-info lsp.info lsp.clangd-config config.show config.export state.migrate cache.info scope.match scope.query scope.explain completion]]
M.operations = {}
for op in operations:gmatch("%S+") do
  M.operations[op] = true
end
M.usage = [[Usage: scoper [--project-root PATH] [--state-dir DIR] COMMAND [--json]
  project info | status | doctor [--to DIR]
  scope list|show|create|select|delete|enable|disable|toggle|match|query
  scope explain PATH | scope match PATH... | scope toggle --if-version TOKEN
  include add|remove|list|clear | exclude add|remove|list
  files [--scope NAME] [--null|--jsonl] | grep [--scope NAME] [-F] -e PATTERN [--jsonl]
  compile-info PATH
  database list|current|select|clear|prepare [--fallback] | lsp info|clangd-config [--fallback]
  config show|export [--overwrite] | cache info | state migrate --from DIR [--to DIR] [--dry-run|--rollback]
  completion bash|zsh|fish|powershell | version [--json] | api --protocol 1

Use -- before paths beginning with a dash. Quote globs to prevent shell expansion.
Read status --json for the version token before a conditional write.
To choose a build, run database list, database select build/debug, then database prepare.
Use doctor to check state recovery and ripgrep availability.
]]
local values = {
  ["--project-root"] = "root",
  ["--state-dir"] = "state_dir",
  ["--if-version"] = "version",
  ["--from"] = "from",
  ["--scope"] = "scope",
  ["--to"] = "to",
  ["-e"] = "pattern",
}
local flags = {
  ["--fallback"] = "fallback",
  ["--dry-run"] = "dry_run",
  ["--rollback"] = "rollback",
  ["--overwrite"] = "overwrite",
  ["-F"] = "literal",
}
-- On a parse error a format flag can follow the offending argument.
-- Skip option values, which may themselves be "--", "--json" or "--jsonl".
function M.error_format(args)
  local i = 1
  while i <= #args do
    local arg = args[i]
    if arg == "--" then break end
    if arg == "--json" or arg == "--jsonl" then return arg:sub(3) end
    i = i + (values[arg] and 2 or 1)
  end
end

function M.parse(args, fail)
  local options, input, words = {}, {}, {}
  local literal, i = false, 1
  while i <= #args do
    local arg = args[i]
    if literal then
      words[#words + 1] = arg
    elseif arg == "--" then
      literal = true
    elseif arg == "--json" or arg == "--jsonl" or arg == "--null" then
      if options.format then fail("select one output format") end
      options.format = arg:sub(3)
    elseif values[arg] then
      i = i + 1
      if not args[i] then fail("missing value for " .. arg) end
      local key = values[arg]
      local target = (key == "scope" or key == "from" or key == "to" or key == "pattern") and input
        or options
      if target[key] then fail("duplicate " .. arg) end
      target[key] = args[i]
    elseif flags[arg] then
      input[flags[arg]] = true
    elseif arg:sub(1, 1) == "-" then
      fail("unknown option " .. arg)
    else
      words[#words + 1] = arg
    end
    i = i + 1
  end
  local op = table.remove(words, 1) or "help"
  if not M.operations[op] and op ~= "version" and op ~= "help" then
    op = op .. "." .. (table.remove(words, 1) or "")
  end
  if not M.operations[op] and op ~= "version" and op ~= "help" then
    fail("unknown command: " .. op .. ". Run scoper --help for commands.", "usage")
  end
  local field = fields[op]
  if field == "paths+" then
    if #words == 0 then fail("supply at least one path") end
    input.paths = words
  elseif field and not input.pattern then
    local optional = field:sub(-1) == "?"
    field = field:gsub("%?$", "")
    if #words > 1 or not optional and #words ~= 1 then fail("expected " .. field) end
    input[field] = words[1]
  elseif #words ~= 0 then
    fail("unexpected operands")
  end
  if
    (options.format == "null" and op ~= "files")
    or (options.format == "jsonl" and op ~= "files" and op ~= "grep")
  then
    fail("unsupported output format")
  end
  return op, input, options
end
return M
