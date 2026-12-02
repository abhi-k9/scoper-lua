local State = require("scoper.state")
local Path = require("scoper.path")

describe("deferred plain ScoperFind", function()
  local dir, previous, source, answer, input, other
  before_each(function()
    dir, previous, input = vim.fn.tempname(), vim.fn.getcwd(), vim.ui.input
    for _, project in ipairs({ "one", "two" }) do
      vim.fn.mkdir(dir .. "/" .. project .. "/src", "p")
      vim.fn.writefile({ project }, dir .. "/" .. project .. "/src/needle.txt")
    end
    vim.cmd.cd(vim.fn.fnameescape(dir .. "/one"))
    State.load({ quiet = true })
    State.add_paths("src")
    State.set_enabled(true)
    source = vim.api.nvim_get_current_win()
    vim.ui.input = function(_, cb)
      answer = cb
    end
    vim.cmd.runtime("plugin/scoper.lua")
    vim.cmd.ScoperFind()
    vim.cmd.vnew()
    other = vim.api.nvim_get_current_win()
    vim.cmd.lcd(vim.fn.fnameescape(dir .. "/two"))
  end)
  after_each(function()
    vim.ui.input = input
    vim.cmd("silent! only!")
    vim.cmd.cd(vim.fn.fnameescape(previous))
    State.load({ quiet = true })
    vim.fn.delete(dir, "rf")
  end)

  it("opens the captured project result in the source window and preserves focus", function()
    State.initialize(dir .. "/two")
    answer("needle.txt")
    local buf = vim.api.nvim_win_get_buf(source)
    assert.same({ "one" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    assert.equals(
      Path.key(Path.expand_short(dir .. "/one/src/needle.txt", {})),
      Path.key(Path.expand_short(vim.api.nvim_buf_get_name(buf), {}))
    )
    assert.equals("", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(other)))
    assert.equals(other, vim.api.nvim_get_current_win())
  end)

  it("cancels when the source window closes", function()
    vim.api.nvim_win_close(source, true)
    answer("needle.txt")
    assert.equals("", vim.api.nvim_buf_get_name(0))
  end)

  it("leaves the source unchanged on cancellation", function()
    local original = vim.api.nvim_win_get_buf(source)
    answer(nil)
    assert.equals(original, vim.api.nvim_win_get_buf(source))
  end)
end)
