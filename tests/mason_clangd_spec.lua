-- Model Mason's Windows launcher on every OS. No .cmd file should run.
local Path = require("scoper.path")
local root, mason, pkg, bin, target, old_settings, old_registry
local receipt, receipt_path
local sep = Path.is_windows and ";" or ":"

local function write(path)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  assert(vim.fn.writefile({ "fixture" }, path) == 0)
  assert(vim.uv.fs_chmod(path, 493))
  return path
end

local function resolve(path, project)
  return Path.find_program(
    "clangd.exe",
    project or root .. "/project",
    path or bin,
    require("scoper.mason").clangd
  )
end

describe("Mason clangd discovery", function()
  before_each(function()
    root = Path.normalize(vim.fn.tempname())
    mason = root .. "/tool store λ"
    pkg, bin = mason .. "/packages/clangd", mason .. "/bin"
    target = "release A/bin/clangd.exe"
    write(bin .. "/clangd.cmd")
    write(pkg .. "/" .. target)
    old_settings, old_registry = package.loaded["mason.settings"], package.loaded["mason-registry"]
    package.loaded["mason.settings"] = { current = { install_root_dir = mason } }
    receipt_path = write(pkg .. "/mason-receipt.json")
    receipt = {
      get_name = function()
        return "clangd"
      end,
      get_schema_version = function()
        return "2.0"
      end,
      get_links = function()
        return { bin = { ["clangd.cmd"] = target } }
      end,
    }
    local package_info = {
      get_receipt_path = function()
        return receipt_path
      end,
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

  it("requires a matching package and a known receipt schema", function()
    local expected = pkg .. "/" .. target
    receipt.get_schema_version = function()
      return "1.1"
    end
    assert.equals(expected, resolve())
    receipt.get_schema_version = function()
      return "1.0"
    end
    receipt.get_links = function()
      return { bin = { clangd = target:gsub("/", "\\") } }
    end
    assert.equals(expected, resolve())
    receipt.get_name = function()
      return "clang"
    end
    assert.is_nil(resolve())
    receipt.get_name = function()
      return "clangd"
    end
    receipt.get_schema_version = function()
      return "9.0"
    end
    assert.is_nil(resolve())
    receipt.get_schema_version = function()
      return "1.0"
    end
    receipt.get_links = function()
      return {}
    end
    assert.is_nil(resolve())
  end)

  it("rejects unsafe spellings even when normalization would find a real program", function()
    for _, prefix in ipairs({ "/", "../clangd/", "dir\\..\\", "./", "C:", "\\\\server\\", "bad\0" }) do
      target = prefix .. "release A/bin/clangd.exe"
      assert.is_nil(resolve())
    end
    target = "release A/bin/clangd.exe/"
    assert.is_nil(resolve())
  end)

  it("skips a missing receipt and one linked outside the install", function()
    assert.equals(0, vim.fn.delete(receipt_path))
    assert.is_nil(resolve())
    local external = write(root .. "/foreign.json")
    if vim.uv.fs_symlink(external, receipt_path) then assert.is_nil(resolve()) end
  end)

  it("rejects a workspace package and targets outside the package", function()
    assert.is_nil(resolve(bin, root))
    assert.is_nil(resolve("." .. sep .. "bin"))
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
