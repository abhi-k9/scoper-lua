-- Standalone Scoper needs a runner even outside the host configuration.
-- Publish only a complete clone; concurrent runners own separate staging paths.
return function()
  if pcall(require, "plenary.busted") then return end
  local revision = "005c252eb13d23161bab41266b756664e7819fc7"
  local install = vim.fn.stdpath("cache") .. "/test-deps/plenary.nvim-" .. revision
  local function ready(path)
    return vim.fn.filereadable(path .. "/lua/plenary/busted.lua") == 1
      and vim.fn.filereadable(path .. "/plugin/plenary.vim") == 1
  end
  local function fail(message)
    io.stderr:write("tests: " .. message .. "\n")
    vim.cmd("cquit 1")
  end
  if not ready(install) then
    if vim.uv.fs_lstat(install) then
      -- A peer can publish a complete clone after our first readiness check.
      if ready(install) then
        vim.opt.rtp:append(install)
        return
      end
      fail("incomplete Plenary cache: " .. install .. "; remove it when no tests are running")
      return
    end
    local staging = install .. ".tmp-" .. vim.fn.getpid() .. "-" .. vim.uv.hrtime()
    local out = vim.fn.system({
      "git",
      "clone",
      "--no-checkout",
      "https://github.com/abhi-k9/plenary.nvim",
      staging,
    })
    if vim.v.shell_error == 0 then
      out = vim.fn.system({ "git", "-C", staging, "checkout", "--detach", revision })
    end
    local cloned = vim.v.shell_error == 0 and ready(staging)
    local published, err
    if cloned and not vim.uv.fs_lstat(install) then
      published, err = vim.uv.fs_rename(staging, install)
    end
    vim.fn.delete(staging, "rf")
    if not published and not ready(install) then
      local detail = err
        or (out ~= "" and out)
        or (cloned and "destination already exists" or "clone failed or incomplete")
      fail("cannot install Plenary: " .. detail)
      return
    end
  end
  vim.opt.rtp:append(install)
end
