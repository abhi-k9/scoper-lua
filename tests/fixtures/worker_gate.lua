-- The pipeline owns the private job directory, including these one-shot
-- signals and any staging file left open when a worker is killed.
local Gate = {}

function Gate.signal(path)
  -- No payload and no open handle for the other process to race with.
  assert(vim.uv.fs_mkdir(path, 448))
end

function Gate.wait(path, timeout)
  assert(
    vim.wait(timeout, function()
      return vim.uv.fs_stat(path) ~= nil
    end, 10),
    "timed out waiting for " .. path
  )
end

function Gate.publish(result, detail, destination)
  -- Existence is the parent's permission to read. Write and close a private
  -- sibling first, then expose all three lines with one checked rename.
  local fields = { tostring(vim.fn.getpid()), detail or "", destination or "" }
  assert(require("scoper.util").atomic_write(result .. ".ready", fields))
end

function Gate.read(result, stage)
  local path = result .. ".ready"
  Gate.wait(path, 10000)
  local fields = vim.fn.readfile(path)
  local pid = tonumber(fields[1])
  assert(
    #fields == 3 and pid and pid > 0 and fields[1]:match("^%d+$"),
    "invalid worker PID or record: " .. path
  )
  if stage == "publish" then
    assert(fields[2] ~= "" and fields[3] ~= "", "missing worker publication paths: " .. path)
  end
  return pid, fields[2], fields[3]
end

return Gate
