local Path = require("scoper.path")
local Util = require("scoper.util")

describe("Scoper cooperating state writers", function()
  local State, data, old_data, path, notify, stat, atomic, notes, processes

  local function instance()
    package.loaded["scoper.state"] = nil
    local state = require("scoper.state")
    state.load({ quiet = true })
    return state
  end

  before_each(function()
    data, old_data = vim.fn.tempname(), vim.env.XDG_DATA_HOME
    vim.fn.mkdir(data, "p")
    vim.env.XDG_DATA_HOME = data
    State = instance()
    path = vim.fn.stdpath("data")
      .. "/scoper/"
      .. Util.cwd_hash(Path.project_key(State.root()))
      .. ".json"
    notify, stat, atomic = vim.notify, vim.uv.fs_stat, Util.atomic_write
    notes, processes = {}, {}
    vim.notify = function(message)
      notes[#notes + 1] = message
    end
  end)

  after_each(function()
    for _, process in ipairs(processes) do
      if not process:is_closing() then process:kill(9) end
      process:wait(2000)
    end
    vim.notify, vim.uv.fs_stat, Util.atomic_write = notify, stat, atomic
    vim.env.XDG_DATA_HOME = old_data
    package.loaded["scoper.state"] = nil
    vim.fn.delete(data, "rf")
  end)

  local function persisted()
    return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
  end

  it("does not republish unchanged selections or invalidate work", function()
    State.set_database("build")
    State.set_enabled(true)
    local version, revision = State.store().version(), State.snapshot().revision
    assert.equals("unchanged", State.set_database("./build").reason)
    assert.equals("unchanged", State.set_enabled(true).reason)
    assert.equals("unchanged", State.clear_active().reason)
    assert.is_true(State.set_active(State.active_name()))
    assert.equals(revision, State.snapshot().revision)
    assert.equals(version, State.store().version())
  end)

  it("allows a first save only when the unread store is absent", function()
    package.loaded["scoper.state"] = nil
    local first = require("scoper.state")
    assert.is_true(first.save())
    first.add_paths("existing")
    package.loaded["scoper.state"] = nil
    local unread = require("scoper.state")
    assert.is_false(unread.save())
    assert.same({ "existing" }, persisted().scopes.default.include)
  end)

  it("refuses a stale save and retains local edits until an explicit reload", function()
    local other = instance()
    State.state.scopes.default.include = { "first" }
    other.state.scopes.default.include = { "second" }
    assert.is_true(State.save())
    assert.is_false(other.save())
    assert.same({ "first" }, persisted().scopes.default.include)
    other.add_excludes("**/local/**")
    assert.same({ "second" }, other.active_scope().include)
    assert.same({ "**/local/**" }, other.active_scope().exclude)
    assert.same({}, persisted().scopes.default.exclude)
    assert.matches("reload", notes[#notes])
    other.load({ quiet = true })
    other.add_excludes("**/later/**")
    assert.same({ "first" }, persisted().scopes.default.include)
    assert.same({ "**/later/**" }, persisted().scopes.default.exclude)
  end)

  it("refreshes same-size external edits even when timestamps are unchanged", function()
    State.add_paths("ours")
    local old = stat(path)
    local changed = persisted()
    changed.scopes.default.include = { "them" }
    vim.fn.writefile({ vim.json.encode(changed) }, path)
    vim.uv.fs_stat = function(file, ...)
      local result, err, code = stat(file, ...)
      if file == path and result then result.mtime = vim.deepcopy(old.mtime) end
      return result, err, code
    end
    State.add_excludes("**/build/**")
    assert.same({ "them" }, persisted().scopes.default.include)
    assert.same({ "**/build/**" }, persisted().scopes.default.exclude)
  end)

  it("honors an external reset instead of resurrecting deleted scopes", function()
    State.add_paths("obsolete")
    vim.fn.delete(path)
    State.add_excludes("**/build/**")
    assert.same({}, persisted().scopes.default.include)
    assert.same({ "**/build/**" }, persisted().scopes.default.exclude)
  end)

  it("keeps the toggle's read baseline when another editor toggles before publication", function()
    State.set_enabled(false)
    local other = instance()
    local enabled = State.is_enabled
    State.is_enabled = function()
      local observed = enabled()
      other.toggle()
      return observed
    end
    local result = State.toggle()
    State.is_enabled = enabled
    assert.is_false(result.persisted)
    assert.equals("conflict", result.reason)
    assert.is_true(persisted().enabled)
  end)

  local function child(mode, ready, start, entry)
    local process = vim.system({
      vim.v.progpath,
      "--headless",
      "--noplugin",
      "-u",
      "NONE",
      "-l",
      "tests/fixtures/state_writer.lua",
      mode,
      ready or "",
      start or "",
      entry or "",
    }, { text = true, env = { XDG_DATA_HOME = data } })
    processes[#processes + 1] = process
    return process
  end

  it("does not silently lose edits when two native editors save simultaneously", function()
    local ready_a, ready_b, start = data .. "/a.ready", data .. "/b.ready", data .. "/start"
    local directory = vim.fs.dirname(path)
    vim.fn.mkdir(vim.fs.dirname(directory), "p")
    assert.equals(0, vim.fn.writefile({ "blocked" }, directory))
    local first, second =
      child("write", ready_a, start, "first"), child("write", ready_b, start, "second")
    assert.is_true(
      vim.wait(15000, function()
        return stat(ready_a) ~= nil and stat(ready_b) ~= nil
      end, 10),
      "editors did not reach the save barrier"
    )
    assert.same({ "blocked" }, vim.fn.readfile(directory))
    assert(vim.uv.fs_unlink(directory))
    assert.equals(0, vim.fn.writefile({ "start" }, start))
    local a, b = first:wait(15000), second:wait(15000)
    assert.equals(0, a.signal, a.stderr)
    assert.equals(0, a.code, a.stderr)
    assert.equals(0, b.signal, b.stderr)
    assert.equals(0, b.code, b.stderr)
    a, b = vim.json.decode(a.stdout), vim.json.decode(b.stdout)
    assert.is_boolean(a.saved)
    assert.is_boolean(b.saved)
    assert.is_not.equal(a.saved, b.saved)
    assert.equals(not a.saved, a.unsaved)
    assert.equals(not b.saved, b.unsaved)
    assert.same({ "first" }, a.include)
    assert.same({ "second" }, b.include)
    assert.same(a.saved and a.include or b.include, persisted().scopes.default.include)
  end)

  it("does not reclaim or release a lock through a directory link", function()
    local Lock = require("scoper.lock")
    local target, alias = data .. "/actual", data .. "/alias"
    assert(vim.uv.fs_mkdir(target, 448))
    local name = "owner-" .. vim.fn.sha256(vim.uv.os_gethostname()):sub(1, 16) .. "-2147483647-1"
    assert.equals(0, vim.fn.writefile({}, target .. "/" .. name))
    local flags = Path.is_windows and { junction = true } or { dir = true }
    assert(vim.uv.fs_symlink(target, alias, flags))
    assert.is_nil(Lock.acquire(alias))
    assert.is_truthy(stat(target .. "/" .. name))
    Lock.release({ path = alias, owner = name })
    assert.is_truthy(stat(target .. "/" .. name))
    assert.same({ "actual", "alias" }, vim.fn.readdir(data))
  end)

  it("discards the staged lock when the owner marker cannot close", function()
    local Lock = require("scoper.lock")
    local close = vim.uv.fs_close
    vim.uv.fs_close = function(fd)
      assert(close(fd))
      return nil, "marker close failed"
    end
    local ok, lock, err = pcall(Lock.acquire, data .. "/test.lock")
    vim.uv.fs_close = close
    assert.is_true(ok)
    assert.is_nil(lock)
    assert.equals("marker close failed", err)
    assert.same({}, vim.fn.readdir(data))
  end)

  it("preserves locks whose owner cannot be identified as local", function()
    State.add_paths("initial")
    local lock = path .. ".lock"
    vim.fn.mkdir(lock)
    for _, name in ipairs({ "owner-2147483647-1", "owner-abcdef0123456789-2147483647-1" }) do
      local owner = lock .. "/" .. name
      vim.fn.writefile({}, owner)
      assert.is_false(State.save())
      assert.is_not_nil(stat(owner))
      assert.same({ "initial" }, persisted().scopes.default.include)
      vim.fn.delete(owner)
    end
  end)

  it("recovers a lock after its owning native editor exits during the write", function()
    State.add_paths("original")
    local before = vim.fn.readfile(path, "b")
    local ready, start = data .. "/owner.ready", data .. "/exit"
    local owner = child("crash", ready, start)
    assert.is_true(vim.wait(15000, function()
      return stat(ready) ~= nil
    end, 10))
    local _, _, edit = State.add_paths("recovered")
    assert.is_true(edit.applied)
    assert.is_false(edit.persisted)
    assert.is_true(State.snapshot().unsaved)
    assert.same({ "original", "recovered" }, State.active_scope().include)
    assert.is_not_nil(stat(path .. ".lock"))
    assert.same(before, vim.fn.readfile(path, "b"))

    assert.equals(0, vim.fn.writefile({ "exit" }, start))
    local result = owner:wait(15000)
    assert.equals(0, result.signal, result.stderr)
    assert.equals(42, result.code, result.stderr)
    assert.same(before, vim.fn.readfile(path, "b"))
    assert.is_not_nil(stat(path .. ".lock"))
    assert.is_true(State.save())
    assert.same({ "original", "recovered" }, persisted().scopes.default.include)
    assert.is_nil(stat(path .. ".lock"))
  end)

  it("releases the lock after a thrown write error", function()
    Util.atomic_write = function()
      error("simulated write failure")
    end
    State.add_paths("unsaved")
    assert.is_nil(stat(path .. ".lock"))
    Util.atomic_write = atomic
    assert.is_true(State.save())
    assert.same({ "unsaved" }, persisted().scopes.default.include)
  end)
end)
