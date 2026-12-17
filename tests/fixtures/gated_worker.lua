-- Run the production worker and pause at a real I/O boundary. The parent can
-- replace a source, race two publishers, kill a child or delay exit delivery.
local script, request, result, stage = arg[1], arg[2], arg[3], arg[4]
local Gate = dofile(vim.fs.dirname(arg[0]) .. "/worker_gate.lua")
local hold = arg[5] == "hold-write"
local function pause(detail, destination)
  if hold then
    -- Stop at the first byte of the readiness record, after mkstemp.
    local write = vim.uv.fs_write
    vim.uv.fs_write = function(...)
      vim.uv.fs_write = write
      Gate.signal(result .. ".writing")
      Gate.wait(result .. ".continue", 20000)
      return write(...)
    end
  end
  Gate.publish(result, detail, destination)
  Gate.wait(result .. ".release", 20000)
end

if stage == "filter" then
  local read = vim.uv.fs_read
  vim.uv.fs_read = function(...)
    local data, err = read(...)
    if data and data:find('"command"', 1, true) then
      vim.uv.fs_read = read
      pause()
    end
    return data, err
  end
elseif stage == "publish" then
  local link = vim.uv.fs_link
  vim.uv.fs_link = function(tmp, path)
    if vim.fs.basename(path) == "compile_commands.json" then
      vim.uv.fs_link = link
      pause(tmp, path)
    end
    return link(tmp, path)
  end
end
arg[1], arg[2] = request, result
dofile(script)
if not stage then pause() end
