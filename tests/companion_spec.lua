describe("companion worker compatibility", function()
  it("requires the worker with current compilation record validation", function()
    local original = vim.system
    local function resolve(capability)
      local companion = dofile("lua/scoper/companion.lua")
      vim.system = function()
        return {
          wait = function()
            return {
              code = 0,
              stdout = vim.json.encode({
                ok = true,
                protocol = 1,
                result = { protocols = { 1 }, capabilities = { capability } },
              }),
            }
          end,
        }
      end
      return companion.resolve(vim.v.progpath)
    end
    local ok, err = pcall(function()
      assert.is_nil(resolve("cdb.worker.v1"))
      assert.is_string(resolve("cdb.worker.v2"))
    end)
    vim.system = original
    assert.is_true(ok, err)
  end)
end)
