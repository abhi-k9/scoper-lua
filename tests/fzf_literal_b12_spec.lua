local Path = require("scoper.path")

describe("ScoperFind in a literal-dollar project", function()
  it("lists only the literal project's sentinel after fzf cwd expansion", function()
    if vim.fn.executable("rg") == 0 then
      pending("ripgrep is required")
      return
    end
    local root, previous = vim.fn.tempname(), vim.fn.getcwd()
    local env, backend, libuv =
      vim.env.B06_PROJECT, package.loaded["fzf-lua"], package.loaded["fzf-lua.libuv"]
    local state = require("scoper.state")
    local literal = root .. "/$B06_PROJECT"
    local rows = {}
    local ok, err = pcall(function()
      vim.env.B06_PROJECT = "other"
      for name, sentinel in pairs({ ["$B06_PROJECT"] = "literal", other = "expanded" }) do
        vim.fn.mkdir(root .. "/" .. name .. "/src", "p")
        vim.fn.writefile({ sentinel }, root .. "/" .. name .. "/src/" .. sentinel)
      end
      assert(vim.uv.chdir(literal))
      vim.api.nvim_set_current_dir(".")
      state.load({ quiet = true })
      assert.equals(
        Path.key(Path.expand_short(literal, {})),
        Path.key(Path.expand_short(state.root(), {}))
      )
      state.add_paths("src")
      state.set_enabled(true)
      package.loaded["fzf-lua.libuv"] = { shellescape = vim.fn.shellescape }
      package.loaded["fzf-lua"] = {
        files = function(opts)
          -- The pinned provider calls expand() before spawning its finder.
          assert(vim.uv.chdir(vim.fn.expand(opts.cwd)))
          local result = vim.fn.systemlist(opts.cmd)
          assert.equals(0, vim.v.shell_error, table.concat(result, "\n"))
          for _, line in ipairs(result) do
            rows[#rows + 1] = vim.fs.basename(line)
          end
        end,
      }
      vim.cmd.runtime("plugin/scoper.lua")
      vim.cmd.ScoperFind()
      assert.same({ "literal" }, rows)
    end)
    vim.env.B06_PROJECT, package.loaded["fzf-lua"], package.loaded["fzf-lua.libuv"] =
      env, backend, libuv
    vim.fn.chdir(previous)
    state.load({ quiet = true })
    vim.fn.delete(root, "rf")
    assert.is_true(ok, tostring(err))
  end)
end)
