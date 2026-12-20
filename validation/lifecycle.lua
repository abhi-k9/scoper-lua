-- nvim --headless -i NONE -u NONE -l validation/lifecycle.lua /path/to/baseline
-- Fresh editors and the same project per pair. The driver never changes cwd.
local count = 10000
if arg[1] == "sample" then
  vim.opt.rtp:prepend(vim.fn.getcwd())
  vim.cmd.cd(vim.fn.fnameescape(arg[2]))
  local scoper = require("scoper")
  local resolutions = 0
  scoper.setup({
    project = {
      root = function(cwd)
        resolutions = resolutions + 1
        return cwd
      end,
    },
  })
  local function measure(fn)
    for _ = 1, 100 do
      fn()
    end
    collectgarbage()
    local start = vim.uv.hrtime()
    for _ = 1, count do
      fn()
    end
    return (vim.uv.hrtime() - start) / count / 1000
  end
  local function idle()
    vim.api.nvim_exec_autocmds("SafeState", {})
  end
  local status = measure(scoper.status_snapshot)
  local safe = measure(idle)
  assert(resolutions == 1)
  io.stdout:write(vim.json.encode({ status = status, idle = safe }))
  return
end

local driver = vim.fs.abspath(arg[0])
local base = vim.fs.abspath(assert(arg[1], "supply the unmodified checkout"))
local fixture = vim.fn.tempname()
vim.fn.mkdir(fixture, "p")
local function sample(cwd)
  local args =
    { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-l", driver, "sample", fixture }
  local result = vim
    .system(args, {
      cwd = cwd,
      text = true,
      env = {
        XDG_CONFIG_HOME = fixture .. "/config",
        XDG_DATA_HOME = fixture .. "/data",
        XDG_STATE_HOME = fixture .. "/state",
        XDG_CACHE_HOME = fixture .. "/cache",
        NVIM_LOG_FILE = fixture .. "/nvim.log",
      },
    })
    :wait()
  assert(result.code == 0 and result.signal == 0, result.stderr)
  return vim.json.decode(result.stdout)
end

local samples = {}
for i = 1, 11 do
  local a, b
  if i % 2 == 1 then
    a, b = sample(base), sample(vim.fn.getcwd())
  else
    b, a = sample(vim.fn.getcwd()), sample(base)
  end
  samples[i] = { base = a, head = b }
end
print(vim.json.encode({ calls = count, units = "us", pairs = samples }))
