-- Shared explicit output only. Escape control bytes even for terminal output.
local Scope = require("scoper.scope")
local M = {}
local fields = {
  { "wrappers", "Wrapper" },
  { "standards", "Standard" },
  { "defines", "Define" },
  { "undefines", "Undefine" },
  { "includes", "Include" },
  { "system_includes", "System include" },
  { "flags", "Other flag" },
  { "response_files", "Response file" },
  { "warnings", "Note" },
}
local function safe(text)
  return (text:gsub("%c", function(c)
    return ("\\x%02x"):format(c:byte())
  end))
end

function M.lines(report, selected)
  local lines = {}
  local function add(text)
    lines[#lines + 1] = safe(text)
  end
  add("Project   " .. report.root)
  add("Source    " .. report.path)
  add("Scope     " .. report.scope .. (report.enabled and " (on)" or " (off)"))
  add(Scope.describe(report.decision))
  add("Original  " .. report.database)
  add("Exact entries   " .. report.count)
  add("Scoper mode     " .. report.mode .. (report.manual and " (manual)" or ""))
  add("Preparation     " .. report.preparation)
  if report.effective_database then add("Effective       " .. report.effective_database) end
  if report.in_filtered ~= nil then
    add("Filtered membership (derived)   " .. (report.in_filtered and "present" or "absent"))
  elseif report.preparation == "pending" or report.preparation == "stale" then
    add("No current prepared object. Refresh after preparation to check membership.")
  end
  if report.count == 0 then
    add("No exact entry. clangd may infer a command from another file or use fallback flags.")
  elseif report.count > 1 then
    add("Multiple commands in database order. No preferred configuration assumed.")
  end
  add("Snapshot only. Scoper does not observe clangd's runtime command.")
  for i = selected or 1, selected or report.count do
    local entry = report.entries[i]
    if not entry then break end
    add("")
    add(("Recorded command %d of %d"):format(i, report.count))
    add("  Directory   " .. entry.directory)
    add("  File        " .. entry.file)
    if entry.output then add("  Output      " .. entry.output) end
    if entry.command then add("  Command     " .. entry.command) end
    for n, arg in ipairs(entry.arguments or {}) do
      add(("  argv[%d]   %s"):format(n - 1, arg))
    end
    add("")
    add("Interpretation hints (" .. (entry.syntax or "arguments") .. ")")
    if entry.compiler then add("  Driver   " .. entry.compiler) end
    for _, field in ipairs(fields) do
      for _, value in ipairs(entry[field[1]]) do
        add("  " .. field[2] .. "   " .. value)
      end
    end
  end
  return lines
end
return M
