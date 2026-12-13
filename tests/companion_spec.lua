describe("companion worker compatibility", function()
  it("ignores implicit workspace tools and relative PATH entries", function()
    local Path = require("scoper.path")
    local root = Path.normalize(vim.fn.tempname())
    vim.fn.mkdir(root .. "/bin", "p")
    local name = Path.is_windows and "scoper.exe" or "scoper"
    local file = root .. "/bin/" .. name
    vim.fn.writefile({ "workspace tool" }, file)
    vim.uv.fs_chmod(file, 493)
    local sep = Path.is_windows and ";" or ":"
    local path = table.concat({ ".", "bin", root .. "/bin" }, sep)
    assert.is_nil(Path.find_program(name, root, path))
    local program = Path.normalize(vim.v.progpath)
    local dir = vim.fs.dirname(program)
    assert.equals(
      Path.key(program),
      Path.key(Path.find_program(vim.fs.basename(program), root, path .. sep .. dir))
    )
    vim.fn.delete(root, "rf")
  end)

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
