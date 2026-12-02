local Pickers = require("scoper.pickers")
local Path = require("scoper.path")

describe("native find below a literal environment-variable directory", function()
  it("keeps unrestricted and scoped lookups in the requested roots, including suffixes", function()
    local base, saved = vim.fn.tempname(), vim.env.B06_PROJECT
    local suffixes = vim.bo.suffixesadd
    local ok, err = pcall(function()
      vim.env.B06_PROJECT = "other"
      vim.bo.suffixesadd = ".h"
      for _, name in ipairs({ "$B06_PROJECT", "other" }) do
        vim.fn.mkdir(base .. "/" .. name .. "/src", "p")
      end
      local root = base .. "/$B06_PROJECT"
      vim.fn.writefile({}, root .. "/src/needle.h")
      vim.fn.writefile({}, base .. "/other/src/decoy.h")
      local ctx = {
        cwd = root,
        in_scope = function()
          return true
        end,
      }
      for _, restricted in ipairs({ false, true }) do
        ctx.dirs = restricted and { root .. "/src" } or nil
        local needle = Pickers._find_in_scope(ctx, "needle")
        assert.is_string(needle)
        assert.equals(
          Path.key(Path.expand_short(root .. "/src/needle.h", {})),
          Path.key(Path.expand_short(needle, {}))
        )
        assert.is_nil((Pickers._find_in_scope(ctx, "decoy")))
      end
    end)
    vim.bo.suffixesadd, vim.env.B06_PROJECT = suffixes, saved
    vim.fn.delete(base, "rf")
    assert.is_true(ok, tostring(err))
  end)
end)
