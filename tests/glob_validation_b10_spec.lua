local Path = require("scoper.path")

describe("glob validation", function()
  it("compiles each distinct spelling once and still checks anchored and trailing forms", function()
    local compiled, original = {}, vim.glob.to_lpeg
    vim.glob.to_lpeg = function(pattern)
      compiled[#compiled + 1] = pattern
      return original(pattern)
    end
    local ok, err = pcall(function()
      assert.is_true(Path.valid_glob("src/**/*.c"))
      assert.is_true(Path.valid_glob("/generated/"))
      assert.same({ "src/**/*.c", "/generated/", "/generated", "generated/" }, compiled)
    end)
    vim.glob.to_lpeg = original
    assert.is_true(ok, tostring(err))
  end)
end)
