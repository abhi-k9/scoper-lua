-- Interactive snapshot. Keep disk discovery and rule explanations off the
-- statusline path. Every action runs back in the originating editor window.
local UI = require("scoper.ui")
local Scope = require("scoper.scope")
local M = {}

local function choose_database(scoper, root, valid)
  local opts = scoper.config.compilation_database or {}
  -- A manual override masks normal discovery. List the other builds here
  -- without clearing that override, running a resolver or writing any state.
  local selection = require("scoper.database").resolve(root, { candidates = opts.candidates })
  local paths = vim.deepcopy(selection.matches or {})
  local count = #paths
  paths[count + 1] = "Automatic / configured selection"
  paths[count + 2] = "Enter a directory or JSON file…"
  UI.pick_one(paths, { prompt = "Compilation database" }, function(choice, index)
    if not valid() then return end
    if index == count + 2 then
      UI.input("Database path (relative to project): ", "", function(path)
        if valid() then scoper.select_database(path) end
      end)
    elseif index == count + 1 then
      scoper.select_database(nil)
    else
      scoper.select_database(choice)
    end
  end)
end

function M.show(scoper, snapshot, valid)
  local scope = snapshot.definition
  if not scope then return end
  local lines = {
    "Active scope:  " .. snapshot.scope .. (snapshot.enabled and "  [on]" or "  [off]"),
    "Project: " .. snapshot.root,
    "s switch   a add   d remove   e exclude   t toggle",
    "b build    i compile info   r refresh   f find   g grep   q close",
    "",
  }
  local function add(text)
    lines[#lines + 1] = text
  end
  local actions = {
    i = function()
      require("scoper.inspection_view").open()
    end,
    s = scoper.use,
    a = scoper.add,
    d = scoper.remove,
    e = scoper.exclude,
    t = scoper.toggle,
    r = scoper.show,
    f = scoper.find,
    g = scoper.grep,
    b = function()
      choose_database(scoper, snapshot.root, valid)
    end,
  }
  local file = vim.api.nvim_buf_get_name(0)
  if file ~= "" and vim.bo.buftype == "" then add(Scope.describe(scoper.explain(file))) end
  add(
    ("Revision: %d   Persistence: %s"):format(
      snapshot.revision,
      snapshot.unsaved and "UNSAVED" or snapshot.result.reason or "new"
    )
  )
  if snapshot.result.error then add(snapshot.result.error) end
  if snapshot.unsaved then add("Keep a copy before :ScoperReload! (discards edits).") end
  local config = scoper.project_config_status
  if config and config.error then add(config.error .. " — fix and run :ScoperConfigReload") end

  local status = snapshot.lsp or require("scoper.pipeline").status()
  local selection = status.selection or {}
  add("Database: " .. (selection.path or selection.requested or selection.reason or "none"))
  add(("LSP: %s · %s · %s"):format(status.mode, status.freshness, status.reason))
  if status.kept then add(("Compilation entries: %d of %d"):format(status.kept, status.total)) end
  if selection.ambiguous or selection.requested and not selection.path then
    add("Press b to choose a build or :ScoperDatabase! to reset.")
  end
  local restart = status.restart
  if restart then
    add("clangd restart: " .. restart.state)
    for _, client in ipairs(restart.clients) do
      local phase = client.exited and "process exited"
        or client.exit_sent and "exit sent"
        or client.acknowledged and "shutdown acknowledged"
        or "shutdown requested"
      add(
        ("  #%d · %s · %s"):format(
          client.id,
          phase,
          client.registered and "registered" or "removed"
        )
      )
    end
    if restart.attached and #restart.attached > 0 then
      add("Last attachment: #" .. table.concat(restart.attached, ", #"))
    end
    if restart.state == "stalled" then
      add("Waiting for exit. Check :checkhealth vim.lsp before retrying :ScoperLspReload.")
    end
  end
  local worker = status.worker
  if worker then
    add(("Worker: %s (%d ms)"):format(worker.outcome, worker.ms))
    if worker.outcome == "running" then
      add("x cancel preparation")
      actions.x = function()
        require("scoper.lsp").cancel_preparation()
      end
    end
  end
  if status.startup and status.startup.reason then add(status.startup.reason) end
  if
    status.freshness == "stale"
    or status.reason == "invalid_database"
    or status.reason == "worker_failed"
  then
    if status.info and not status.dir then add(status.info) end
    add("Check the build output and retry with :ScoperLspReload.")
  end
  for _, kind in ipairs({ "include", "exclude" }) do
    local entries = scope[kind]
    add("")
    add(("%s (%d):"):format(kind == "include" and "Include" or "Exclude", #entries))
    if #entries == 0 then
      add(kind == "include" and "  (all paths; exclusions still apply when enabled)" or "  (none)")
    end
    for _, entry in ipairs(entries) do
      add("  " .. entry)
    end
  end
  UI.show_lines(lines, "Scoper — " .. snapshot.scope, function(key)
    if key == "r" or valid() then actions[key]() end
  end, vim.tbl_keys(actions))
end

return M
