-- plugin/scoper.lua
--
-- User-command registration. This file runs once at startup (Neovim sources
-- everything under plugin/ automatically). We keep it small: just glue from
-- :ScoperFoo to require("scoper").foo(...). The heavy modules are still
-- lazy-required from inside scoper/init.lua.

if vim.g.loaded_scoper == 1 then return end

local function cmd(name, fn, opts)
  vim.api.nvim_create_user_command(name, fn, opts or {})
end

-- Helper for the "zero arguments OR whitespace-separated list" dispatcher
-- pattern used by :ScoperAdd / :ScoperRemove / :ScoperDelete. Lives in
-- scoper.util so it's importable for tests (a local function in this
-- plugin file would be invisible to require).
local split_args = require("scoper.util").split_args
vim.g.loaded_scoper = 1

-- The candidates that start with the word being completed. Neovim doesn't
-- filter what a Lua completion function returns.
local function starting_with(lead, list)
  return vim.tbl_filter(function(s)
    return vim.startswith(s, lead)
  end, list)
end

-- ---------------------------------------------------------------------------
-- Scope membership
-- ---------------------------------------------------------------------------
cmd("ScoperAdd", function(args)
  require("scoper").add(split_args(args.args))
end, {
  nargs = "*",
  complete = function(lead)
    return require("scoper.ui").complete_path(lead, "file")
  end,
  desc = "Add paths or globs to active scope",
})

cmd("ScoperRemove", function(args)
  require("scoper").remove(split_args(args.args))
end, {
  nargs = "*",
  -- Complete from the scope's own entries (escaped like dir completion,
  -- which is also how the word being completed arrives), not from the
  -- filesystem: only those can be removed.
  complete = function(lead)
    local scope = require("scoper.state").active_scope()
    local escaped = vim.tbl_map(function(p)
      return (p:gsub("%s", "\\%0"))
    end, scope and scope.include or {})
    return starting_with(lead, escaped)
  end,
  desc = "Remove one or more paths from active scope",
})

cmd("ScoperExclude", function(args)
  local s = require("scoper")
  if args.args == "" then
    s.exclude()
  else
    s.exclude({ args.args }) -- excludes are glob patterns, not split
  end
end, { nargs = "*", desc = "Add an exclude glob to active scope" })

cmd("ScoperRemoveExclude", function(args)
  local s = require("scoper")
  if args.args == "" then
    s.remove_exclude()
  else
    s.remove_exclude({ args.args }) -- symmetric with :ScoperExclude: the
    -- whole arg string is ONE glob, not split
  end
end, {
  nargs = "?",
  complete = function(lead, line, cursor)
    local scope = require("scoper.state").active_scope()
    -- Vim replaces only the last word, but the stored pattern can span words.
    -- Append a marker so parsing also preserves a trailing space.
    local ok, parsed = pcall(vim.api.nvim_parse_cmd, line:sub(1, cursor) .. "_", {})
    local typed = ok
        and parsed.cmd == "ScoperRemoveExclude"
        and parsed.args[1]
        and parsed.args[1]:sub(1, -2)
      or lead
    local prefix = #typed - #lead
    return vim.tbl_map(function(pattern)
      return pattern:sub(prefix + 1)
    end, starting_with(typed, scope and scope.exclude or {}))
  end,
  desc = "Remove an exclude glob from active scope (no arg → picker)",
})

cmd("ScoperClear", function()
  require("scoper").clear()
end, { desc = "Empty the active scope (keep excludes)" })

cmd(
  "ScoperExplain",
  function(args)
    local path = args.args ~= "" and args.args:gsub("\\ ", " ") or vim.api.nvim_buf_get_name(0)
    if path == "" then
      vim.notify("Scoper: supply a path for an unnamed buffer", vim.log.levels.WARN)
      return
    end
    local decision = require("scoper").explain(path)
    local reasons = {
      disabled = "scope disabled",
      default = "no include restriction",
      no_include = "no matching include",
    }
    local detail = decision.include and ("include " .. decision.include)
      or reasons[decision.reason]
      or "no include restriction"
    if decision.exclude then detail = detail .. ", exclude " .. decision.exclude end
    vim.notify(
      ("%s %s (%s)"):format(decision.matched and "In scope" or "Out of scope", path, detail)
    )
  end,
  {
    nargs = "?",
    complete = "file",
    desc = "Explain scope membership for a path or the current buffer",
  }
)

cmd("ScoperShow", function()
  require("scoper").show()
end, { desc = "Show active scope's includes and excludes" })

-- ---------------------------------------------------------------------------
-- Scope management
-- ---------------------------------------------------------------------------
cmd("ScoperNew", function(args)
  require("scoper").new(args.args ~= "" and args.args or nil)
end, { nargs = "?", desc = "Create a new scope and switch to it" })

cmd("ScoperUse", function(args)
  require("scoper").use(args.args ~= "" and args.args or nil)
end, {
  nargs = "?",
  complete = function(lead)
    return starting_with(lead, require("scoper.state").scope_names())
  end,
  desc = "Switch to a scope (no arg → picker)",
})

cmd("ScoperDelete", function(args)
  require("scoper").delete(split_args(args.args))
end, {
  nargs = "*",
  complete = function(lead)
    return starting_with(lead, require("scoper.state").scope_names())
  end,
  desc = "Delete one or more scopes",
})

cmd("ScoperScopes", function()
  require("scoper").scopes()
end, { desc = "List all scopes for this project" })

-- ---------------------------------------------------------------------------
-- Toggle / status
-- ---------------------------------------------------------------------------
cmd("ScoperToggle", function()
  require("scoper").toggle()
end, { desc = "Toggle scoping on/off" })

cmd("ScoperStatus", function()
  require("scoper").status()
end, { desc = "Print current scope status" })

-- ---------------------------------------------------------------------------
-- Scope-aware pickers
-- ---------------------------------------------------------------------------
cmd("ScoperFind", function()
  require("scoper").find()
end, { desc = "Find files within active scope" })

cmd("ScoperGrep", function(args)
  require("scoper").grep(args.args ~= "" and args.args or nil)
end, { nargs = "*", desc = "Live-grep within active scope" })

cmd("ScoperReplace", function()
  require("scoper").replace()
end, { desc = "Open unscoped grug-far (refuses restricted scopes)" })

cmd("ScoperTogglePicker", function()
  require("scoper").toggle_picker()
end, { desc = "Switch picker backend (fzf-lua ↔ telescope)" })

-- ---------------------------------------------------------------------------
-- LSP integration
-- ---------------------------------------------------------------------------
cmd("ScoperLspReload", function()
  require("scoper").lsp_reload()
end, { desc = "Reconfigure clangd for current scope and restart" })

cmd("ScoperReload", function(args)
  require("scoper").reload({ force = args.bang })
end, { bang = true, desc = "Reload saved scope state; ! discards unsaved local changes" })

cmd("ScoperDatabase", function(args)
  if args.bang then
    require("scoper").select_database(nil)
  elseif args.args ~= "" then
    -- Custom completion receives the raw Ex argument. Preserve native filename expansion.
    require("scoper").select_database(vim.fn.expandcmd(args.args, { errmsg = true }))
  else
    require("scoper").show()
  end
end, {
  nargs = "?",
  bang = true,
  complete = function(lead)
    return require("scoper.ui").complete_path(lead, "file", vim.fn.fnameescape)
  end,
  desc = "Select compilation database independently of scope; ! clears selection",
})

-- Project configuration is only written by this explicit export command.
cmd("ScoperConfigExport", function(args)
  local ok, err = require("scoper").export_project_config(args.bang)
  vim.notify(
    ok and "Scoper: exported .scoper.json" or ("Scoper: " .. tostring(err)),
    ok and vim.log.levels.INFO or vim.log.levels.WARN
  )
end, { bang = true, desc = "Export project settings/scopes; ! replaces existing config" })

cmd("ScoperConfigReload", function(args)
  local ok, err = require("scoper").reload_project_config(args.bang)
  vim.notify(
    ok and "Scoper: project config reloaded" or ("Scoper: " .. tostring(err)),
    ok and vim.log.levels.INFO or vim.log.levels.WARN
  )
end, { bang = true, desc = "Reload project settings; ! also applies configured scopes" })
