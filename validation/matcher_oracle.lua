vim.opt.runtimepath:prepend(arg[1])
local requests = vim.json.decode(table.concat(vim.fn.readfile(arg[2]), "\n"))
local scope = require("scoper.scope")
local answers = {}
for i, request in ipairs(requests) do
  local input = request.input
  local query = scope.query(input.snapshot.definition, request.project_root, input.snapshot.enabled)
  if request.op == "scope.match" then
    local matches = {}
    for j, candidate in ipairs(input.paths) do
      matches[j] = query.matches(candidate)
    end
    answers[i] = { matches = matches }
  else
    answers[i] = {
      roots = query.roots or vim.NIL,
      restricted = query.restricted,
      excludes = query.excludes,
      missing = query.missing,
    }
  end
end
io.write(vim.json.encode(answers))
