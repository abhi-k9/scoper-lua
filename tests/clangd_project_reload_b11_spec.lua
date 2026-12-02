local Lsp = require("scoper.lsp")
local Scoper = require("scoper")
local State = require("scoper.state")

describe("clangd reloads queued during database preparation", function()
  local previous, root, other, original, config, calls

  before_each(function()
    previous = vim.fn.getcwd()
    root, other = vim.fn.tempname(), vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    vim.fn.mkdir(other, "p")
    config = vim.deepcopy(Scoper.config)
    vim.fn.chdir(root)
    Scoper.setup({ lsp = { clangd = false } })
    original = Lsp._filter_async
    calls = {}
    Lsp._filter_async = function(callback)
      table.insert(calls, { callback = callback, root = State.root() })
    end
  end)

  after_each(function()
    Lsp._filter_async = original
    Lsp._reloading, Lsp._pending = false, false
    pcall(vim.api.nvim_del_augroup_by_name, "scoper_dir")
    vim.fn.chdir(previous)
    Scoper.config = config
    vim.fn.delete(root, "rf")
    vim.fn.delete(other, "rf")
  end)

  local function switch()
    vim.fn.chdir(other)
    assert.are_not.equal(calls[1].root, State.root())
  end

  local function finish_obsolete()
    calls[1].callback(nil, "context changed", false, true, true)
    -- Run any replay queued by the completion hook before checking the requests.
    local drained = false
    vim.schedule(function()
      drained = true
    end)
    assert.is_true(vim.wait(1000, function()
      return drained
    end, 1))
  end

  it("drops a manual reload and its queued repeat when their project is left", function()
    Lsp.reload_clangd()
    Lsp.reload_clangd()
    switch()
    finish_obsolete()
    assert.equals(1, #calls)
    assert.is_false(Lsp._reloading)
  end)

  it("preserves an explicit reload requested in the new project", function()
    Lsp.reload_clangd()
    switch()
    Lsp.reload_clangd()
    finish_obsolete()
    assert.equals(2, #calls)
    assert.equals(State.root(), calls[2].root)
  end)
end)
