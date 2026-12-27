local Files = dofile("tests/fixtures/files.lua")
local Path = require("scoper.path")
local Util = require("scoper.util")

describe("Scoper state I/O recovery", function()
  local State, data, old_data, path, original, notes, changed, autocmd

  before_each(function()
    data, old_data = vim.fn.tempname() .. "[state]", vim.env.XDG_DATA_HOME
    vim.env.XDG_DATA_HOME = data
    package.loaded["scoper.state"] = nil
    State = require("scoper.state")
    State.load({ quiet = true })
    path = vim.fn.stdpath("data")
      .. "/scoper/"
      .. Util.cwd_hash(Path.project_key(State.root()))
      .. ".json"
    original = {
      mkdir = Util.ensure_directory,
      readfile = vim.fn.readfile,
      open = vim.uv.fs_open,
      stat = vim.uv.fs_stat,
      notify = vim.notify,
    }
    notes, changed = {}, 0
    vim.notify = function(message)
      notes[#notes + 1] = message
    end
    autocmd = vim.api.nvim_create_autocmd("User", {
      pattern = "ScoperChanged",
      callback = function()
        changed = changed + 1
      end,
    })
  end)

  after_each(function()
    Util.ensure_directory, vim.fn.readfile = original.mkdir, original.readfile
    vim.uv.fs_open, vim.uv.fs_stat = original.open, original.stat
    vim.notify = original.notify
    vim.api.nvim_del_autocmd(autocmd)
    vim.env.XDG_DATA_HOME = old_data
    vim.fn.delete(data, "rf")
  end)

  it(
    "keeps session changes and emits an event when the state directory is blocked by a file",
    function()
      vim.fn.mkdir(vim.fn.stdpath("data"), "p")
      vim.fn.writefile({ "occupied" }, vim.fn.stdpath("data") .. "/scoper")
      assert.has_no.errors(function()
        State.add_paths("src")
      end)
      assert.same({ "src" }, State.active_scope().include)
      assert.equals(1, changed)
      assert.matches("failed to save", notes[#notes])
    end
  )

  it("recovers from a mkdir exception without losing the unsaved session change", function()
    Util.ensure_directory = function()
      error("permission denied")
    end
    assert.has_no.errors(function()
      State.add_paths("src")
    end)
    assert.is_false(State.save())
    Util.ensure_directory = original.mkdir
    assert.is_true(State.save())
    State.load({ quiet = true })
    assert.same({ "src" }, State.active_scope().include)
  end)

  it("does not overwrite a state file after a read exception", function()
    State.add_paths("precious")
    local before = vim.fn.readfile(path)
    vim.fn.readfile = function(file, ...)
      if file == path then error("permission denied") end
      return original.readfile(file, ...)
    end
    assert.has_no.errors(function()
      State.load({ quiet = true })
    end)
    State.add_paths("temporary")
    assert.is_false(State.save())
    vim.fn.readfile = original.readfile
    assert.same(before, vim.fn.readfile(path))
    State.load({ quiet = true })
    assert.same({ "precious" }, State.active_scope().include)
    State.add_paths("later")
    assert.is_true(State.save())
  end)

  it("survives a file disappearing between stat and read and resumes after reload", function()
    State.save()
    vim.fn.readfile = function(file, ...)
      if file == path then
        vim.fn.delete(path)
        error("file disappeared")
      end
      return original.readfile(file, ...)
    end
    assert.has_no.errors(function()
      State.load({ quiet = true })
    end)
    State.add_paths("temporary")
    assert.is_nil(vim.uv.fs_stat(path))
    vim.fn.readfile = original.readfile
    State.load({ quiet = true })
    State.add_paths("saved")
    assert.equals(1, vim.fn.filereadable(path))
  end)

  it("preserves corrupt data when its backup cannot be created", function()
    State.save()
    vim.fn.writefile({ "{ precious broken JSON" }, path)
    vim.uv.fs_open = function()
      return nil, "permission denied", "EACCES"
    end
    State.load({ quiet = true })
    State.add_paths("temporary")
    assert.is_false(State.save())
    assert.same({ "{ precious broken JSON" }, vim.fn.readfile(path))
    vim.uv.fs_open = original.open
    State.load({ quiet = true })
    assert.equals(1, #Files.backups(path))
    assert.is_true(State.save())
  end)

  it("keeps the last readable state when an edit contains invalid UTF-8", function()
    State.add_paths("src")
    local before = vim.fn.readfile(path, "b")
    State.active_scope().include[2] = "bad-" .. string.char(255)
    local ok, result = State.save()
    assert.is_false(ok)
    assert.matches("UTF%-8", result.error)
    assert.same(before, vim.fn.readfile(path, "b"))
  end)

  it("backs up a JSON prefix with a raw NUL and trailing bytes", function()
    State.add_paths("src")
    local corrupt = { '{"scopes":{"lost":{}}}\ntrailing' }
    vim.fn.writefile(corrupt, path, "b")
    State.load({ quiet = true })
    local backups = Files.backups(path)
    assert.equals(1, #backups)
    assert.same(corrupt, vim.fn.readfile(backups[1], "b"))
  end)

  it("backs up the bytes it read when another editor replaces the corrupt store", function()
    State.save()
    local corrupt = { "{ truncated\r", "\n", "" }
    vim.fn.writefile(corrupt, path, "b")
    local replacement = { '{"scopes":{"default":{"include":["their-edit"]}}}' }
    vim.uv.fs_open = function(file, ...)
      if file:find(".corrupt-", 1, true) then assert(Util.atomic_write(path, replacement)) end
      return original.open(file, ...)
    end
    State.load({ quiet = true })
    vim.uv.fs_open = original.open
    local backups = Files.backups(path)
    assert.equals(1, #backups)
    assert.same(corrupt, vim.fn.readfile(backups[1], "b"))
    assert.is_false(State.save())
    assert.same(replacement, vim.fn.readfile(path))
  end)
  it("retains an unsaved clear when a forced reload cannot read a replacement", function()
    State.add_paths("src")
    State.add_excludes("vendor")
    Util.ensure_directory = function()
      error("cannot save")
    end
    assert.is_false(State.clear_active().persisted)
    Util.ensure_directory = original.mkdir
    vim.fn.writefile({ '{"schema_version":99}' }, path)
    local before = changed
    local result = State.reload({ force = true })
    assert.is_false(result.applied)
    assert.equals("unsupported_schema", result.reason)
    assert.is_true(State.snapshot().unsaved)
    assert.same({}, State.active_scope().include)
    assert.same({ "vendor" }, State.active_scope().exclude)
    assert.equals(before, changed)
    assert.is_false(State.save())
    assert.same({ '{"schema_version":99}' }, vim.fn.readfile(path))
  end)

  it("backs up a zero-byte store before replacing it with defaults", function()
    State.add_paths("src")
    vim.fn.writefile({}, path)
    State.reload()
    local backups = Files.backups(path)
    assert.equals(1, #backups)
    assert.equals(0, original.stat(backups[1]).size)
    assert.same({}, State.active_scope().include)
  end)

  it("backs up JSON arrays instead of treating them as project state", function()
    State.save()
    for index, json in ipairs({ "[]", '["unexpected", "array"]' }) do
      vim.fn.writefile({ json }, path)
      State.load({ quiet = true })
      local backups, preserved = Files.backups(path), {}
      assert.equals(index, #backups)
      for _, backup in ipairs(backups) do
        preserved[table.concat(vim.fn.readfile(backup), "\n")] = true
      end
      assert.is_true(preserved[json])
    end
    -- An empty object is valid and must not be confused with an empty array.
    vim.fn.writefile({ "{}" }, path)
    State.load({ quiet = true })
    assert.equals(2, #Files.backups(path))
    State.add_paths("recovered")
    assert.is_true(State.save())
    State.load({ quiet = true })
    assert.same({ "recovered" }, State.active_scope().include)
  end)

  it("does not treat an inaccessible state path as an absent file", function()
    State.add_paths("precious")
    local before = vim.fn.readfile(path)
    vim.uv.fs_stat = function(file, ...)
      if file == path then return nil, "permission denied", "EACCES" end
      return original.stat(file, ...)
    end
    assert.has_no.errors(function()
      State.load({ quiet = true })
    end)
    State.add_paths("temporary")
    assert.is_false(State.save())
    vim.uv.fs_stat = original.stat
    assert.same(before, vim.fn.readfile(path))
  end)

  it("never reads a directory, FIFO, socket, or device as state", function()
    State.add_paths("precious")
    local before, reads = vim.fn.readfile(path), 0
    vim.fn.readfile = function(file, ...)
      if file == path then reads = reads + 1 end
      return original.readfile(file, ...)
    end
    for _, kind in ipairs({ "directory", "fifo", "socket", "char", "block" }) do
      vim.uv.fs_stat = function(file, ...)
        if file == path then return { type = kind } end
        return original.stat(file, ...)
      end
      State.load({ quiet = true })
      assert.is_false(State.save())
    end
    assert.equals(0, reads)
    vim.fn.readfile, vim.uv.fs_stat = original.readfile, original.stat
    assert.same(before, vim.fn.readfile(path))
  end)
end)
