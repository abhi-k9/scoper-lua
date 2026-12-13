local Scoper = require("scoper")
local State = require("scoper.state")
local Project = require("scoper.project_config")
local Path = require("scoper.path")

describe("global project lifecycle", function()
  local tmp, a, b, c, previous, data, notify, group, old_auto

  local function cd(cmd, dir)
    vim.cmd(cmd .. " " .. vim.fn.fnameescape(dir))
  end

  local function global()
    return Path.normalize(vim.fn.getcwd(-1, -1))
  end

  before_each(function()
    previous, data, notify, old_auto = global(), vim.env.XDG_DATA_HOME, vim.notify, vim.o.autochdir
    vim.notify = function() end
    vim.o.autochdir = false
    tmp = vim.fn.tempname()
    vim.fn.mkdir(tmp, "p")
    tmp = Path.normalize(vim.uv.fs_realpath(tmp))
    a, b, c = tmp .. "/A", tmp .. "/B space", tmp .. "/C"
    vim.env.XDG_DATA_HOME = tmp .. "/data"
    for _, dir in ipairs({ a, b, c }) do
      vim.fn.mkdir(dir .. "/src", "p")
    end
    vim.fn.writefile(
      { '{"version":1,"settings":{"picker":"telescope"},"enabled":true}' },
      Project.path(b)
    )
    cd("cd", a)
    group = vim.api.nvim_create_augroup("scoper_lifecycle_test", { clear = true })
    vim.cmd.runtime("plugin/scoper.lua")
  end)

  after_each(function()
    vim.o.autochdir = false
    vim.api.nvim_del_augroup_by_id(group)
    Scoper.dispose()
    vim.cmd("silent! tabonly!")
    vim.cmd("silent! %bwipeout!")
    cd("cd", previous)
    vim.notify, vim.env.XDG_DATA_HOME, vim.o.autochdir = notify, data, old_auto
    vim.fn.delete(tmp, "rf")
  end)

  local function events(callback)
    vim.api.nvim_create_autocmd("User", {
      group = group,
      pattern = "ScoperChanged",
      callback = function(event)
        callback(event.data)
      end,
    })
  end

  for _, local_dir in ipairs({ "lcd", "tcd" }) do
    it("follows the promotion of :" .. local_dir .. " without changing local overrides", function()
      Scoper.setup()
      local old = State.context()
      vim.cmd.tabnew()
      cd(local_dir, b)
      assert.equals(a, global())
      assert.equals(a, Scoper.status_snapshot().root)
      vim.fn.chdir(c)
      assert.equals(a, global())
      assert.equals(a, Scoper.snapshot().root)
      cd(local_dir, b)
      cd("cd", b)
      assert.equals(b, global())
      local status = Scoper.status_snapshot()
      assert.equals(b, status.root)
      assert.is_true(status.revision > old.revision)
      assert.is_true(status.enabled)
      assert.equals("telescope", Scoper.config.picker)
      vim.cmd.ScoperReload()
      assert.equals(b, Scoper.status_snapshot().root)
    end)
  end

  it(
    "reconciles before the first edit, context or database snapshot even without autocmds",
    function()
      Scoper.setup()
      Scoper.select_database("compile_commands.json")
      local old = State.context()
      cd("noautocmd cd", b)
      State.add_paths("src")
      assert.equals(Path.key(b), State.context().root)
      assert.is_nil(State.snapshot().database)
      cd("noautocmd cd", a)
      local restored = State.snapshot()
      assert.equals(a, restored.root)
      assert.equals(old.database, restored.database)
      assert.same({}, restored.definition.include)
      cd("lcd", b)
      vim.api.nvim_set_current_dir(b)
      assert.equals(Path.key(b), State.context().root)
      assert.same({ "src" }, Scoper.snapshot().definition.include)
    end
  )

  it("delivers one load to listeners at idle or when reload is the first command", function()
    Scoper.setup()
    local seen = {}
    events(function(event)
      assert.equals(event.root, Scoper.status_snapshot().root)
      seen[#seen + 1] = event.root
    end)
    cd("noautocmd cd", b)
    vim.api.nvim_exec_autocmds("SafeState", {})
    assert.same({ b }, seen)
    cd("noautocmd cd", c)
    vim.cmd.ScoperReload()
    assert.same({ b, c }, seen)
    assert.equals(c, Scoper.snapshot().root)
  end)

  it("keeps a fixed root and only resolves on a new global input or explicit reload", function()
    local count, selected = 0, a
    Scoper.setup({ project = { root = a } })
    cd("cd", b)
    assert.equals(a, Scoper.snapshot().root)
    Scoper.setup({
      project = {
        root = function(cwd)
          count = count + 1
          assert.equals(global(), cwd)
          assert.is_string(Scoper.status_snapshot().root)
          return selected
        end,
      },
    })
    local revision = Scoper.snapshot().revision
    for _ = 1, 100 do
      Scoper.status_snapshot()
      vim.api.nvim_exec_autocmds("SafeState", {})
    end
    selected = b
    cd("tcd", a)
    assert.equals(a, Scoper.snapshot().root)
    assert.equals(1, count)
    assert.equals(revision, Scoper.snapshot().revision)
    vim.cmd.ScoperReload()
    assert.equals(b, Scoper.snapshot().root)
    assert.equals(2, count)
    cd("noautocmd cd", c)
    assert.equals(b, State.root())
    assert.equals(3, count)
    assert.equals(revision + 1, Scoper.snapshot().revision)
  end)

  it("recovers after a failed resolver and handles reentrant reads, reload and cd", function()
    Scoper.setup()
    assert.has_error(function()
      Scoper.setup({
        project = {
          root = function()
            error("resolver failed")
          end,
        },
      })
    end)
    local nested, seen = nil, {}
    events(function(event)
      seen[#seen + 1] = Scoper.snapshot().root
      if event.root == b then
        nested = Scoper.reload({ force = true })
        Scoper.setup({ project = { root = a } })
        cd("noautocmd cd", c)
      end
    end)
    cd("noautocmd cd", b)
    assert.equals(c, Scoper.snapshot().root)
    assert.same({ b, c }, seen)
    assert.equals("busy", nested.reason)
    assert.is_false(nested.applied)
  end)

  it("restores both dirty projects and refuses to discard an unseen overlay", function()
    local function unsaved(pattern)
      local store = State.store()
      local original = store.save
      store.save = function()
        return false, "disk full", "io_error"
      end
      State.add_excludes(pattern)
      store.save = original
      assert.is_true(Scoper.snapshot().unsaved)
    end
    Scoper.setup()
    unsaved("local-a")
    cd("noautocmd cd", b)
    assert.is_true(Scoper.reload().applied)
    unsaved("local-b")
    cd("noautocmd cd", a)
    assert.equals("unsaved", Scoper.reload({ force = true }).reason)
    assert.same({ "local-a" }, Scoper.snapshot().definition.exclude)
    cd("noautocmd cd", b)
    assert.equals("unsaved", Scoper.reload().reason)
    assert.same({ "local-b" }, Scoper.snapshot().definition.exclude)
    assert.is_false(Scoper.reload_project_config(true))
    assert.is_true(Scoper.reload({ force = true }).applied)
    assert.is_false(Scoper.snapshot().unsaved)
    cd("cd", a)
    assert.is_true(Scoper.snapshot().unsaved)
    assert.same({ "local-a" }, Scoper.snapshot().definition.exclude)
  end)

  it("keeps Git worktree roots independent and honors a logical alias from a resolver", function()
    -- A linked worktree has a .git file rather than a directory.
    vim.fn.mkdir(a .. "/.git/worktrees/b", "p")
    vim.fn.writefile({ "gitdir: " .. a .. "/.git/worktrees/b" }, b .. "/.git")
    Scoper.setup({
      project = {
        root = function(cwd)
          return vim.fs.root(cwd, ".git")
        end,
      },
    })
    State.add_paths("src")
    cd("noautocmd cd", b .. "/src")
    assert.equals(b, Scoper.snapshot().root)
    assert.same({}, State.active_scope().include)
    local alias = tmp .. "/alias"
    if vim.uv.fs_symlink(a, alias, { dir = true }) then
      Scoper.setup({ project = { root = alias } })
      assert.equals(alias, Scoper.snapshot().root)
      assert.same({}, State.active_scope().include)
      vim.uv.fs_unlink(alias)
    end
    Scoper.setup({ project = { root = a } })
    assert.same({ "src" }, State.active_scope().include)
  end)

  it("ignores automatic buffer changes and releases its hooks on disposal", function()
    Scoper.setup()
    Scoper.setup()
    vim.fn.writefile({ "text" }, b .. "/buffer")
    vim.o.autochdir = true
    cd("edit", b .. "/buffer")
    assert.equals(a, Scoper.status_snapshot().root)
    vim.cmd.ScoperReload()
    assert.equals(a, Scoper.snapshot().root)
    vim.o.autochdir = false
    Scoper.dispose()
    Scoper.dispose()
    cd("cd", c)
    assert.equals(a, Scoper.snapshot().root)
    Scoper.setup()
    assert.equals(c, Scoper.snapshot().root)
    for _, event in ipairs({ "SafeState", "DirChanged" }) do
      assert.equals(1, #vim.api.nvim_get_autocmds({ group = "scoper_dir", event = event }))
    end
  end)
end)
