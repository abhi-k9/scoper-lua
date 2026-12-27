-- lua/scoper/init.lua
--
-- Scoper — scope searches to directories, files or globs, and optionally
-- select/filter clangd's compilation database. The main public API lives here;
-- the state/scope guides document the supported lower-level interfaces.
--
-- USAGE
--   require("scoper").setup({
--     lsp = { mode = "filtered" }, -- auto-refresh an immutable scoped database
--   })
--
-- See plugin/scoper.lua for the user commands registered automatically.

local M = {}

-- Lazy-require sub-modules so `require("scoper")` is cheap; the heavy bits
-- only load when the user actually invokes a command.
-- stylua: ignore start
local function State() return require("scoper.state") end
local function UI()    return require("scoper.ui") end
local function LSP()   return require("scoper.lsp") end
local function Pick()  return require("scoper.pickers") end
-- stylua: ignore end

local function same_context(context, scope_sensitive)
  local current = State().context()
  if
    current.root == context.root
    and (
      not scope_sensitive
      or (current.scope == context.scope and current.revision == context.revision)
    )
  then
    return true
  end
  vim.notify(
    "Scoper: project or scope changed while selecting; operation cancelled",
    vim.log.levels.WARN
  )
  return false
end

-- ---------------------------------------------------------------------------
-- Configuration
-- ---------------------------------------------------------------------------
local defaults = {
  project = {},
  project_config = { enabled = true, overrides = {} },
  compilation_database = {},
  picker = "auto",
  -- LSP integration (opt-in).
  lsp = {
    extra_args = {},
    query_drivers = {},
    startup = "fallback",
    watch = true,
    debounce_ms = 500,
    clangd = false, -- legacy automatic filtered integration; source database stays intact
    -- Base flags scoper launches clangd with (it prepends its own
    -- --compile-commands-dir on top when applicable). These defaults
    -- are reasonable, but they're OPINIONS, not requirements of the
    -- plugin — override the whole list in setup() if your project
    -- wants different tidy/completion behaviour.
    clangd_args = {
      "--background-index",
      "--clang-tidy",
      "--completion-style=detailed",
      "--header-insertion=iwyu",
    },
  },
  -- Exclude patterns every new scope starts with, including the "default"
  -- scope of a project without saved scopes. Empty here because people
  -- disagree about defaults (some want node_modules ignored, some need to
  -- search it). Set in your setup() call if you like.
  default_excludes = {},
}

M.config = vim.deepcopy(defaults)

local merge = require("scoper.project_config").merge

local base_options = {}
local project_documents = {}

-- 'autochdir' can change even getcwd(-1, -1). Remember the manual
-- directory separately so an automatic buffer switch never becomes a project.
local observed_cwd, automatic_cwd
local changing = false
local function transition(fn, ...)
  -- Keep the guard through delivery of ScoperChanged and LSP callbacks.
  -- Never leave observation disabled after a user resolver throws.
  changing = true
  local ok, a, b = pcall(fn, ...)
  changing = false
  if not ok then error(a, 0) end
  return a, b
end

local function dispose_inspection()
  local panel = package.loaded["scoper.inspection_view"]
  if panel then panel.close() end
  local client = package.loaded["scoper.inspection_client"]
  if client then client.dispose() end
end

local function detach(reconfiguring)
  dispose_inspection()
  local previous = package.loaded["scoper.lsp"]
  if previous then
    if previous.dispose then
      previous.dispose(reconfiguring)
    else
      previous.detach_auto()
    end
  end
end

local function setup(opts, cwd, root, document)
  assert(opts == nil or type(opts) == "table", "Scoper setup options must be a table")
  local Project = require("scoper.project_config")
  local user, user_err = Project.user()
  if not user then vim.notify("Scoper user config: " .. tostring(user_err), vim.log.levels.WARN) end
  local base = merge(merge(vim.deepcopy(defaults), (user or {}).settings or {}), opts or {})
  Project.validate({ version = 1, settings = base.project_config.overrides })
  local resolver = base.project and base.project.root
  root = root or require("scoper.session").resolve_root(resolver, cwd)
  State().configure_project(resolver)
  base_options = vim.deepcopy(opts or {})
  local key = require("scoper.path").project_key(root)
  local err
  if base.project_config.enabled == false then
    document = {}
  elseif document == nil then
    document, err = Project.read(root)
    if not document then
      vim.notify("Scoper project config: " .. tostring(err), vim.log.levels.WARN)
      document = project_documents[key] or {}
    end
  end
  if not err and base.project_config.enabled ~= false then
    project_documents[key] = next(document) and vim.deepcopy(document) or nil
  end
  M.project_config_status = { path = Project.path(root), error = err }
  local effective = merge(merge(base, document.settings or {}), (user or {}).overrides or {})
  M.config = merge(effective, base.project_config.overrides or {})
  State().default_excludes = vim.deepcopy(M.config.default_excludes or {})
  State().project_defaults = vim.deepcopy(document)
  detach(true)
  local outcome = State().initialize(root)
  -- Remember the input, not the cwd after user callbacks. A nested :cd
  -- remains visible on the next observation even if its event was suppressed.
  observed_cwd = cwd
  if M.config.lsp and (M.config.lsp.clangd or M.config.lsp.mode) then
    local ok, lsp_err = pcall(function()
      if LSP().configure then
        LSP().configure()
      elseif M.config.lsp.clangd then
        LSP().attach_auto()
        LSP().apply_initial()
      end
    end)
    if not ok then
      vim.notify("Scoper LSP: initial config failed: " .. tostring(lsp_err), vim.log.levels.WARN)
    end
  end
  return outcome
end

local function project_cwd()
  local cwd = vim.fn.getcwd(-1, -1)
  if cwd == automatic_cwd then return observed_cwd end
  automatic_cwd = nil
  return cwd
end

local function reconcile(cwd)
  local Path = require("scoper.path")
  local state = State()
  local resolved = state.resolve_root(cwd)
  if Path.project_key(resolved) ~= state.project_key() then
    return setup(base_options, cwd, resolved)
  end
  observed_cwd = cwd
end

local function observe(event)
  if changing or not observed_cwd or vim.in_fast_event() then return end
  -- Neovim can promote :lcd/:tcd to :cd without firing DirChanged. Compare
  -- raw global strings on access and at idle. Only a change needs a resolver.
  if event and event.event == "DirChanged" then
    if event.match == "auto" then
      automatic_cwd = vim.fn.getcwd(-1, -1)
      return
    end
    if event.match == "global" then automatic_cwd = nil end
  end
  local cwd = project_cwd()
  if observed_cwd == cwd then return end
  transition(reconcile, cwd)
  -- A ScoperChanged handler may itself change cwd with events suppressed.
  -- Allow one follow-up, but never recurse through a pair of fighting hooks.
  cwd = project_cwd()
  if cwd ~= observed_cwd then transition(reconcile, cwd) end
end

local function subscribe()
  State()._set_project_observer(observe)
  local group = vim.api.nvim_create_augroup("scoper_dir", { clear = true })
  vim.api.nvim_create_autocmd({ "DirChanged", "SafeState" }, {
    group = group,
    callback = observe,
  })
end

function M.setup(opts)
  if changing then return M.snapshot() end
  transition(setup, opts, project_cwd())
  subscribe()
  return M.status_snapshot()
end

-- Stop following the editor without throwing away the session or its overlays.
function M.dispose()
  if changing then return end
  if not observed_cwd then return dispose_inspection() end
  observed_cwd, automatic_cwd = nil, nil
  State()._set_project_observer(nil)
  pcall(vim.api.nvim_del_augroup_by_name, "scoper_dir")
  transition(detach)
end

local function reload_project_config(apply_scopes)
  local cwd = project_cwd()
  if (M.config.project_config or {}).enabled == false then
    return false, "project configuration is disabled"
  end
  local Project = require("scoper.project_config")
  local root = State().resolve_root(cwd)
  local document, err = Project.read(root)
  if not document then
    M.project_config_status = { path = Project.path(root), error = err }
    return false, err
  end
  -- Refusing an import must leave the running picker, database and LSP
  -- configuration intact, including an overlay saved on a previous visit.
  if apply_scopes and State().has_unsaved(root) then
    return false, "save or recover unsaved scope changes before importing"
  end
  setup(base_options, cwd, root, document)
  subscribe()
  if apply_scopes then
    local result = State().apply_project_defaults()
    if not result.applied or not result.persisted then
      return false, result.error or result.reason
    end
  end
  -- setup updates the future command; explicitly refresh active managed clients.
  local integration = package.loaded["scoper.lsp"]
  if
    integration
    and integration.reload_clangd
    and M.config.lsp.mode ~= "disabled"
    and M.config.lsp.mode ~= "native"
    and (M.config.lsp.mode or M.config.lsp.clangd)
  then
    integration.reload_clangd({ auto = true })
  end
  return true
end

function M.reload_project_config(apply_scopes)
  if changing then return false, "project change in progress" end
  return transition(reload_project_config, apply_scopes)
end

function M.export_project_config(overwrite)
  State().context() -- incorporate other editors' saved scope changes first
  local config = M.config
  local settings = {
    default_excludes = vim.deepcopy(config.default_excludes),
    picker = config.picker,
    compilation_database = vim.empty_dict(),
    lsp = vim.empty_dict(),
  }
  for _, key in ipairs({ "path", "candidates" }) do
    settings.compilation_database[key] = vim.deepcopy(config.compilation_database[key])
  end
  if State().database() then
    settings.compilation_database.path =
      require("scoper.path").relative(State().database(), State().root())
  end
  for _, key in ipairs({
    "mode",
    "startup",
    "watch",
    "debounce_ms",
    "prepare_timeout_ms",
    "shutdown_timeout_ms",
    "exit_timeout_ms",
  }) do
    settings.lsp[key] = config.lsp[key]
  end
  if settings.lsp.mode == nil and config.lsp.clangd then settings.lsp.mode = "filtered" end
  return require("scoper.project_config").export_session(State(), settings, overwrite)
end

function M.patch(opts)
  return M.setup(merge(vim.deepcopy(base_options), opts or {}))
end

function M.snapshot()
  return State().snapshot()
end

-- Only cached values. Safe for statusline evaluation and before setup.
function M.build_status()
  local state = package.loaded["scoper.state"]
  local saved, resolved
  if state then
    saved, resolved = state.build_selection()
  end
  local lsp = M.config.lsp or {}
  local database = resolved or saved or (M.config.compilation_database or {}).path
  local label
  if type(database) == "string" then
    local dir = database:gsub("[/\\]compile_commands%.json$", ""):gsub("[/\\]+$", "")
    label = dir:match("[^/\\]+$")
  end
  return {
    database = database,
    label = label or "auto",
    resolved = resolved,
    mode = lsp.mode or "filtered",
    manual = not lsp.mode and not lsp.clangd,
  }
end

function M.compile_info(path, callback)
  return require("scoper.inspector").request(path, callback)
end

function M.status_snapshot()
  local status = State().snapshot()
  local integration = package.loaded["scoper.lsp"]
  if integration and integration.status then status.lsp = integration.status() end
  return status
end

local function reload(opts)
  local state = State()
  if observed_cwd then
    -- Explicit reload also observes resolvers driven by external state. A
    -- switch has already read the target store. Do not publish a second load
    -- event, or discard edits made by a listener during that first event.
    local switched = reconcile(project_cwd())
    if switched then
      if not state.snapshot().unsaved then return switched end
      -- A bang given for the old root cannot consent to losing an unseen
      -- overlay on the new one. Require a second explicit reload there.
      return state.reload()
    end
  end
  return state.reload(opts)
end

function M.reload(opts)
  if changing then
    return {
      applied = false,
      persisted = false,
      reason = "busy",
      error = "project change in progress",
    }
  end
  local result = transition(reload, opts)
  if not result.applied then vim.notify("Scoper: " .. result.error, vim.log.levels.WARN) end
  return result
end

function M.select_database(path)
  return State().set_database(path)
end

-- ---------------------------------------------------------------------------
-- Public API — thin wrappers around state.lua with notifications.
-- ---------------------------------------------------------------------------

function M.add(paths)
  if not paths or (type(paths) == "table" and #paths == 0) then
    local context = State().context()
    UI().pick_dirs(function(picked)
      if #picked > 0 and same_context(context, true) then M.add(picked) end
    end)
    return
  end
  local n, missing, result = State().add_paths(paths)
  vim.notify(("Scoper: added %d path(s) to %q"):format(n, State().active_name()))
  if #missing > 0 then
    vim.notify(
      "Scoper: not an existing path (added anyway): " .. table.concat(missing, ", "),
      vim.log.levels.WARN
    )
  end
  return result
end

function M.remove(paths)
  if not paths or (type(paths) == "table" and #paths == 0) then
    local context = State().context()
    local scope = State().active_scope()
    if not scope or #scope.include == 0 then
      vim.notify("Scoper: active scope is empty", vim.log.levels.WARN)
      return
    end
    UI().pick_many(scope.include, { prompt = "Remove from scope" }, function(picked)
      if #picked > 0 and same_context(context, true) then M.remove(picked) end
    end)
    return
  end
  local n, result = State().remove_paths(paths)
  vim.notify(("Scoper: removed %d path(s) from %q"):format(n, State().active_name()))
  return result
end

function M.exclude(patterns)
  if not patterns or (type(patterns) == "table" and #patterns == 0) then
    local context = State().context()
    UI().input("Exclude glob (e.g. **/node_modules/**): ", "", function(p)
      if same_context(context, true) then M.exclude({ p }) end
    end)
    return
  end
  local n, invalid, result = State().add_excludes(patterns)
  vim.notify(("Scoper: added %d exclude(s) to %q"):format(n, State().active_name()))
  if #invalid > 0 then
    vim.notify(
      "Scoper: not a valid glob (not added): " .. table.concat(invalid, ", "),
      vim.log.levels.WARN
    )
  end
  return result
end

-- Remove exclude pattern(s). No args → multi-select picker over the
-- active scope's excludes.
function M.remove_exclude(patterns)
  if not patterns or (type(patterns) == "table" and #patterns == 0) then
    local context = State().context()
    local scope = State().active_scope()
    if not scope or #scope.exclude == 0 then
      vim.notify("Scoper: active scope has no excludes", vim.log.levels.WARN)
      return
    end
    UI().pick_many(scope.exclude, { prompt = "Remove exclude(s)" }, function(picked)
      if #picked > 0 and same_context(context, true) then M.remove_exclude(picked) end
    end)
    return
  end
  if type(patterns) == "string" then patterns = { patterns } end
  local n, result = State().remove_excludes(patterns)
  vim.notify(("Scoper: removed %d exclude(s) from %q"):format(n, State().active_name()))
  return result
end

function M.clear()
  local result = State().clear_active()
  vim.notify(("Scoper: cleared scope %q"):format(State().active_name()))
  return result
end

-- Show the active scope's contents in a floating panel.
function M.show()
  local context = State().context()
  require("scoper.panel").show(M, M.status_snapshot(), function()
    return same_context(context, true)
  end)
end

function M.new(name)
  if not name or name == "" then
    local context = State().context()
    UI().input("New scope name: ", "", function(n)
      if same_context(context, false) then M.new(n) end
    end)
    return
  end
  local ok, err, result = State().new_scope(name)
  if not ok then
    vim.notify("Scoper: " .. err, vim.log.levels.ERROR)
  else
    vim.notify(("Scoper: created and switched to %q"):format(name))
  end
  return result
end

function M.use(name)
  if not name or name == "" then
    local context = State().context()
    UI().pick_one(State().scope_names(), {
      prompt = "Switch to scope:",
      format_item = function(item)
        local scope = State().scope(item)
        if not scope then return item end
        return ("%s%s  (%d include, %d exclude)"):format(
          item == context.scope and "→ " or "  ",
          item,
          #scope.include,
          #scope.exclude
        )
      end,
    }, function(choice)
      if same_context(context, false) then M.use(choice) end
    end)
    return
  end
  local ok, err, result = State().set_active(name)
  if not ok then
    vim.notify("Scoper: " .. err, vim.log.levels.ERROR)
  else
    vim.notify(("Scoper: active scope → %q"):format(name))
  end
  return result
end

function M.delete(names)
  -- Normalize: nil / empty list → picker. String → singleton list.
  -- Same shape as M.add and M.remove (the dispatcher already converts
  -- the no-arg case to nil, so an empty-string slipping through here
  -- would be a programming error; we don't special-case it).
  if not names or (type(names) == "table" and #names == 0) then
    local context = State().context()
    UI().pick_many(State().scope_names(), { prompt = "Delete scope(s)" }, function(picked)
      if #picked > 0 and same_context(context, true) then M.delete(picked) end
    end)
    return
  end
  if type(names) == "string" then names = { names } end

  -- Loop over the list, collecting successes and failures separately
  -- so a single bad name (e.g. typo, or the "last scope" guard tripping
  -- partway through) doesn't suppress reporting of the ones that did
  -- delete. delete_scope's own guard against deleting the final scope
  -- still fires per-iteration, so :ScoperDelete a b c d (where these
  -- are ALL the scopes) will delete the first three and report the
  -- fourth as "cannot delete the last scope".
  local project = State().root()
  local deleted, errors, outcomes = {}, {}, {}
  for _, name in ipairs(names) do
    local ok, err, result
    if State().root() == project then
      ok, err, result = State().delete_scope(name)
    else
      err = "project changed during deletion"
      result = { applied = false, persisted = false, reason = "project_changed", error = err }
    end
    outcomes[#outcomes + 1] = { name = name, result = result }
    if ok then
      table.insert(deleted, name)
    else
      table.insert(errors, ("%s (%s)"):format(name, err))
    end
  end

  if #deleted > 0 then
    vim.notify(("Scoper: deleted %d scope(s): %s"):format(#deleted, table.concat(deleted, ", ")))
  end
  if #errors > 0 then
    vim.notify("Scoper: could not delete " .. table.concat(errors, "; "), vim.log.levels.ERROR)
  end
  return { deleted = deleted, errors = errors, outcomes = outcomes }
end

-- Show a panel listing every scope with member counts.
function M.scopes()
  local lines = { "Scopes:" }
  for _, name in ipairs(State().scope_names()) do
    local marker = name == State().active_name() and "→ " or "  "
    local sc = State().scope(name)
    table.insert(
      lines,
      ("%s%s  (%d include, %d exclude)"):format(marker, name, #sc.include, #sc.exclude)
    )
  end
  table.insert(lines, "")
  table.insert(lines, "Use :ScoperUse <name> to switch.")
  UI().show_lines(lines, "Scoper — all scopes")
end

function M.toggle()
  local result = State().toggle()
  vim.notify(("Scoper: %s"):format(State().is_enabled() and "ON" or "OFF"))
  return result
end

function M.status()
  local sc = State().active_scope()
  vim.notify(
    ("Scoper: %s · scope=%q · %d include · %d exclude"):format(
      State().is_enabled() and "ON" or "OFF",
      State().active_name(),
      sc and #sc.include or 0,
      sc and #sc.exclude or 0
    )
  )
end

-- ---------------------------------------------------------------------------
-- Lualine component. Add to your sections to show scope at a glance:
--   lualine_x = { require("scoper").lualine, ... }
-- ---------------------------------------------------------------------------
function M.lualine()
  if not State().is_enabled() then return "" end
  return ("◎ %s"):format(State().active_name())
end

-- ---------------------------------------------------------------------------
-- Pickers (delegate)
-- ---------------------------------------------------------------------------
-- stylua: ignore start
function M.find()    Pick().find() end
function M.grep(q)   Pick().grep(q) end
function M.replace() Pick().replace() end
-- stylua: ignore end
function M.toggle_picker()
  Pick().toggle_picker()
end

-- ---------------------------------------------------------------------------
-- LSP (delegate)
-- ---------------------------------------------------------------------------
function M.lsp_reload()
  observe()
  LSP().reload_clangd()
end
function M.clangd_cmd(extra)
  observe()
  return LSP().clangd_cmd(extra)
end

-- Predicate: useful for plugins that want to check scope themselves. The
-- optional `cwd` is what relative paths and includes resolve against
-- (default: the project root). Each call prepares the scope again; to
-- test many paths, get a matcher once and call it per path.
function M.is_in_scope(path, cwd)
  return State().is_in_scope(path, cwd)
end

-- Explain a single decision against the same in-memory state as is_in_scope.
function M.explain(path, cwd)
  local state = State()
  return require("scoper.scope").explain(
    state.active_scope(),
    cwd or state.root(),
    path,
    state.is_enabled()
  )
end

-- fn(path) → bool for the active scope as it is now.
function M.matcher(cwd)
  return State().matcher(cwd)
end

-- Captured conservative directory exclusion predicate for explorer adapters.
function M.excluded_directory_matcher(cwd)
  local snapshot = State().snapshot()
  return require("scoper.scope").excluded_directory_matcher(
    snapshot.definition,
    cwd or snapshot.root,
    snapshot.enabled
  )
end

return M
