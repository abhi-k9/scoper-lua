local Lsp = require("scoper.lsp")
local State = require("scoper.state")

describe("clangd restart targets", function()
  local buffers, hook, previous_filter
  local scoper = require("scoper")
  local is_enabled = vim.lsp.is_enabled

  local function buffer(name)
    local buf = vim.api.nvim_create_buf(true, false)
    table.insert(buffers, buf)
    vim.api.nvim_buf_set_name(buf, name)
    vim.bo[buf].filetype = "cpp"
    return buf
  end

  local function on_attach(callback)
    local group = vim.api.nvim_create_augroup("nvim.lsp.enable", { clear = false })
    hook = vim.api.nvim_create_autocmd("FileType", { group = group, callback = callback })
  end

  before_each(function()
    previous_filter = scoper.config.lsp.reattach_filter
    buffers = {}
    vim.lsp.is_enabled = function(name)
      return name == "clangd"
    end
  end)

  after_each(function()
    scoper.config.lsp.reattach_filter = previous_filter
    vim.lsp.is_enabled = is_enabled
    if hook then vim.api.nvim_del_autocmd(hook) end
    hook = nil
    for _, buf in ipairs(buffers) do
      if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
    end
  end)

  it("omits host-excluded buffers from both FileType replay and attachment checks", function()
    local normal = buffer(vim.fn.tempname() .. ".cpp")
    local blocked = buffer(vim.fn.tempname() .. ".cpp")
    local visited = {}
    on_attach(function(event)
      table.insert(visited, event.buf)
    end)
    scoper.config.lsp.reattach_filter = function(buf)
      return buf ~= blocked
    end

    local targets = Lsp._reattach({ normal, blocked })
    assert.are.same({ normal }, visited)
    assert.are.equal(1, #targets)
    assert.are.equal(normal, targets[1].buf)
    assert.is_nil(Lsp._reattach({ blocked }))
    scoper.config.lsp.reattach_filter = nil
    Lsp._reattach({ blocked })
    assert.are.same({ normal, blocked }, visited)
  end)

  it("does not attach a buffer renamed into another project while clangd stops", function()
    local moved = buffer(State.root() .. "/scoper-moving.cpp")
    local external = buffer(vim.fn.tempname() .. ".cpp")
    local other_name = vim.fn.tempname() .. ".cpp"
    local visited = {}
    on_attach(function(event)
      visited[event.buf] = true
    end)

    local old_clients, old_client = vim.lsp.get_clients, vim.lsp.get_client_by_id
    local old_apply, old_timing = Lsp._apply, Lsp._timing
    local client = {
      id = 19,
      root_dir = State.root(),
      attached_buffers = { [moved] = true, [external] = true },
      is_stopped = function()
        return false
      end,
      stop = function() end,
    }
    vim.lsp.get_clients = function(filter)
      return filter.bufnr and {} or { client }
    end
    vim.lsp.get_client_by_id = function()
      return nil
    end
    Lsp._apply = function() end
    Lsp._timing = { poll = 1, grace = 10, kill = 10 }
    Lsp.reload_clangd()
    vim.api.nvim_buf_set_name(moved, other_name)
    local settled = vim.wait(1000, function()
      return not Lsp._reloading
    end, 1)
    vim.lsp.get_clients, vim.lsp.get_client_by_id = old_clients, old_client
    Lsp._apply, Lsp._timing = old_apply, old_timing

    assert.is_true(settled)
    assert.is_true(visited[external])
    assert.is_nil(visited[moved])
  end)

  it("rechecks later targets after each synchronous FileType callback", function()
    local targets = {}
    for i = 1, 5 do
      targets[i] = buffer(vim.fn.tempname() .. ".cpp")
    end
    local visited = {}
    on_attach(function(event)
      table.insert(visited, event.buf)
      if event.buf == targets[1] then
        vim.api.nvim_buf_delete(targets[2], { force = true })
        vim.api.nvim_buf_call(targets[3], function()
          vim.cmd("noautocmd setlocal filetype=text")
        end)
        vim.api.nvim_buf_set_name(targets[4], vim.fn.tempname() .. ".cpp")
      end
    end)
    Lsp._reattach(targets)
    assert.are.same({ targets[1], targets[5] }, visited)
  end)
end)
