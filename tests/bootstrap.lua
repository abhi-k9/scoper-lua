-- Install the pinned Plenary test runner in the isolated cache. Each runner
-- stages its own clone so concurrent test runs see only complete installs.
return function()
  local revision = "8404d4fbc389a6d70f809dc5998b794b0bc227ab"
  local install = vim.fn.stdpath("cache") .. "/test-deps/plenary.nvim-" .. revision
  local function ready(path)
    -- We always publish a detached clone. Check its identity before any
    -- require or :runtime can execute a stale checkout under the pinned name.
    -- The cache remains local trusted storage, not a worktree integrity check.
    local dir = vim.uv.fs_lstat(path)
    if not dir or dir.type ~= "directory" then return false end
    local ok, head = pcall(vim.fn.readfile, path .. "/.git/HEAD", "", 1)
    return ok
      and head[1] == revision
      and vim.fn.filereadable(path .. "/lua/plenary/busted.lua") == 1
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
      fail(
        "incomplete or mismatched Plenary cache: "
          .. install
          .. "; remove it when no tests are running"
      )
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
