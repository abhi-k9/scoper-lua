local Project = require("scoper.project_config")
local Scoper = require("scoper")
local State = require("scoper.state")

describe("project config reload with an incomplete document", function()
  local root, previous_data

  before_each(function()
    root, previous_data = vim.fn.tempname(), vim.env.XDG_DATA_HOME
    vim.fn.mkdir(root, "p")
    vim.env.XDG_DATA_HOME = root .. "/data"
  end)

  after_each(function()
    vim.env.XDG_DATA_HOME = previous_data
    vim.fn.delete(root, "rf")
  end)

  it("keeps the working scopes when a valid JSON prefix is followed by a raw NUL", function()
    local path = Project.path(root)
    local function document(name)
      return vim.json.encode({
        version = 1,
        scopes = { [name] = { include = { name } } },
        active = name,
        enabled = true,
      })
    end
    vim.fn.writefile({ document("original") }, path)
    Scoper.setup({ project = { root = root }, lsp = { mode = "disabled" } })
    assert.equals("original", State.active_name())
    -- In a binary writefile/readfile list, a newline inside an item is a NUL.
    local damaged = { document("incoming") .. "\npartial write" }
    vim.fn.writefile(damaged, path, "b")
    local ok, err = Scoper.reload_project_config(true)
    assert.is_false(ok)
    assert.matches("NUL", err)
    assert.equals("original", State.active_name())
    assert.same({ "original" }, State.active_scope().include)
    assert.same(damaged, vim.fn.readfile(path, "b"))
    vim.fn.writefile({ document("incoming") }, path)
    assert.is_true(Scoper.reload_project_config(true))
    assert.equals("incoming", State.active_name())
  end)
end)
