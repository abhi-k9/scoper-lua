-- Model Mason's Windows launcher on every OS. No .cmd file should run.
local Path = require("scoper.path")
local root, mason, pkg, bin, target, old_settings, old_registry
local sep = Path.is_windows and ";" or ":"

local function write(path)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  assert(vim.fn.writefile({ "fixture" }, path) == 0)
  assert(vim.uv.fs_chmod(path, 493))
  return path
end

local function resolve(path, project)
  return Path.find_program("clangd.exe", project or root .. "/project", path or bin, function(dir)
    return require("scoper.mason").clangd(dir)
  end)
end

describe("Mason clangd discovery", function()
  before_each(function()
    root = Path.normalize(vim.fn.tempname())
    mason = root .. "/tool store"
    pkg, bin = mason .. "/packages/clangd", mason .. "/bin"
    target = "release A/bin/clangd.exe"
    write(bin .. "/clangd.cmd")
    write(pkg .. "/" .. target)
    old_settings, old_registry = package.loaded["mason.settings"], package.loaded["mason-registry"]
    package.loaded["mason.settings"] = { current = { install_root_dir = mason } }
    local receipt = {
      get_links = function()
        return { bin = { ["clangd.cmd"] = target } }
      end,
    }
    local package_info = {
      get_install_path = function()
        return pkg
      end,
      get_receipt = function()
        return {
          or_else = function()
            return receipt
          end,
        }
      end,
    }
    package.loaded["mason-registry"] = {
      get_package = function(name)
        assert(name == "clangd")
        return package_info
      end,
    }
  end)

  after_each(function()
    package.loaded["mason.settings"], package.loaded["mason-registry"] = old_settings, old_registry
    vim.fn.delete(root, "rf")
  end)

  it("follows PATH order and re-reads the active target across upgrades", function()
    local system = write(root .. "/other/clangd.exe")
    assert.equals(system, resolve(root .. "/other" .. sep .. bin))
    assert.equals(pkg .. "/" .. target, resolve(bin .. sep .. root .. "/other"))
    target = "release B/bin/clangd.exe"
    assert.is_nil(resolve())
    write(pkg .. "/" .. target)
    assert.equals(pkg .. "/" .. target, resolve())
    assert.is_nil(resolve(root .. "/unrelated"))
    vim.fn.delete(bin .. "/clangd.cmd")
    assert.is_nil(resolve())
  end)

  it("rejects a workspace package and targets outside the package", function()
    assert.is_nil(resolve(bin, root))
    write(mason .. "/packages/clangd.exe")
    target = "../clangd.exe"
    assert.is_nil(resolve())
    target = write(root .. "/external/clangd.exe")
    assert.is_nil(resolve())
    target = "bin/another.exe"
    write(pkg .. "/" .. target)
    assert.is_nil(resolve())
    target = "bin/clangd.exe"
    if vim.uv.fs_symlink(root .. "/external/clangd.exe", pkg .. "/" .. target) then
      assert.is_nil(resolve())
    end
  end)

  it("falls through to a native executable if the registry is absent or broken", function()
    local system = write(root .. "/other/clangd.exe")
    package.loaded["mason-registry"] = nil
    assert.equals(system, resolve(bin .. sep .. root .. "/other"))
    package.loaded["mason-registry"] = {
      get_package = function()
        error("unavailable")
      end,
    }
    assert.equals(system, resolve(bin .. sep .. root .. "/other"))
  end)
end)
