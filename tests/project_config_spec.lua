local Files = dofile("tests/fixtures/files.lua")
local Project = require("scoper.project_config")
local Scoper = require("scoper")
local State = require("scoper.state")
local Path = require("scoper.path")

describe("declarative project configuration", function()
  local root, other, previous, data, old_data, notify
  local function write(doc)
    vim.fn.writefile({ vim.json.encode(doc) }, Project.path(root))
  end
  before_each(function()
    root, other, data =
      Path.normalize(vim.fn.tempname()), Path.normalize(vim.fn.tempname()), vim.fn.tempname()
    previous, old_data, notify = vim.fn.getcwd(), vim.env.XDG_DATA_HOME, vim.notify
    vim.env.XDG_DATA_HOME = data
    vim.notify = function() end
    vim.fn.mkdir(root .. "/src", "p")
    vim.fn.mkdir(other, "p")
    vim.fn.chdir(root)
  end)
  after_each(function()
    pcall(vim.api.nvim_del_augroup_by_name, "scoper_dir")
    if package.loaded["scoper.lsp"] then require("scoper.lsp").dispose() end
    vim.fn.chdir(previous)
    vim.env.XDG_DATA_HOME, vim.notify = old_data, notify
    State.project_defaults, State.default_excludes = {}, {}
    for _, path in ipairs({ root, other, data }) do
      vim.fn.delete(path, "rf")
    end
  end)

  it("loads safe settings and initial scopes without writing the project file", function()
    write({
      version = 1,
      settings = { picker = "telescope", default_excludes = { "**/gen/**" } },
      scopes = { cpp = { include = { "src/**/*.cpp" } } },
      active = "cpp",
      enabled = true,
    })
    local before = vim.fn.readfile(Project.path(root))
    Scoper.setup({ default_excludes = { "old" } })
    assert.equals("telescope", Scoper.config.picker)
    assert.equals("cpp", State.active_name())
    assert.same({ "**/gen/**" }, State.active_scope().exclude)
    assert.is_true(State.is_in_scope(root .. "/src/main.cpp"))
    State.add_excludes("**/test/**")
    assert.same(before, vim.fn.readfile(Project.path(root)))
  end)

  it("leaves effective settings and unsaved edits untouched on refused import", function()
    Scoper.setup({ picker = "telescope" })
    State.add_paths("src")
    State.set_enabled(true)
    local save = State.store().save
    State.store().save = function()
      return false, "busy", "busy"
    end
    State.add_excludes("*.tmp")
    State.store().save = save
    write({ version = 1, settings = { picker = "auto" }, scopes = { default = { include = {} } } })
    local ok, err = Scoper.reload_project_config(true)
    assert.is_false(ok)
    assert.matches("unsaved", err)
    assert.equals("telescope", Scoper.config.picker)
    assert.is_true(Scoper.snapshot().unsaved)
    assert.is_false(Scoper.is_in_scope("src/file.tmp"))
    assert.is_true(State.save())
  end)

  it("preserves saved scopes until explicitly applying configured definitions", function()
    Scoper.setup({})
    State.add_paths("src")
    write({ version = 1, scopes = { default = { include = {}, exclude = { "**/gen/**" } } } })
    assert.is_true(Scoper.reload_project_config())
    assert.same({ "src" }, State.active_scope().include)
    assert.is_true(Scoper.reload_project_config(true))
    assert.same({}, State.active_scope().include)
    assert.same({ "**/gen/**" }, State.active_scope().exclude)
  end)

  it("switches project defaults without leaking settings across roots", function()
    write({ version = 1, settings = { picker = "telescope" } })
    Scoper.setup({})
    vim.cmd.cd(vim.fn.fnameescape(other))
    assert.equals("auto", Scoper.config.picker)
    assert.equals(other, State.root())
    vim.cmd.cd(vim.fn.fnameescape(root))
    assert.equals("telescope", Scoper.config.picker)
  end)

  it("reloads and imports only the currently resolved project's document", function()
    write({ version = 1, settings = { picker = "fzf" }, enabled = true })
    vim.fn.writefile(
      { '{"version":1,"settings":{"picker":"telescope"},"enabled":false}' },
      Project.path(other)
    )
    local selected = root
    Scoper.setup({ project = {
      root = function()
        return selected
      end,
    } })
    selected = other
    assert.is_true(Scoper.reload_project_config(true))
    assert.equals(other, State.root())
    assert.equals("telescope", Scoper.config.picker)
    assert.is_false(State.is_enabled())
  end)

  it("keeps the last valid document across a temporary opt-out", function()
    write({ version = 1, settings = { picker = "telescope" } })
    Scoper.setup({})
    Scoper.setup({ project_config = { enabled = false } })
    vim.fn.writefile({ "{" }, Project.path(root))
    Scoper.setup({})
    assert.equals("telescope", Scoper.config.picker)
  end)

  it("gives explicit personal overrides priority and supports opting out", function()
    write({ version = 1, settings = { picker = "telescope" } })
    Scoper.setup({ project_config = { overrides = { picker = "fzf" } } })
    assert.equals("fzf", Scoper.config.picker)
    Scoper.setup({ project_config = { enabled = false } })
    assert.equals("auto", Scoper.config.picker)
  end)

  it("validates and exports bounded LSP shutdown settings", function()
    local settings = { shutdown_timeout_ms = 8000, exit_timeout_ms = 20000 }
    assert.is_table(Project.validate({ version = 1, settings = { lsp = settings } }))
    for _, key in ipairs({ "shutdown_timeout_ms", "exit_timeout_ms" }) do
      for _, bad in ipairs({ 0, -1, 1.5, 600001, "5000" }) do
        assert.has_error(function()
          Project.validate({ version = 1, settings = { lsp = { [key] = bad } } })
        end)
      end
    end
    Scoper.setup({ lsp = settings })
    assert.is_true(Scoper.export_project_config(false))
    local doc = assert(Project.read(root))
    assert.equals(8000, doc.settings.lsp.shutdown_timeout_ms)
    assert.equals(20000, doc.settings.lsp.exit_timeout_ms)
  end)

  it("rejects malformed and executable settings without replacing working configuration", function()
    write({ version = 1, settings = { picker = "telescope" } })
    Scoper.setup({})
    for _, doc in ipairs({
      { version = 2 },
      { version = 1, settings = false },
      { version = 1, settings = { lsp = { cmd = { "bad" } } } },
      { version = 1, settings = { lsp = { query_drivers = { "*" } } } },
      { version = 1, scopes = { cpp = { include = { "[" } } } },
    }) do
      write(doc)
      assert.is_false(Scoper.reload_project_config())
      assert.equals("telescope", Scoper.config.picker)
    end
    vim.fn.writefile({ "{" }, Project.path(root))
    assert.is_false(Scoper.reload_project_config())
    Scoper.setup({})
    assert.equals("telescope", Scoper.config.picker)
  end)

  it("distinguishes JSON objects from empty arrays on reload", function()
    write({ version = 1 })
    Scoper.setup({})
    for _, json in ipairs({
      '{"version":1,"settings":[]}',
      '{"version":1,"settings":{"compilation_database":[]}}',
      '{"version":1,"scopes":{"default":[]}}',
    }) do
      vim.fn.writefile({ json }, Project.path(root))
      assert.is_false(Scoper.reload_project_config())
      assert.is_string(Scoper.project_config_status.error)
    end
    vim.fn.writefile(
      { '{"version":1,"settings":{"lsp":{},"default_excludes":[]}}' },
      Project.path(root)
    )
    assert.is_true(Scoper.reload_project_config())
    assert.is_nil(Scoper.project_config_status.error)
  end)

  it("round-trips a filesystem root as a literal include", function()
    local doc = { version = 1, scopes = { default = { include = { "/" } } } }
    local ok, err = Project.export(root, doc, false)
    assert.is_true(ok, err)
    assert.same(doc, (Project.read(root)))
  end)

  it("rejects invalid UTF-8 on both import and export", function()
    local doc =
      { version = 1, scopes = { main = { include = { string.char(255) }, exclude = {} } } }
    assert.is_false(Project.export(root, doc, false))
    assert.is_nil(vim.uv.fs_stat(Project.path(root)))
    write(doc)
    local config, err = Project.read(root)
    assert.is_nil(config)
    assert.matches("UTF%-8", err)
  end)

  it("exports readable config exclusively and only overwrites explicitly", function()
    Scoper.setup({})
    State.add_paths("src")
    State.set_database(root .. "/build/compile_commands.json")
    State.active_scope().foreign_id = "private"
    local ok, err = Scoper.export_project_config()
    assert.is_true(ok, err)
    assert.is_true(#vim.fn.readfile(Project.path(root)) > 5)
    local doc = assert(Project.read(root))
    assert.equals("build/compile_commands.json", doc.settings.compilation_database.path)
    assert.same({ "src" }, doc.scopes.default.include)
    assert.is_nil(doc.scopes.default.foreign_id)
    assert.equals("private", State.active_scope().foreign_id)
    assert.is_false(Scoper.export_project_config())
    assert.is_true(Scoper.export_project_config(true))
  end)

  it("refuses a config changed during the read and preserves effective settings", function()
    write({ version = 1, settings = { picker = "telescope" } })
    Scoper.setup({})
    local read = vim.uv.fs_read
    vim.uv.fs_read = function(...)
      local contents, err = read(...)
      vim.fn.writefile({ '{"version":1,"settings":{"picker":"fzf"}}' }, Project.path(root))
      return contents, err
    end
    local called, ok, err = pcall(Scoper.reload_project_config)
    vim.uv.fs_read = read
    assert.is_true(called)
    assert.is_false(ok)
    assert.is_truthy(err:find("changed while reading", 1, true))
    assert.equals("telescope", Scoper.config.picker)
    assert.is_true(Scoper.reload_project_config())
    assert.equals("fzf", Scoper.config.picker)
  end)

  it("does not clobber a competing editor's newly published config", function()
    local link = vim.uv.fs_link
    vim.uv.fs_link = function(source, target)
      vim.fn.writefile({ '{"version":1,"enabled":false}' }, target)
      return link(source, target)
    end
    local called, ok = pcall(Project.export, root, { version = 1, enabled = true }, false)
    vim.uv.fs_link = link
    assert.is_true(called)
    assert.is_false(ok)
    assert.is_false(assert(Project.read(root)).enabled)
    assert.same(
      {},
      Files.matching(root, "^" .. vim.pesc(vim.fs.basename(Project.path(root))) .. "%.tmp%.")
    )
  end)

  it("keeps an existing export intact on publication failure", function()
    write({ version = 1 })
    local before = vim.fn.readfile(Project.path(root))
    local rename = vim.uv.fs_rename
    vim.uv.fs_rename = function()
      return nil, "simulated failure"
    end
    local ok, err = Project.export(root, { version = 1, enabled = true }, true)
    vim.uv.fs_rename = rename
    assert.is_false(ok)
    assert.equals("simulated failure", err)
    assert.same(before, vim.fn.readfile(Project.path(root)))
  end)
end)
