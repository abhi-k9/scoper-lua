local function reply(capability)
  return vim.json.encode({
    ok = true,
    protocol = 1,
    result = { protocols = { 1 }, capabilities = { capability } },
  })
end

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
    assert.is_nil(Path.find_program(name, root .. "/bin/nested", path, nil, root))
    local program = Path.normalize(vim.v.progpath)
    local dir = vim.fs.dirname(program)
    assert.equals(
      Path.key(program),
      Path.key(Path.find_program(vim.fs.basename(program), root, path .. sep .. dir))
    )
    vim.fn.delete(root, "rf")
  end)

  it(
    "reprobes same-size upgrades and rejects a reply crossing an executable replacement",
    function()
      local companion = dofile("lua/scoper/companion.lua")
      local cdb = require("scoper.cdb")
      local stamp, system = cdb.stamp, vim.system
      local generation, launches = 1, 0
      cdb.stamp = function()
        -- ctime can be creation time on Windows. Only mtime changes here.
        return { dev = "1", ino = "2", size = 42, ctime_sec = 1, mtime_sec = generation }
      end
      vim.system = function()
        launches = launches + 1
        return {
          wait = function()
            if launches == 2 then generation = generation + 1 end
            return {
              code = 0,
              stdout = reply("cdb.worker.v2"),
            }
          end,
        }
      end
      local ok, err = pcall(function()
        assert.is_string(companion.resolve(vim.v.progpath))
        assert.is_string(companion.resolve(vim.v.progpath))
        assert.equals(1, launches)
        generation = 2
        local executable, reason = companion.resolve(vim.v.progpath)
        assert.is_nil(executable)
        assert.matches("changed during probe", reason)
        assert.is_string(companion.resolve(vim.v.progpath))
        assert.equals(3, launches)
      end)
      cdb.stamp, vim.system = stamp, system
      assert.is_true(ok, err)
    end
  )

  it("rejects interrupted probes even with valid stdout and rechecks the next request", function()
    local companion = dofile("lua/scoper/companion.lua")
    local original, calls = vim.system, 0
    vim.system = function()
      calls = calls + 1
      return {
        wait = function()
          return {
            code = calls == 2 and 124 or 0,
            signal = calls == 1 and 15 or 0,
            stdout = reply("cdb.worker.v2"),
          }
        end,
      }
    end
    local ok, err = pcall(function()
      assert.is_nil(companion.resolve(vim.v.progpath))
      assert.is_nil(companion.resolve(vim.v.progpath))
      assert.is_string(companion.resolve(vim.v.progpath))
      assert.is_string(companion.resolve(vim.v.progpath))
      assert.equals(3, calls)
    end)
    vim.system = original
    assert.is_true(ok, err)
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
              stdout = reply(capability),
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
