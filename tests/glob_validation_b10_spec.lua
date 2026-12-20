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
      assert.is_true(Path.valid_glob("src/**/*.c"))
      assert.is_truthy(Path.absolute_glob("src/**/*.c"):match("src/lib/main.c"))
      assert.is_true(Path.valid_glob("/generated/"))
      assert.same({ "src/**/*.c", "/generated/", "/generated", "generated/" }, compiled)
    end)
    vim.glob.to_lpeg = original
    assert.is_true(ok, tostring(err))
  end)

  it("evicts old entries without invalidating a captured matcher", function()
    local path = dofile("lua/scoper/path.lua")
    local first = path.absolute_glob("old/*.cc")
    for i = 1, 1024 do
      assert.is_truthy(path.absolute_glob("generated" .. i .. "/*.cc"))
    end
    assert.is_truthy(first:match("old/test.cc"))
    assert.are_not.equal(first, path.absolute_glob("old/*.cc"))
  end)

  it("leaves invalid patterns silent until the first matching attempt", function()
    local path, platform = dofile("lua/scoper/path.lua"), require("scoper.platform")
    local warn, calls = platform.warn, 0
    platform.warn = function()
      calls = calls + 1
    end
    local ok, err = pcall(function()
      assert.is_false(path.valid_glob("broken/["))
      assert.equals(0, calls)
      assert.is_false(path.absolute_glob("broken/["))
      assert.is_false(path.absolute_glob("broken/["))
      assert.equals(1, calls)
    end)
    platform.warn = warn
    assert.is_true(ok, tostring(err))
  end)
end)
