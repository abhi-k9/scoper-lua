-- Versioned on-disk scope storage. Each instance owns its read baseline and
-- lock; it never reaches into the active project or UI configuration.
local Host = require("scoper.host")
local Path = require("scoper.path")
local Scope = require("scoper.scope")
local Util = require("scoper.util")
local M = {}
M.SCHEMA_VERSION = 1

local function back_up(path, contents)
  local stamp = os.date("%Y%m%d-%H%M%S")
  for n = 0, 99 do
    local backup = ("%s.corrupt-%s%s"):format(path, stamp, n > 0 and ("-" .. n) or "")
    local fd, _, code = Host.uv.fs_open(backup, "wx", 384)
    if fd then
      local written = Host.uv.fs_write(fd, contents, 0)
      local closed = Host.uv.fs_close(fd)
      if written == #contents and closed then return backup end
      Host.uv.fs_unlink(backup)
      return nil
    end
    if code ~= "EEXIST" then return nil end
  end
end

function M.new(root, fresh_state, data_dir)
  data_dir = Path.normalize(data_dir or Host.state_dir())
  local messages = {}
  local function notify(message, level)
    messages[#messages + 1] = { message = message, level = level }
  end
  local function fresh_scope()
    local fresh = fresh_state()
    return fresh.scopes.default or fresh.scopes[fresh.active]
  end
  -- The strings of list `t`, in order; anything else is dropped.
  local function strings(t)
    local out = {}
    for _, v in ipairs(t) do
      if type(v) == "string" and v ~= "" then out[#out + 1] = v end
    end
    return out
  end

  -- Where on disk the per-project state file lives. We hash the cwd
  -- rather than putting it in the filename verbatim because raw paths
  -- contain `/`, `\`, drive colons, and other filesystem-unfriendly bytes;
  -- a 16-char sha256 prefix gives each normalized project a compact key.
  -- The hash itself lives in util.cwd_hash because pipeline.cache_dir keys its
  -- filtered-compile-commands cache off the SAME value; two independent
  -- implementations could drift and silently split one project in two.
  --
  -- The hash is of Path.key(root) — lower-cased on Windows, where the same
  -- directory is routinely reached as "C:\Proj" and "c:\proj" and would
  -- otherwise get two unrelated state files. A file saved under the
  -- case-sensitive hash (legacy_store_path) is still read and moves to the
  -- new name on the next save; on other platforms both paths are identical.
  local key = Path.key(root)
  local state_path = data_dir .. "/" .. Util.cwd_hash(key) .. ".json"
  local legacy_path = key == root and state_path
    or data_dir .. "/" .. Util.cwd_hash(root) .. ".json"

  -- Content identity of the state this instance actually read or published.
  -- Mutation frequency is low and state is small, so compare the contents rather
  -- than trusting filesystem timestamp resolution or atomic-rename inode reuse.
  local file_version
  -- Failed reads must never turn session defaults into an overwrite of scopes
  -- we could not inspect or back up. A successful explicit load clears this.
  local read_error
  local read_reason

  local function read_source()
    local path = state_path
    local st, err, code = Host.uv.fs_stat(path)
    if not st and state_path ~= legacy_path and (code == "ENOENT" or code == "ENOTDIR") then
      path = legacy_path
      st, err, code = Host.uv.fs_stat(path)
    end
    if not st and (code == "ENOENT" or code == "ENOTDIR") then
      return { version = "missing:" .. state_path, path = path }
    end
    if st and st.type == "file" then
      local ok, contents = pcall(Host.read_bytes, path)
      if ok then
        return {
          path = path,
          contents = contents,
          version = path .. "\0" .. Host.sha256(contents),
        }
      end
      err = contents
    elseif st then
      err = "expected a regular file, got " .. tostring(st.type)
    end
    return { path = path, error = tostring(err) }
  end

  -- Publish an already-populated directory to acquire the per-project lock.
  -- Unlike a leased file, a live writer's lock is never expired by elapsed time.
  -- Unique owner markers let a reclaimer/releaser remove only the owner it saw;
  -- rmdir then cannot remove a newly published, nonempty owner's directory.
  local function acquire_lock()
    local path = state_path .. ".lock"
    -- PID liveness is meaningful only on the host that created the lock.
    local hostname = Host.uv.os_gethostname()
    local host = hostname and hostname ~= "" and Host.sha256(hostname):sub(1, 16) or nil
    local owner = ("owner-%s-%d-%.0f"):format(
      host or "unknown",
      Host.uv.os_getpid(),
      Host.uv.hrtime()
    )
    local staging = path .. ".tmp-" .. owner
    local made, err = Host.uv.fs_mkdir(staging, 448)
    if not made then return nil, err end
    local fd
    fd, err = Host.uv.fs_open(staging .. "/" .. owner, "wx", 384)
    if not fd then
      Host.uv.fs_rmdir(staging)
      return nil, err
    end
    Host.uv.fs_close(fd)
    local function discard()
      Host.uv.fs_unlink(staging .. "/" .. owner)
      Host.uv.fs_rmdir(staging)
    end
    for _ = 1, 3 do
      if Host.uv.fs_rename(staging, path) then return { path = path, owner = owner } end
      local scan = Host.uv.fs_scandir(path)
      if scan then
        local name = Host.uv.fs_scandir_next(scan)
        local extra = Host.uv.fs_scandir_next(scan)
        if not name then
          -- Published locks are never empty; this is an interrupted cleanup.
          Host.uv.fs_rmdir(path)
        elseif not extra then
          local owner_host, owner_pid = name:match("^owner%-(%x+)%-(%d+)%-%d+$")
          if not host or owner_host ~= host then
            discard()
            return nil, "cannot verify lock owner on this host; inspect before removing: " .. path
          end
          local pid = tonumber(owner_pid)
          local called, alive, _, code
          if pid and pid > 0 then
            called, alive, _, code = pcall(Host.uv.kill, pid, 0)
          end
          if called and not alive and code == "ESRCH" then
            if Host.uv.fs_unlink(path .. "/" .. name) then Host.uv.fs_rmdir(path) end
          else
            discard()
            return nil, "another editor owns the state lock; retry after it finishes: " .. path
          end
        else
          discard()
          return nil, "unrecognized state lock; inspect it before removing: " .. path
        end
      elseif Host.uv.fs_lstat(path) then
        discard()
        return nil, "state lock is not an accessible directory: " .. path
      end
    end
    discard()
    return nil, "state is busy; retry the save"
  end

  local function release_lock(lock)
    if Host.uv.fs_unlink(lock.path .. "/" .. lock.owner) then Host.uv.fs_rmdir(lock.path) end
  end

  local function read_state(source)
    read_error, read_reason = nil, nil
    source = source or read_source()
    local path, contents = source.path, source.contents
    file_version = source.version
    if source.error then
      read_error = source.error
      read_reason = "io_error"
      notify(
        ("Scoper: could not read %s (%s). Saves are blocked; fix the file and reload state explicitly."):format(
          path,
          read_error
        ),
        Host.levels.ERROR
      )
      return nil
    end
    if not contents then return fresh_state() end

    local ok, parsed
    if not contents:find("\0", 1, true) then
      ok, parsed = pcall(Host.json.decode, (contents:gsub("^\239\187\191", "")))
    end
    if not ok or type(parsed) ~= "table" or Host.is_list(parsed) then
      -- Preserve the bytes that failed to parse even if another editor
      -- publishes a replacement between the read and this backup.
      local backup = back_up(path, contents)
      if not backup then
        read_error, read_reason = "corrupt state could not be backed up", "io_error"
      end
      notify(
        ("Scoper: corrupt state file. %s"):format(
          backup and ("Using defaults; the old file is kept as " .. backup)
            or ("Could not back up " .. path .. "; saves are blocked until a successful reload")
        ),
        Host.levels.WARN
      )
      if not backup then return nil end
      return fresh_state()
    end

    local schema = parsed.schema_version
    if schema ~= nil and schema ~= M.SCHEMA_VERSION then
      read_error = "unsupported state schema " .. tostring(schema) .. "; saves are blocked"
      read_reason = "unsupported_schema"
      notify(
        "Scoper: " .. read_error .. ". Upgrade Scoper or explicitly restore a supported state file.",
        Host.levels.ERROR
      )
      return nil
    end
    parsed.schema_version = M.SCHEMA_VERSION
    if type(parsed.database_path) ~= "string" then parsed.database_path = nil end

    -- Defensive: backfill anything the JSON might be missing. Notably:
    --   * an empty scopes table gets a "default" scope so the rest of the
    --     plugin can always assume at least one scope exists
    --   * the active scope name is validated against the available scopes
    --     and reset to a real one if it points at nothing (e.g. user
    --     hand-edited the file and deleted the active scope)
    --   * `enabled` is coerced to boolean to avoid surprises if it
    --     somehow ended up as "true" (string) or 1 (number)
    --   * JSON `null` decodes to vim.NIL (a truthy userdata), so a plain
    --     `x or {}` would let a hand-edited `"include": null` through to an
    --     ipairs() that throws. Anything that is not the expected
    --     type is replaced, non-table scope entries and scopes with a name
    --     :ScoperNew wouldn't accept are dropped, and so are list items
    --     that aren't strings.
    if type(parsed.scopes) ~= "table" then parsed.scopes = {} end
    for name, sc in pairs(parsed.scopes) do
      if type(sc) ~= "table" or not Scope.valid_name(name) then
        parsed.scopes[name] = nil
      else
        sc.include = type(sc.include) == "table" and strings(sc.include) or {}
        sc.exclude = type(sc.exclude) == "table" and strings(sc.exclude) or {}
      end
    end
    if not next(parsed.scopes) then parsed.scopes.default = fresh_scope() end
    if type(parsed.active) ~= "string" or not parsed.scopes[parsed.active] then
      parsed.active = Scope.fallback_name(parsed.scopes)
    end
    parsed.enabled = parsed.enabled == true
    return parsed
  end
  local function save(state, guard)
    local ok, err, lock, reason
    if read_error then
      ok, err = false, read_error
    else
      local called
      called, ok, err, reason = pcall(function()
        local made, mkdir_err = Util.ensure_directory(data_dir)
        if not made then return false, mkdir_err end
        lock, err = acquire_lock()
        if not lock then return false, err, "busy" end
        if guard and not guard() then
          return false, "state migration changed; reload before saving", "conflict"
        end
        local source = read_source()
        if source.error then
          read_error = source.error
          read_reason = "io_error"
          return false, source.error
        end
        -- A caller may save a newly required module before load(). It is safe
        -- to initialize an absent store, but never to overwrite unread scopes.
        if file_version == nil and not source.contents then file_version = source.version end
        if source.version ~= file_version then
          read_error = "state changed in another editor; reload state explicitly before saving"
          read_reason = "conflict"
          return false, read_error
        end
        -- Legacy callers can still provide the old in-memory shape. New
        -- publications always carry the current schema without mutating them.
        local publication = Host.copy(state)
        publication.schema_version = M.SCHEMA_VERSION
        local encoded = Host.json.encode(publication)
        local written, write_err = Util.atomic_write(state_path, { encoded })
        if written then file_version = state_path .. "\0" .. Host.sha256(encoded .. "\n") end
        return written, write_err
      end)
      if not called then
        ok, err = false, ok
      end
    end
    if lock then release_lock(lock) end
    if not ok then
      notify(
        ("Scoper: failed to save %s (%s). %s"):format(
          state_path,
          err,
          read_error
              and "The change applies to this session only; reload state explicitly before saving."
            or "The change applies to this session only, until a later change saves."
        ),
        Host.levels.ERROR
      )
      return false, err, read_reason or reason or "io_error"
    end
    return true, nil, "saved"
  end

  return {
    acquire = acquire_lock,
    release = release_lock,
    legacy_path = legacy_path,
    path = function()
      return state_path
    end,
    source = read_source,
    load = read_state,
    save = save,
    version = function()
      return file_version
    end,
    error = function()
      return read_error
    end,
    reason = function()
      return read_reason
    end,
    messages = function()
      local pending = messages
      messages = {}
      return pending
    end,
  }
end

function M.open(root, fresh_state, options)
  return require("scoper.migration").open(M, root, fresh_state, options.state_dir)
end

return M
