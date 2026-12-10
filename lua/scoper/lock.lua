local Host = require("scoper.host")
local M = {}
-- Publish an already-populated directory to acquire the per-project lock.
-- Unlike a leased file, a live writer's lock is never expired by elapsed time.
-- Unique owner markers let a reclaimer/releaser remove only the owner it saw;
-- rmdir then cannot remove a newly published, nonempty owner's directory.
function M.acquire(path)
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

function M.release(lock)
  if Host.uv.fs_unlink(lock.path .. "/" .. lock.owner) then Host.uv.fs_rmdir(lock.path) end
end

return M
