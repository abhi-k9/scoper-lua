describe("standalone test runner", function()
  it("refuses a different revision before sourcing the cached plugin", function()
    -- Derive the cache name from this runner so a pin update needs one edit.
    local entry = vim.api.nvim_get_runtime_file("lua/plenary/busted.lua", false)[1]
    local clone = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(entry)))
    local cache = vim.fn.tempname()
    local app = vim.fs.basename(vim.fn.stdpath("cache"))
    local fake = cache .. "/" .. app .. "/test-deps/" .. vim.fs.basename(clone)
    vim.fn.mkdir(fake .. "/.git", "p")
    vim.fn.mkdir(fake .. "/lua/plenary", "p")
    vim.fn.mkdir(fake .. "/plugin", "p")
    vim.fn.writefile({ string.rep("0", 40) }, fake .. "/.git/HEAD")
    vim.fn.writefile({}, fake .. "/lua/plenary/busted.lua")
    vim.fn.writefile({ 'throw "sourced unverified plugin"' }, fake .. "/plugin/plenary.vim")
    local result = vim
      .system({
        vim.v.progpath,
        "--headless",
        "--noplugin",
        "-u",
        "NONE",
        "-i",
        "NONE",
        "-l",
        "tests/minimal_init.lua",
      }, { env = { XDG_CACHE_HOME = cache }, text = true })
      :wait(10000)
    local preserved = vim.uv.fs_stat(fake .. "/plugin/plenary.vim")
    vim.fn.delete(cache, "rf")
    assert.is_not_nil(preserved)
    assert.equals(1, result.code)
    assert.matches("incomplete or mismatched Plenary cache", result.stderr, 1, true)
    assert.is_nil(result.stderr:find("sourced unverified plugin", 1, true))
  end)
end)
