-- Optional clangd adapter. Database preparation/worker delivery lives in pipeline.lua.
local State = require("scoper.state")
local Path = require("scoper.path")
local Pipeline = require("scoper.pipeline")
local Cdb = require("scoper.cdb")
local Clangd = require("scoper.clangd")
local M = {}
local restart_state, late_exit

-- Keep the existing clangd entry points. The pipeline owns worker state and
-- reports it through status(), even when no clangd client has started.
M.write_filtered_compile_commands = Pipeline.write_filtered_compile_commands
M._filter_async = Pipeline._filter_async

local function base_clangd_cmd()
  local cfg = require("scoper").config.lsp or {}
  local configured = cfg.cmd or M._base_cmd or { "clangd" }
  if type(configured) == "string" then configured = { configured } end
  assert(
    type(configured) == "table" and vim.islist(configured) and #configured > 0,
    "Scoper lsp.cmd must be a nonempty argv list"
  )
  local cmd = vim.deepcopy(configured)
  vim.list_extend(cmd, cfg.clangd_args or {})
  vim.list_extend(cmd, cfg.extra_args or {})
  if cfg.query_drivers and #cfg.query_drivers > 0 then
    for _, driver in ipairs(cfg.query_drivers) do
      assert(
        type(driver) == "string" and driver:match("%S") and not driver:find("[,%z]"),
        "query_drivers entries must be individual globs without commas"
      )
    end
    cmd[#cmd + 1] = "--query-driver=" .. table.concat(cfg.query_drivers, ",")
  end
  vim.list_extend(cmd, M._extra_args or {})
  for _, arg in ipairs(cmd) do
    assert(type(arg) == "string", "clangd argv must contain strings")
  end
  return cmd
end
local function cmd_from(filtered_dir, info, changed, stale, selection)
  local cmd = base_clangd_cmd()
  local mode = Pipeline.mode()
  if mode == "native" or mode == "disabled" then return cmd, info, false, false end

  -- A selected database replaces only this argument. All other user flags
  -- (including compiler trust) remain intact.
  local i = 2
  while i <= #cmd do
    if cmd[i]:match("^%-%-?compile%-commands%-dir$") then
      table.remove(cmd, i)
      table.remove(cmd, i)
    elseif cmd[i]:match("^%-%-?compile%-commands%-dir=") then
      table.remove(cmd, i)
    else
      i = i + 1
    end
  end

  if filtered_dir then
    -- Scoped path: point clangd at the filtered cache.
    table.insert(cmd, 2, "--compile-commands-dir=" .. filtered_dir)
    return cmd, info, changed, stale
  end

  -- Unscoped path: filtering didn't apply (scoper off, no includes/excludes, no
  -- CC.json, or parse error). Still point clangd at the project's
  -- actual compile_commands.json if we can find one — this is the
  -- "always explicit" rationale above. Synchronous preparation returns its
  -- resolution as well, so database discovery is shared within that operation.
  -- Asynchronous callers validate their context before building a command.
  local raw = (selection or Pipeline.resolve()).path
  if raw and vim.fs.basename(raw) ~= "compile_commands.json" then
    return cmd,
      info .. "; selected source has no prepared copy; clangd will use built-in discovery",
      nil,
      stale
  end
  if raw then
    local raw_dir = Path.normalize(vim.fs.dirname(raw))
    table.insert(cmd, 2, "--compile-commands-dir=" .. raw_dir)
    return cmd, info .. "; clangd pointed at " .. raw_dir, nil, stale
  end

  -- No compile_commands.json anywhere we know to look — leave clangd
  -- to its own discovery.
  return cmd, info .. "; clangd will use built-in discovery", nil, stale
end

-- clangd_cmd() minus the remembered-extras bookkeeping; passes `opts` to
-- write_filtered_compile_commands.
local function build_cmd(opts)
  return cmd_from(M.write_filtered_compile_commands(opts))
end

-- ---------------------------------------------------------------------------
-- Build clangd argv from a valid configured/inherited command. The
-- `--compile-commands-dir` flag is prepended in two cases:
--
--   1. Filtering succeeded — dir points at the scoper cache holding the
--      filtered JSON.
--   2. Filtering didn't apply but scoper can still locate the
--      project's real compile_commands.json — dir points at that
--      file's containing directory.
--
-- A custom-named selected source needs a prepared canonical copy first.
-- Without a usable source/copy, clangd retains its own database discovery.
-- Native/disabled modes preserve existing compilation-directory arguments.
--
-- In managed modes --compile-commands-dir selects the chosen database ahead
-- of .clangd's CompileFlags.CompilationDatabase search setting. Other .clangd
-- flags/configuration still apply; selecting a database does not disable them.
--
-- `extra_args` are appended after `lsp.clangd_args` and remembered: every
-- later reload (scope edits, :ScoperLspReload) keeps them until the next
-- call that passes a list.
--
-- Returns cmd, info, changed (see write_filtered_compile_commands).
--
-- This compatibility API returns ready argv, filtering synchronously on a
-- cold miss. Managed startup can prepare asynchronously instead. Invalid argv
-- configuration raises an error; returning a command does not install clangd.
-- ---------------------------------------------------------------------------
function M.clangd_cmd(extra_args)
  if extra_args ~= nil then
    assert(
      type(extra_args) == "table" and vim.islist(extra_args),
      "extra_args must be an argv list"
    )
    for _, arg in ipairs(extra_args) do
      assert(type(arg) == "string" and not arg:find("%z"), "extra_args must contain argv strings")
    end
    M._extra_args = vim.deepcopy(extra_args)
  end
  local cmd, info, changed = build_cmd()
  return cmd, info, changed
end

local function absolute(path)
  return Path.is_absolute(Path.is_windows and path:gsub("\\", "/") or path)
end

-- Resolve only at ownership boundaries. In particular, never collapse
-- link/.. before asking the OS, or infer ownership from two failed lookups.
-- Keep the on-disk case returned by realpath even on Windows.
local function directory(path)
  if type(path) ~= "string" or path == "" then return end
  if not absolute(path) then return end
  local real = vim.uv.fs_realpath(path)
  if real and Path.is_dir(real) then return Path.normalize(real) end
end

-- A server marker may be above or below the chosen working directory,
-- but a nested checkout (including a worktree .git file) is independent.
local function contains(parent, child)
  if not parent or not child or not Path.key_under(child, parent) then return false end
  while child ~= parent do
    local _, _, code = vim.uv.fs_lstat(child .. "/.git")
    if code ~= "ENOENT" then return false end
    child = vim.fs.dirname(child)
  end
  return true
end

local function owns(project, server)
  return contains(project, server) or contains(server, project)
end

-- Missing leaf names are normal for new buffers. Only accept an existing
-- parent, and never look through a dangling link as if it were a new file.
local function project_buffer(project, name)
  if not project or name == "" then return false end
  local real, _, code = vim.uv.fs_realpath(name)
  if not real then
    if code ~= "ENOENT" or vim.uv.fs_lstat(name) then return false end
    return contains(project, directory(vim.fs.dirname(name)))
  end
  return contains(project, vim.fs.dirname(Path.normalize(real)))
end

-- A retargeted link must not confer ownership of an already running
-- server. The transport has the lifetime of that specific client.
local launched = setmetatable({}, { __mode = "k" })

local function server_path(env)
  if not env then return end
  local path = env.PATH
  if path ~= nil then return path end
  if Path.is_windows then
    for key, value in pairs(env) do
      if key:lower() == "path" then return value end
    end
  end
end

local function find_clangd(root, path)
  return Path.find_program(
    Path.is_windows and "clangd.exe" or "clangd",
    root or State.root(),
    path or vim.env.PATH,
    Path.is_windows and require("scoper.mason").clangd or nil,
    root and State.root()
  )
end

-- clangd's cmd. The config is global, so this decides per client at spawn
-- time: clangd for this project gets the latest scoped cmd, clangd for
-- another project's root the plain flags.
local function spawn(dispatchers, config)
  -- A delayed root callback can reach the global launcher after a project
  -- switch, before the new database is prepared. Never borrow the old one.
  local root = State.project_key()
  local project = directory(State.root())
  local server = directory(config.root_dir)
  local cmd = root == M._cmd_root
      and project == M._cmd_directory
      and owns(project, server)
      and M._cmd
    or base_clangd_cmd()
  -- A bare clangd on Windows can resolve to a program in the project
  -- even when it is absent from PATH. Preserve explicit trusted argv.
  if cmd[1] == "clangd" then
    local program = find_clangd(config.root_dir, server_path(config.cmd_env))
    if program then
      cmd = vim.deepcopy(cmd)
      cmd[1] = program
    else
      error("Scoper: no trusted clangd on PATH; configure an absolute lsp.cmd")
    end
  end
  -- Neovim backported 0.13's project-root default to 0.12.7. Earlier
  -- 0.12 releases inherit the editor's cwd unless cmd_cwd is explicit.
  local cwd = config.cmd_cwd
  if not cwd and vim.fn.has("nvim-0.12.7") == 1 then cwd = config.root_dir end
  -- Use the launch directory even if the logical root has since been
  -- retargeted. An unrelated, missing root must never be a wildcard.
  if server then
    for _, client in ipairs(Clangd.clients()) do
      local original = launched[client.rpc]
      if
        client:is_stopped()
        and (original == server or original == nil and directory(client.root_dir) == server)
      then
        -- 0.12 needs an error to abort before registration. 0.13 accepts nil.
        if vim.fn.has("nvim-0.13") == 1 then return nil end
        error(("Scoper LSP: clangd #%d still exiting, launch deferred"):format(client.id))
      end
    end
  end
  local rpc = Clangd.start(cmd, dispatchers, {
    cwd = cwd,
    env = config.cmd_env,
    detached = config.detached,
  }, late_exit)
  if rpc then launched[rpc] = server or false end
  return rpc
end

local C_FAMILY = { c = true, cpp = true, objc = true, objcpp = true, cuda = true }

local function automatic_enabled(mode)
  local lsp = require("scoper").config.lsp or {}
  return mode ~= "disabled" and mode ~= "native" and (lsp.mode ~= nil or lsp.clangd == true)
end

local function available(program)
  if vim.fn.executable(program) == 1 then return true end
  if program ~= "clangd" then return false end
  -- executable() sees only the editor environment. A server can have
  -- its own PATH, or PATHEXT may omit Mason's .cmd extension.
  local path = server_path((vim.lsp.config.clangd or {}).cmd_env)
  if path or (Path.is_windows and package.loaded["mason-registry"]) then
    return find_clangd(nil, path) ~= nil
  end
  return false
end

-- Install `cmd` as this project's clangd command. vim.lsp.enable() quietly
-- skips a list cmd whose program isn't installed but warns about a failing
-- function on every C buffer, so install the function only once the executable
-- is available (on PATH or through an explicit command path).
--
-- A clangd from mason.nvim is on PATH only once mason has loaded, which is
-- often after setup(). Until then a C buffer's FileType installs the
-- function as soon as clangd is there. That handler runs before
-- vim.lsp.enable()'s if setup() ran before the first vim.lsp.enable()
-- (autocmds for one event run oldest first).
function M._apply(cmd)
  M._cmd, M._cmd_root = cmd, State.project_key()
  M._cmd_directory = directory(State.root())
  if not M._ownership then M._ownership = { cmd = (vim.lsp.config.clangd or {}).cmd } end
  local group = vim.api.nvim_create_augroup("scoper_clangd_cmd", { clear = true })
  if available(cmd[1]) then
    vim.lsp.config("clangd", { cmd = spawn })
    M._owned_cmd = spawn
    return
  end
  vim.lsp.config("clangd", { cmd = cmd })
  M._owned_cmd = cmd
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = vim.tbl_keys(C_FAMILY),
    callback = function()
      -- A later config override owns the command, even if our executable
      -- only becomes available after that override.
      if not vim.deep_equal((vim.lsp.config.clangd or {}).cmd, cmd) then
        vim.api.nvim_clear_autocmds({ group = group })
        return
      end
      if not available(cmd[1]) then return end
      vim.lsp.config("clangd", { cmd = spawn })
      M._owned_cmd = spawn
      -- one autocmd per pattern: returning true would delete only this one
      vim.api.nvim_clear_autocmds({ group = group })
    end,
  })
end

-- Running clangd clients of this project.
local function our_clients(include_stopping)
  local project = directory(State.root())
  return vim.tbl_filter(function(c)
    if not include_stopping and c:is_stopped() then return false end
    local server = directory(c.root_dir)
    local original = launched[c.rpc]
    if original ~= nil and original ~= server then return false end
    if contains(project, server) then return true end
    -- A shared ancestor can also serve a sibling folder. Only restart
    -- it when one of its actual buffers belongs to this project.
    if contains(server, project) then
      for buf in pairs(c.attached_buffers or {}) do
        if
          vim.api.nvim_buf_is_valid(buf) and project_buffer(project, vim.api.nvim_buf_get_name(buf))
        then
          return true
        end
      end
    end
    return false
  end, Clangd.clients())
end

-- C-family buffers to start clangd in again: the ones the stopped clients
-- still have under the same name, plus this project's buffers that have no
-- clangd.
local function reattach_targets(stopped_bufs)
  local project = directory(State.root())
  local out = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if
      vim.api.nvim_buf_is_loaded(buf)
      and C_FAMILY[vim.bo[buf].filetype]
      and vim.bo[buf].buftype == ""
      and #Clangd.clients(buf) == 0
    then
      local name = vim.api.nvim_buf_get_name(buf)
      if stopped_bufs[buf] == name or (not stopped_bufs[buf] and project_buffer(project, name)) then
        table.insert(out, buf)
      end
    end
  end
  return out
end

-- ---------------------------------------------------------------------------
-- Re-fire FileType on loaded C-family buffers (all of them, or the list
-- `bufs`) so the auto-attach autocmd installed by vim.lsp.enable starts
-- clangd with the new cmd. (`:lsp restart clangd` would restart other
-- projects' clangd too, and never starts it in a buffer without one.)
--
-- Only the `nvim.lsp.enable` augroup is re-fired. A bare `doautocmd
-- FileType` would re-run EVERY FileType handler on every C/C++ buffer —
-- treesitter.start, indentexpr, formatoptions, ufo, textobjects… — for
-- what is purely an LSP re-attach. The group is shared across servers.
-- Check clangd itself before asking Neovim to attach it to these buffers.
-- ---------------------------------------------------------------------------
-- Hosts may deliberately suppress LSP attachment, e.g. on oversized files.
-- Apply the same policy before replay and while waiting for initialization:
-- a reread can change eligibility without changing the buffer name.
local function eligible(buf)
  local filter = (require("scoper").config.lsp or {}).reattach_filter
  return vim.api.nvim_buf_is_loaded(buf)
    and vim.bo[buf].buftype == ""
    and C_FAMILY[vim.bo[buf].filetype]
    and (not filter or filter(buf))
end

local function valid_target(target)
  return eligible(target.buf) and vim.api.nvim_buf_get_name(target.buf) == target.name
end

function M._reattach(bufs)
  local root = State.project_key()
  local targets = {}
  for _, buf in ipairs(bufs or vim.api.nvim_list_bufs()) do
    if eligible(buf) then
      table.insert(targets, { buf = buf, name = vim.api.nvim_buf_get_name(buf) })
    end
  end
  if #targets == 0 then return end
  if not vim.lsp.is_enabled("clangd") then
    vim.notify(
      "Scoper LSP: clangd isn't started by vim.lsp.enable(); restart it yourself to apply the new config",
      vim.log.levels.WARN
    )
    return
  end
  for _, target in ipairs(targets) do
    -- An earlier FileType callback can switch projects or repurpose a later buffer.
    if root ~= State.project_key() or vim.v.exiting ~= vim.NIL then return end
    local buf = target.buf
    if valid_target(target) and #Clangd.clients(buf) == 0 then
      vim.api.nvim_exec_autocmds("FileType", {
        group = "nvim.lsp.enable",
        buffer = buf,
        modeline = false,
      })
    end
  end
  return targets
end

-- ---------------------------------------------------------------------------
-- Apply the configuration via vim.lsp.config and restart this project's
-- running clangd clients.
--
-- Selected/filtered and legacy manual modes refresh the chosen input. Native
-- and disabled modes return immediately. In filtered mode, toggling the scope
-- swaps between an immutable filtered copy and the selected complete database.
--
-- opts.auto (set by the ScoperChanged listener): skip the restart when it
-- would change nothing — same cmd as the one last applied, the filtered
-- database unchanged, and clangd already running — so edits that don't
-- affect clangd (any edit while scoping is off, or a database edit to
-- out-of-scope files) keep its warm in-memory index. Automatic reloads are also
-- silent when no clangd of this project runs. :ScoperLspReload always
-- restarts and reports.
-- ---------------------------------------------------------------------------
local managed_generation = 0
local function stale_reload(opts)
  return vim.v.exiting ~= vim.NIL
    or opts._managed_generation ~= managed_generation
    or opts.auto and opts._generation ~= (M._auto_generation or 0)
end

local function queue_reload(opts)
  -- Only coalesce requests for the same project. A forced reload in one
  -- project must not turn a later automatic request elsewhere into a restart.
  local root = State.project_key()
  local pending = M._pending and M._pending._root == root and M._pending
  local auto = opts.auto and (not pending or pending.auto)
  M._pending = {
    _root = root,
    auto = auto,
    _managed_generation = opts._managed_generation,
    _generation = auto and opts._generation or nil,
    _resume = opts._resume or (pending and pending._resume),
  }
end

function M.reload_clangd(opts)
  if Pipeline.mode() == "disabled" or Pipeline.mode() == "native" then return end
  opts = vim.tbl_extend("force", {}, opts or {})
  opts._managed_generation = opts._managed_generation or managed_generation
  if opts.auto then opts._generation = opts._generation or (M._auto_generation or 0) end
  if stale_reload(opts) or (opts._root and opts._root ~= State.project_key()) then return end
  -- Requests during preparation share the guard. Once shutdown starts,
  -- the pending refresh is folded into reattachment, never a second stop.
  if M._reloading then
    queue_reload(opts)
    return
  end
  M._reloading = true
  local ok, err = pcall(M._start_reload, M._finish_reload, opts)
  if not ok then
    -- Don't strand the guard. Also drop any pending request: replaying
    -- into the same persistent error (unwritable cache dir, …) would
    -- loop forever.
    M._reloading = false
    M._pending = false
    vim.notify("Scoper LSP: reload failed: " .. tostring(err), vim.log.levels.ERROR)
  end
end

-- Completion hook for _start_reload. Clears the guard and, if another
-- reload was requested mid-flight, schedules exactly one more pass.
function M._finish_reload()
  M._reloading = false
  if M._pending then
    local pending = M._pending
    M._pending = false
    -- Schedule rather than call directly so the stack unwinds and the
    -- guard logic in reload_clangd runs fresh.
    vim.schedule(function()
      M.reload_clangd(pending)
    end)
  end
end

local function clear_restart()
  if restart_state and restart_state.cancel then
    restart_state.cancel()
    restart_state.cancel = nil
  end
  restart_state = nil
end

local function reattach(state, info)
  state.state = "attaching"
  local buffers = reattach_targets(state.buffers)
  state.buffers = nil -- From here on only the eligible targets need names.
  local targets = M._reattach(buffers)
  if restart_state ~= state then return end
  if not targets or #targets == 0 then
    state.state = "idle"
    vim.notify("Scoper LSP: " .. info)
    return
  end
  -- FileType can defer root resolution, and initialize can fail. Only
  -- count live initialized clients on surviving, unchanged buffers.
  local t = state.timing
  local function check(expired)
    if state.root ~= State.project_key() then return true end
    local missing, ids = {}, {}
    for _, target in ipairs(targets) do
      if valid_target(target) then
        local attached = false
        for _, client in ipairs(vim.lsp.get_clients({ name = "clangd", bufnr = target.buf })) do
          if not client:is_stopped() then
            Clangd.track(client)
            ids[client.id], attached = true, true
          end
        end
        if not attached then missing[#missing + 1] = target.buf end
      end
    end
    if #missing > 0 and not expired then return false end
    state.attached = vim.tbl_keys(ids)
    if #missing > 0 then
      state.state = "unattached"
      vim.notify(
        "Scoper LSP: no initialized clangd for buffer(s) "
          .. table.concat(missing, ", ")
          .. ". Check :checkhealth vim.lsp and retry with :ScoperLspReload.",
        vim.log.levels.WARN
      )
    elseif next(ids) then
      state.state = "attached"
      vim.notify(
        "Scoper LSP: " .. info .. " — attached clangd #" .. table.concat(state.attached, ", #")
      )
    else
      state.state = "idle"
    end
    return true
  end
  state.cancel = Clangd.poll(t.poll, t.kill, check, function(err)
    state.cancel = nil
    if err then
      state.state = "unattached"
      vim.notify("Scoper LSP: attachment check failed: " .. tostring(err), vim.log.levels.ERROR)
    end
  end)
end

local restart

-- Restart timing in ms: the poll interval; the graceful-shutdown budget,
-- after which Client:stop() requests termination; then the bounded exit-recovery
-- window. A stop request is not confirmation that the process has exited.
-- A table so lsp_spec can shorten the budgets.
M._timing = { poll = 50, grace = 5000, kill = 15000 }

local function restart_timing()
  local cfg = require("scoper").config.lsp or {}
  local t = vim.tbl_extend("force", {}, M._timing)
  for field, option in pairs({ grace = "shutdown_timeout_ms", kill = "exit_timeout_ms" }) do
    local value = cfg[option]
    if value ~= nil then
      assert(
        type(value) == "number" and value >= 1 and value <= 600000 and value % 1 == 0,
        "Scoper lsp." .. option .. " must be 1..600000"
      )
      t[field] = value
    end
  end
  return t
end

local resumable = { stalled = true, exiting = true, waiting_for_database = true }

-- The actual reload logic: filter in the background, then restart. `done`
-- MUST be called exactly once on every path — it clears the re-entrancy
-- guard (and replays a queued reload), so the guard also covers the filter.
-- A project switch discards the old request, including manual attempts.
function M._start_reload(done, opts)
  local root = State.project_key()
  local project = directory(State.root())
  -- Capture the targets before yielding to preparation. A late exit can
  -- deregister the last client while this refresh owns the reload guard.
  -- A queued request makes this decision only when it actually runs.
  local state = restart_state
  if state and resumable[state.state] and state.root == root and state.project == project then
    opts._resume = state
  end
  local context, selection = Pipeline.context_key()
  M._filter_async(function(dir, info, changed, _, obsolete, resolved, current, cancelled, reason)
    local ok, err = pcall(function()
      -- No client has been stopped yet. Leaving the project cancels this
      -- request; done() still services an independent reload queued there.
      if
        cancelled
        or stale_reload(opts)
        or State.project_key() ~= root
        or directory(State.root()) ~= project
      then
        return done()
      end
      if not obsolete and not current then
        current, resolved = Pipeline.context_key()
      end
      if obsolete or current ~= context then
        if opts._retried then
          vim.notify(
            "Scoper LSP: selection keeps changing. Retry :ScoperLspReload.",
            vim.log.levels.WARN
          )
          return done()
        end
        queue_reload(opts)
        M._pending._retried = true
        return done()
      end
      -- A generator may truncate the source while a stop is pending.
      -- Hold the targets without a timer until a fresh generation arrives.
      if reason == "invalid_database" and (opts._resume or #our_clients() > 0) then
        local action = "Keeping clangd running."
        if opts._resume then
          clear_restart() -- A late exit may still be polling for deregistration.
          restart_state = opts._resume
          restart_state.state = "waiting_for_database"
          action = "Reattachment paused."
        end
        vim.notify(
          "Scoper LSP: "
            .. info
            .. ". "
            .. action
            .. " Regenerate the database and retry with :ScoperLspReload.",
          vim.log.levels.WARN
        )
        return done()
      end
      restart(done, opts, current, resolved, cmd_from(dir, info, changed, nil, resolved))
    end)
    if not ok then
      -- A failed apply or stop may have left clients on the old command.
      -- The next automatic request must retry even if the database is unchanged.
      if restart_state then restart_state.state = "failed" end
      M._applied_cmd, M._pending = nil, false
      done()
      vim.notify("Scoper LSP: reload failed: " .. tostring(err), vim.log.levels.ERROR)
    end
  end, { selection = selection })
end

-- Two projects may use the same flags, particularly in native discovery
-- fallback. Applying a command in one says nothing about the other's clients.
local function command_key(cmd)
  return State.project_key() .. "\0" .. table.concat(cmd, "\0")
end

-- A timed-out managed process can still exit. Remember one passive
-- continuation for this project, with no running timer or extra stop.
-- Recheck deregistration before applying the current database.
late_exit = function(record)
  local state = restart_state
  if not state or vim.v.exiting ~= vim.NIL then return end
  if state.state == "attached" and record.id and vim.tbl_contains(state.attached, record.id) then
    state.state = "exited"
    return
  end
  if state.state ~= "stalled" then return end
  local matched = false
  for _, old in ipairs(state.clients) do
    if old == record then matched = true end
    if old.exited == false then return end
  end
  if
    not matched
    or state.root ~= State.project_key()
    or directory(State.root()) ~= state.project
  then
    return
  end
  state.state = "exiting"
  local function check(expired)
    if #Clangd.remaining(state.clients) > 0 then
      if expired then state.state = "stalled" end
      return false
    end
    state.state = "exited"
    if M._reloading or state.root ~= State.project_key() then return true end
    -- A FileType event may already have started a new client between
    -- deregistration and this poll. Restore missing buffers without stopping it.
    if #our_clients(true) == 0 then
      M.reload_clangd({ auto = true, _resume = state })
    elseif #our_clients() > 0 then
      reattach(state, "clangd already running")
    end
    return true
  end
  state.cancel = Clangd.poll(state.timing.poll, state.timing.kill, check, function(err)
    if state.state ~= "attaching" then state.cancel = nil end
    if err then vim.notify("Scoper LSP: " .. tostring(err), vim.log.levels.ERROR) end
  end)
end

function restart(done, opts, context, selection, cmd, info, changed)
  local key, root = command_key(cmd), State.project_key()
  local resume = opts._resume and opts._resume.root == root and opts._resume
  local clients = our_clients(true)
  local stopping = false
  for _, client in ipairs(clients) do
    stopping = stopping or client:is_stopped()
  end
  local attaching = restart_state and restart_state.state == "attaching"
  if
    (opts.auto or attaching or resume)
    and not stopping
    and not changed
    and key == M._applied_cmd
    and #clients > 0
  then
    if resume then
      clear_restart()
      restart_state = resume
      resume.timing = restart_timing()
      reattach(resume, info)
    end
    return done()
  end
  local t = restart_timing()
  -- A bare program may depend on the server's PATH. An explicit absolute
  -- command can be checked before giving up a working client.
  if #clients > 0 and absolute(cmd[1]) and not available(cmd[1]) then
    vim.notify("Scoper LSP: cannot execute " .. cmd[1] .. ". Reload skipped.", vim.log.levels.WARN)
    return done()
  end
  M._apply(cmd)
  M._applied_cmd = key
  clear_restart()
  local state = {
    root = root,
    project = directory(State.root()),
    state = "stopping",
    timing = t,
    clients = #clients == 0 and resume and resume.clients or {},
    buffers = resume and resume.buffers or {},
  }
  if #clients == 0 and #Clangd.remaining(state.clients) == 0 then
    if not opts.auto or resume then
      restart_state = state
      reattach(state, info)
    end
    return done()
  end

  local source = selection and selection.path
  local stamp = source and Cdb.stamp(source)
  restart_state = state
  for _, client in ipairs(clients) do
    state.clients[#state.clients + 1] = Clangd.track(client)
    for buf in pairs(client.attached_buffers or {}) do
      if vim.api.nvim_buf_is_valid(buf) then state.buffers[buf] = vim.api.nvim_buf_get_name(buf) end
    end
    -- Repeating stop() can escalate immediately, even with a timeout.
    if not client:is_stopped() then client:stop(t.grace) end
  end

  local function refresh(target)
    queue_reload({
      auto = true,
      _managed_generation = managed_generation,
      _generation = M._auto_generation,
      _resume = target,
    })
  end
  local function tick(expired, elapsed)
    if State.project_key() ~= root then
      -- Do not carry a forced restart across :cd. A new managed project
      -- with unattached buffers can still need its own initial preparation.
      if
        not opts.auto
        and not M._pending
        and automatic_enabled(Pipeline.mode())
        and #our_clients(true) == 0
      then
        refresh({ root = State.project_key(), buffers = {} })
      end
      if restart_state == state then restart_state = nil end
      return true
    end
    if stale_reload(opts) then
      if restart_state == state then restart_state = nil end
      if
        opts._managed_generation == managed_generation
        and vim.fn.exists("#scoper_lsp_auto#User") == 1
      then
        refresh(state)
      end
      return true
    end
    local ids = Clangd.remaining(state.clients)
    if #ids > 0 and not expired then return false end
    state.cancel = nil
    if directory(State.root()) ~= state.project then
      restart_state = nil
      return true
    end
    local pending = M._pending and M._pending._root == root
    if pending then M._pending = false end
    if #ids > 0 then
      state.state = "stalled"
      vim.notify(
        (
          "Scoper LSP: clangd #%s still exiting after %d ms. No duplicate started. "
          .. "Check :ScoperShow and retry :ScoperLspReload after exit."
        ):format(table.concat(ids, ", #"), elapsed),
        vim.log.levels.WARN
      )
    elseif
      pending
      or Pipeline.context_key() ~= context
      or (source and not vim.deep_equal(stamp, Cdb.stamp(source)))
    then
      -- A database rewrite can leave its path and the scope key unchanged.
      -- Refresh once before launch, while there is no replacement to stop.
      state.state = "refreshing"
      refresh(state)
    else
      reattach(state, info)
    end
    return true
  end

  state.cancel = Clangd.poll(t.poll, t.grace + t.kill, tick, function(err)
    if state.state ~= "attaching" then state.cancel = nil end
    done()
    if err then
      M._applied_cmd = nil
      state.state = "failed"
      vim.notify("Scoper LSP: clangd restart failed: " .. tostring(err), vim.log.levels.ERROR)
    end
  end)
end

-- ---------------------------------------------------------------------------
-- setup() stages a command without synchronously parsing a database. Fallback
-- startup uses an intact previous object or the complete selected database on a
-- cold miss, then refreshes. Strict prepare startup instead waits at the root
-- callback before attachment; it does not schedule this fallback refresh.
-- ---------------------------------------------------------------------------
function M.apply_initial()
  if Pipeline.mode() == "disabled" or Pipeline.mode() == "native" then return end
  local cmd, _, _, stale = build_cmd({ stale_ok = true })
  M._apply(cmd)
  -- Updating the launch configuration does not update running clients. Keep
  -- their last applied command until reload compares and restarts them.
  if #our_clients() == 0 then M._applied_cmd = command_key(cmd) end
  if (require("scoper").config.lsp or {}).startup == "prepare" then return end
  if not stale then return end
  local generation = M._auto_generation
  vim.schedule(function()
    if generation == M._auto_generation then M.reload_clangd({ auto = true }) end
  end)
end

-- ---------------------------------------------------------------------------
-- Auto-hook: re-run on every ScoperChanged event. Opt-in from setup().
-- ---------------------------------------------------------------------------
local function stop_debounce()
  if M._timer and not M._timer:is_closing() then
    M._timer:stop()
    M._timer:close()
  end
  M._timer = nil
end

function M.detach_auto()
  -- Closing a timer does not cancel a callback already queued on the main
  -- loop. A generation also invalidates that callback and initial refreshes.
  M._auto_generation = (M._auto_generation or 0) + 1
  if M._pending and M._pending.auto then M._pending = false end
  pcall(vim.api.nvim_del_augroup_by_name, "scoper_lsp_auto")
  stop_debounce()
  if M._watcher and not M._watcher:is_closing() then
    M._watcher:stop()
    M._watcher:close()
  end
  M._watcher, M._watch_path, M._watch_stamp = nil, nil, nil
end

function M.attach_auto()
  M.detach_auto()
  local generation = M._auto_generation
  local group = vim.api.nvim_create_augroup("scoper_lsp_auto", { clear = true })
  local function debounce()
    stop_debounce()
    local timer
    timer = vim.defer_fn(function()
      if M._timer ~= timer or generation ~= M._auto_generation then return end
      M._timer = nil
      M.reload_clangd({ auto = true })
    end, (require("scoper").config.lsp or {}).debounce_ms or 500)
    M._timer = timer
  end

  local function check_source(force, initial)
    local selection = Pipeline.resolve()
    local path = selection.path or selection.requested
    local changed_path = path ~= M._watch_path
    local stamp = path and Cdb.stamp(path)
    local changed = changed_path or not vim.deep_equal(stamp, M._watch_stamp)
    if changed_path or (path and not M._watcher) then
      if M._watcher and not M._watcher:is_closing() then
        M._watcher:stop()
        M._watcher:close()
      end
      M._watcher = nil
      M._watch_path = path
      if path and (require("scoper").config.lsp or {}).watch ~= false then
        local watcher = vim.uv.new_fs_event()
        if watcher then
          local ok = watcher:start(
            vim.fs.dirname(path),
            {},
            vim.schedule_wrap(function(err, filename)
              if generation ~= M._auto_generation or M._watcher ~= watcher then return end
              if err then
                watcher:stop()
                watcher:close()
                M._watcher = nil -- FocusGained retries the subscription.
                return
              end
              if not filename or Path.fold(filename) == Path.fold(vim.fs.basename(path)) then
                check_source(false)
              end
            end)
          )
          if ok then
            M._watcher = watcher
          else
            watcher:close()
          end
        end
      end
    end
    M._watch_stamp = stamp
    if not initial and (force or changed) then debounce() end
  end
  -- Bind without scheduling a redundant initial reload.
  check_source(false, true)
  vim.api.nvim_create_autocmd("User", {
    pattern = "ScoperChanged",
    group = group,
    callback = function()
      -- Throttle: scope changes can fire rapidly during multi-add; debounce
      -- by lsp.debounce_ms (500ms by default) after the last change.
      --
      -- vim.defer_fn returns a uv_timer that auto-closes itself when it
      -- fires. If we cancel it before it fires, we must close it manually
      -- or the libuv handle leaks — one per cancelled debounce.
      check_source(true)
    end,
  })
  vim.api.nvim_create_autocmd("FocusGained", {
    group = group,
    callback = function()
      check_source(false)
    end,
  })
end

-- A bounded asynchronous startup gate for vim.lsp.enable(). The root callback
-- contract allows preparation without blocking UI or launching unfiltered first.
-- A timeout keeps the buffer unattached; manual reload can retry afterwards.
local function install_prepare_gate()
  local current = vim.lsp.config.clangd or {}
  local provider = current.root_dir
  M._ownership = M._ownership or { cmd = current.cmd }
  M._ownership.root_dir = provider
  local generation = M._auto_generation
  local function gate(buf, on_dir)
    local name = vim.api.nvim_buf_get_name(buf)
    local function current_buffer()
      return vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_name(buf) == name
    end
    local function resolved(root)
      if generation ~= M._auto_generation or not current_buffer() then return end
      local project = directory(State.root())
      if not project_buffer(project, name) then return on_dir(root) end
      -- The gate has a buffer to identify a single-file launch. A bare
      -- launcher has no such proof and leaves unrooted clients alone.
      root = root or State.root()
      local server = directory(root)
      if not owns(project, server) then return on_dir(root) end
      local finished = false
      local timeout = (require("scoper").config.lsp or {}).prepare_timeout_ms or 5000
      local timer = vim.defer_fn(function()
        if finished then return end
        finished = true
        if generation ~= M._auto_generation or not current_buffer() then return end
        M._startup =
          { state = "timed_out", reason = "preparation timed out; run :ScoperLspReload to retry" }
        vim.notify("Scoper LSP: " .. M._startup.reason, vim.log.levels.WARN)
      end, timeout)
      M._startup = { state = "preparing" }
      local function complete()
        finished = true
        if not timer:is_closing() then
          timer:stop()
          timer:close()
        end
      end
      local attempt
      attempt = function()
        if finished then return end
        if generation ~= M._auto_generation or not current_buffer() then return complete() end
        local context, selection = Pipeline.context_key()
        M.prepare(function(dir, info, changed, _, obsolete, _, _, cancelled)
          if finished then return end
          if
            generation ~= M._auto_generation
            or not current_buffer()
            or directory(State.root()) ~= project
            or directory(root) ~= server
            or not project_buffer(project, name)
            or not owns(project, server)
          then
            return complete()
          end
          if cancelled then
            M._startup = { state = "cancelled", reason = "run :ScoperLspReload to retry" }
            return complete()
          end
          -- An earlier waiter may have changed scopes or selected a different build.
          local current_context, resolved_selection = Pipeline.context_key()
          if obsolete or context ~= current_context then
            -- Retry the current selection without resetting the original
            -- timeout budget. Old work can never strand the waiting buffer.
            return vim.schedule(attempt)
          end
          complete()
          local snapshot = State.snapshot()
          local restricted = Pipeline.mode() == "filtered"
            and snapshot.enabled
            and snapshot.definition
            and (#snapshot.definition.include > 0 or #snapshot.definition.exclude > 0)
          local selected_ready = not restricted
            and resolved_selection.path
            and vim.fs.basename(resolved_selection.path) == "compile_commands.json"
          if not dir and not selected_ready then
            M._startup = { state = "unavailable", reason = info }
            vim.notify("Scoper LSP: database startup unavailable: " .. info, vim.log.levels.WARN)
            return
          end
          local cmd = cmd_from(dir, info, changed, false, resolved_selection)
          M._apply(cmd)
          if #our_clients() == 0 then M._applied_cmd = command_key(cmd) end
          M._startup = { state = "ready" }
          on_dir(root)
        end, context, selection)
      end
      attempt()
    end
    if type(provider) == "function" then return provider(buf, resolved) end
    local root = provider
    if root == nil then
      local markers = (vim.lsp.config.clangd or {}).root_markers
      root = markers and vim.fs.root(buf, markers) or nil
    end
    resolved(root)
  end
  M._owned_root = gate
  vim.lsp.config("clangd", { root_dir = gate })
end

function M.configure()
  local cfg = require("scoper").config.lsp or {}
  M._startup = { state = cfg.startup == "prepare" and "waiting" or "fallback" }
  local mode = Pipeline.mode()
  assert(
    vim.tbl_contains({ "disabled", "native", "selected", "filtered" }, mode),
    "invalid Scoper lsp.mode"
  )
  if mode == "disabled" or mode == "native" then
    -- Explicit opt-out also cancels manual work, including scheduled replays.
    managed_generation = managed_generation + 1
    M._pending = false
    M._startup = { state = mode }
    return
  end
  local current = (vim.lsp.config.clangd or {}).cmd
  assert(
    type(current) ~= "function" or cfg.cmd ~= nil,
    "selected/filtered integration with a function-valued clangd cmd requires explicit lsp.cmd argv"
  )
  if type(current) == "table" and current ~= M._owned_cmd then
    M._base_cmd = vim.deepcopy(current)
  end
  M.attach_auto()
  M.apply_initial()
  if cfg.startup == "prepare" then install_prepare_gate() end
end

-- Multiple C-family buffers opening together share one captured preparation.
function M.prepare(callback, context, selection)
  if not context then
    context, selection = Pipeline.context_key()
  end
  if M._preparing and M._preparing.context == context then
    M._preparing.callbacks[#M._preparing.callbacks + 1] = callback
    return
  end
  local pending = { context = context, callbacks = { callback } }
  M._preparing = pending
  M._filter_async(function(...)
    if M._preparing == pending then M._preparing = nil end
    for _, cb in ipairs(pending.callbacks) do
      local ok, err = pcall(cb, ...)
      if not ok then
        vim.notify(
          "Scoper LSP: preparation callback failed: " .. tostring(err),
          vim.log.levels.ERROR
        )
      end
    end
  end, { no_sync = true, selection = selection })
end

-- Only cancel background preparation. A restart that has already stopped
-- clients must finish reattaching their buffers.
function M.cancel_preparation()
  local cancelled = Pipeline.cancel_workers(true)
  if not cancelled and not M._timer then return false end
  -- Do not let a queued scope edit immediately recreate the cancelled job.
  -- Future changes still use the existing watcher and debounce generation.
  stop_debounce()
  if not cancelled then return true end
  M._preparing = nil
  M._pending = false
  return true
end

function M.dispose(reconfiguring)
  if not reconfiguring then
    managed_generation = managed_generation + 1
    M._pending = false
    if restart_state and restart_state.state == "stopping" then M._reloading = false end
    clear_restart()
  elseif restart_state and restart_state.state ~= "stopping" then
    clear_restart()
  end
  Pipeline.cancel_workers()
  M.detach_auto()
  M._preparing = nil
  M._startup, M._cmd, M._cmd_root, M._cmd_directory = nil, nil, nil, nil
  pcall(vim.api.nvim_del_augroup_by_name, "scoper_clangd_cmd")
  if not M._ownership then return end
  local current = vim.lsp.config.clangd or {}
  local restore = vim.deepcopy(current)
  local changed = false
  if
    current.cmd == M._owned_cmd
    or (type(current.cmd) == "table" and vim.deep_equal(current.cmd, M._owned_cmd))
  then
    restore.cmd, changed = M._ownership.cmd, true
  end
  if current.root_dir == M._owned_root then
    restore.root_dir, changed = M._ownership.root_dir, true
  end
  if changed then
    local configs = vim.lsp.config
    -- Replacement is Neovim's public API; merge cannot remove an owned key.
    configs.clangd = restore -- luacheck: ignore 122
  end
  M._ownership, M._owned_cmd, M._owned_root, M._base_cmd = nil, nil, nil, nil
end

-- Reconcile final server options before activation, without reloading scopes.
function M.reconfigure()
  M.dispose(true)
  local cfg = require("scoper").config.lsp or {}
  if cfg.mode ~= nil or cfg.clangd then M.configure() end
end

function M.status()
  local result = Pipeline.status()
  result.startup = vim.deepcopy(M._startup or { state = "fallback" })
  result.automatic = automatic_enabled(result.mode)
  local state = restart_state
  if state and state.root == State.project_key() then
    local records = vim.deepcopy(state.clients)
    for _, record in ipairs(records) do
      local client = vim.lsp.get_client_by_id(record.id)
      record.registered = client ~= nil
      if client then
        record.stopping = client:is_stopped()
        if client.rpc then record.transport_closing = client.rpc.is_closing() end
      end
      record.phase = record.exited and "process exited"
        or record.exit_sent and "exit sent"
        or record.acknowledged and "shutdown acknowledged"
        or record.transport_closing and "transport closing"
        or record.stopping and "stopping"
        or "exit unconfirmed"
    end
    result.restart = {
      state = state.state,
      polling = state.cancel ~= nil,
      clients = records,
      attached = vim.deepcopy(state.attached),
    }
  end
  if
    M._owned_cmd
    and M._cmd_root == State.project_key()
    and M._cmd_directory == directory(State.root())
  then
    result.effective = vim.deepcopy(M._cmd)
  end
  return result
end

return M
