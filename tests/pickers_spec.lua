-- tests/pickers_spec.lua
--
-- Unit tests for scoper.pickers. The pure helpers (the plain-vim :find
-- 'path' and shell quoting) are tested directly. Controlled
-- backend calls verify options and actual Telescope entry acceptance,
-- including the configured entry-maker hooks.
--
-- M._find_path must append the recursive "/**" glob to EVERY scope dir:
-- `table.concat(dirs, ",") .. "/**"` attaches it to the last one only, and
-- `:find` treats the others as non-recursive.

local pickers = require("scoper.pickers")
local State = require("scoper.state")
local Path = require("scoper.path")

describe("scoper.pickers._find_path", function()
  it("appends /** to EVERY dir, not just the last", function()
    assert.are.equal("/a/**,/b/**,/c/**", pickers._find_path({ "/a", "/b", "/c" }))
  end)

  it("handles a single dir", function()
    assert.are.equal("/only/**", pickers._find_path({ "/only" }))
  end)

  it("backslash-escapes spaces for 'path'", function()
    assert.are.equal([[/a\ b/dir/**]], pickers._find_path({ "/a b/dir" }))
  end)

  it("returns an empty string when there are no dirs", function()
    assert.are.equal("", pickers._find_path({}))
  end)
end)

describe("scoper.pickers._rg_exclude", function()
  it("shell-quotes the whole flag so globs reach ripgrep intact", function()
    -- cmd.exe on Windows (with 'shellslash' off), a POSIX shell elsewhere.
    local expected = vim.fn.has("win32") == 1 and [["--glob=!**/node_modules/**"]]
      or [['--glob=!**/node_modules/**']]
    assert.are.equal(expected, pickers._rg_exclude("**/node_modules/**"))
  end)

  it("quotes with the escaper it is given", function()
    local function escape(s)
      return "<" .. s .. ">"
    end
    assert.are.equal("<--glob=!build>", pickers._rg_exclude("build", escape))
  end)

  it("keeps a glob with a space as ONE shell word", function()
    local flag = pickers._rg_exclude("my dir/**")
    -- Round-trip through the shell's own word splitting: one argument out.
    -- cmd.exe has no such round trip; there the space must sit inside
    -- one pair of double quotes.
    if vim.fn.has("win32") == 0 then
      local out = vim.fn.systemlist("printf '%s\\n' " .. flag)
      assert.are.same({ "--glob=!my dir/**" }, out)
    else
      assert.are.equal([["--glob=!my dir/**"]], flag)
    end
  end)
end)

describe("scoper.pickers path escaping", function()
  it("_find_path escapes commas and spaces so :find sees one dir each", function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. "/a,b/sub", "p")
    vim.fn.mkdir(root .. "/c d", "p")
    vim.fn.writefile({ "x" }, root .. "/a,b/sub/t1.txt")
    vim.fn.writefile({ "x" }, root .. "/c d/t2.txt")
    local saved = vim.o.path
    vim.o.path = pickers._find_path({ root .. "/a,b", root .. "/c d" })
    local f1, f2 = vim.fn.findfile("t1.txt"), vim.fn.findfile("t2.txt")
    vim.o.path = saved
    vim.fn.delete(root, "rf")
    assert.is_truthy(f1:find("t1.txt", 1, true))
    assert.is_truthy(f2:find("t2.txt", 1, true))
  end)

  it("_vimgrep_pattern escapes only the unescaped delimiters", function()
    assert.are.equal([[abc\/def]], pickers._vimgrep_pattern("abc/def"))
    assert.are.equal([[abc\/def]], pickers._vimgrep_pattern([[abc\/def]]))
    assert.are.equal([[a\\\/b]], pickers._vimgrep_pattern([[a\\/b]]))
    assert.are.equal([[x|y "q"]], pickers._vimgrep_pattern([[x|y "q"]]))
  end)
end)

describe("scoper.pickers._rg_globs", function()
  local saved

  before_each(function()
    saved = Path.is_windows
  end)

  after_each(function()
    Path.is_windows = saved
  end)

  it("passes the excludes as written while every dir is inside the cwd", function()
    Path.is_windows = false
    local globs = { "**/gen/**", "build", "/out", "src/tmp" }
    assert.are.same(globs, pickers._rg_globs(globs, { "/p/src", "/p/lib" }, "/p"))
  end)

  it("anchors excludes below a dir outside the cwd, and the cwd's off its parents", function()
    Path.is_windows = false
    assert.are.same({
      "/build/**",
      "?*/**/build/**",
      "//w/build/ext/**/build/**",
      "src/gen",
      "//w/build/ext/src/gen",
    }, pickers._rg_globs({ "**/build/**", "src/gen" }, { "/p/src", "/w/build/ext" }, "/p"))
    assert.are.same(
      { "/x", "?*/**/x", "//w/o[[]1][{]a[}]/**/x" },
      pickers._rg_globs({ "x" }, { "/w/o[1]{a}" }, "/p")
    )
  end)

  it("keeps the cwd's forms off a drive on Windows", function()
    Path.is_windows = true
    assert.are.same(
      { "/*.o", "?/**/*.o", "?*[!:]/**/*.o", "d:/x/**/*.o" },
      pickers._rg_globs({ "*.o" }, { "d:/x" }, "c:/p")
    )
  end)

  it("makes an absolute exclude relative to the cwd or the outside dir it is in", function()
    Path.is_windows = true
    local excludes = { "C:/P/Vendor/**", "D:/Ext/gen", "e:/elsewhere/**", "c:/p" }
    assert.are.same(
      { "/Vendor/**", "d:/ext/gen", "/**" },
      pickers._rg_globs(excludes, { "c:/p/src", "d:/ext" }, "c:/p")
    )
  end)

  it("on Unix, anchors an absolute exclude in neither at each root", function()
    Path.is_windows = false
    assert.are.same(
      { "/vendor/**", "//w/ext/vendor/**", "/third/**" },
      pickers._rg_globs({ "/vendor/**", "/p/third/**" }, { "/p/src", "/w/ext" }, "/p")
    )
  end)
end)

-- A project (src/, src/gen/, and lib/ missing on purpose) as the global
-- cwd, in `sub` of a temp dir, with the state in another one.
local function setup_project(sub)
  local p = { base = vim.fn.tempname(), data = vim.fn.tempname(), prev = vim.fn.getcwd() }
  p.root = p.base .. (sub or "")
  p.env = vim.env.XDG_DATA_HOME
  vim.env.XDG_DATA_HOME = p.data
  vim.fn.mkdir(p.root .. "/src/gen", "p")
  vim.fn.chdir(p.root)
  State.load()
  State.add_paths("src")
  State.add_excludes("**/gen/**")
  return p
end

local function teardown_project(p)
  vim.fn.chdir(p.prev)
  vim.env.XDG_DATA_HOME = p.env
  vim.fn.delete(p.base, "rf")
  vim.fn.delete(p.data, "rf")
end

-- Retain enough native path identity to diagnose platform-only scope failures.
local function scope_details()
  local files, matcher = {}, State.matcher()
  local root, query = State.root(), State.query()
  local buffers = vim.api.nvim_list_bufs()
  for i = math.max(1, #buffers - 7), #buffers do
    local name = vim.api.nvim_buf_get_name(buffers[i])
    if name ~= "" then
      files[#files + 1] = { name = name, real = vim.uv.fs_realpath(name), included = matcher(name) }
    end
  end
  return vim.json.encode({
    root = root,
    real_root = vim.uv.fs_realpath(root),
    roots = query.roots,
    missing = query.missing,
    entries = vim.fn.readdir(root),
    scope = State.active_scope(),
    files = files,
  })
end

describe("scoper.pickers scope context", function()
  local p

  before_each(function()
    p = setup_project()
  end)

  after_each(function()
    teardown_project(p)
  end)

  it("treats scoping off as everything in scope", function()
    local ctx = pickers._context()
    assert.equals("all", ctx.name)
    assert.is_nil(ctx.dirs)
    assert.are.same({}, ctx.excludes)
  end)

  it("retains excludes when the include list is empty", function()
    State.set_enabled(true)
    State.clear_active()
    assert.same({ Path.normalize(p.root) }, pickers._context().dirs)
    assert.is_false(pickers._context().in_scope(p.root .. "/src/gen/hidden.c"))
  end)

  it("uses the include dirs and excludes while scoping is on", function()
    State.set_enabled(true)
    local ctx = pickers._context()
    assert.are.same({ Path.normalize(p.root .. "/src") }, ctx.dirs)
    assert.are.same({ "**/gen/**" }, ctx.excludes)
  end)

  it("refuses to search a scope whose includes don't exist", function()
    State.set_enabled(true)
    State.clear_active()
    State.add_paths("lib")
    local orig, level = vim.notify, nil
    vim.notify = function(_, l)
      level = l
    end
    local ctx = pickers._context()
    vim.notify = orig
    assert.is_nil(ctx)
    assert.equals(vim.log.levels.WARN, level)
  end)
end)

describe("scoper.pickers with fzf-lua", function()
  local p, saved, got

  -- fzf can execute in an ancestor when the project name contains expand()
  -- syntax. Both command forms must still return the same project-relative rows.
  local function ancestor_cwd(cwd)
    local project = Path.normalize(p.root)
    if project:find("[$*`?%[{]") then
      assert.is_true(Path.is_under(project, cwd))
      assert.is_nil(cwd:find("[$*`?%[{]"))
      return true
    end
    assert.equals(project, cwd)
    return false
  end

  local function run_files(opts)
    ancestor_cwd(opts.cwd)
    local cwd, local_dir = vim.fn.getcwd(), vim.fn.haslocaldir()
    vim.cmd.lcd(vim.fn.fnameescape(opts.cwd))
    local ok, files = pcall(vim.fn.systemlist, opts.cmd)
    local code = vim.v.shell_error
    vim.cmd[local_dir == 0 and "cd" or "lcd"](vim.fn.fnameescape(cwd))
    assert.is_true(ok, files)
    assert.equals(0, code, table.concat(files, "\n"))
    local rows = {}
    for _, file in ipairs(files) do
      if not opts.fn_transform or opts.fn_transform(file, opts) then
        rows[#rows + 1] = Path.relative(Path.absolute(file, opts.cwd), Path.normalize(p.root))
      end
    end
    return rows
  end

  local function escape(s)
    return "<" .. s .. ">"
  end
  local case = Path.is_windows and " --glob-case-insensitive" or ""

  before_each(function()
    p = setup_project()
    saved = {
      fzf = package.loaded["fzf-lua"],
      libuv = package.loaded["fzf-lua.libuv"],
      make_entry = package.loaded["fzf-lua.make_entry"],
      executable = vim.fn.executable,
    }
    got = {}
    package.loaded["fzf-lua"] = {
      files = function(opts)
        got.files = opts
      end,
      live_grep = function(opts)
        got.grep = opts
      end,
    }
    package.loaded["fzf-lua.make_entry"] = {
      file = function(line)
        return line
      end,
    }
    package.loaded["fzf-lua.libuv"] = { shellescape = escape }
    vim.fn.executable = function(name)
      return name == "rg" and 1 or 0
    end
  end)

  after_each(function()
    package.loaded["fzf-lua"], package.loaded["fzf-lua.libuv"] = saved.fzf, saved.libuv
    package.loaded["fzf-lua.make_entry"] = saved.make_entry
    vim.fn.executable = saved.executable
    teardown_project(p)
  end)

  it("finds in the whole project while scoping is off", function()
    pickers.find()
    assert.are.equal(
      "rg --files --color=never --hidden --follow"
        .. case
        .. " <--glob=!.git>"
        .. (ancestor_cwd(got.files.cwd) and " -- " .. escape(Path.normalize(p.root)) or ""),
      got.files.cmd
    )
    assert.are.equal("Find [all]> ", got.files.prompt)
  end)

  it("finds in the scope's dirs with its excludes while scoping is on", function()
    State.set_enabled(true)
    pickers.find()
    assert.are.equal(
      "rg --files --color=never --hidden --follow"
        .. case
        .. " <--glob=!.git>"
        .. (
          ancestor_cwd(got.files.cwd) and " -- " .. escape(Path.normalize(p.root .. "/src"))
          or " <--glob=!**/gen/**> -- <src>"
        ),
      got.files.cmd
    )
  end)

  it("hands fd the excludes and the dirs when there is no ripgrep", function()
    vim.fn.executable = function(name)
      return name == "fd" and 1 or 0
    end
    State.set_enabled(true)
    pickers.find()
    if ancestor_cwd(got.files.cwd) then
      assert.equals(
        "fd --color=never --type f --type l --hidden --follow --exclude <.git> -- . "
          .. escape(Path.normalize(p.root .. "/src")),
        got.files.cmd
      )
      assert.is_function(got.files.fn_transform)
      return
    end
    assert.is_nil(got.files.cmd)
    assert.are.equal(
      "--color=never --type f --type l --hidden --follow --exclude <.git> --exclude <**/gen/**>",
      got.files.fd_opts
    )
    assert.are.same({ Path.normalize(p.root .. "/src") }, got.files.search_paths)
  end)

  it("doesn't follow directory links with vim.g.scoper_follow_links = false", function()
    vim.g.scoper_follow_links = false
    pickers.find()
    vim.g.scoper_follow_links = nil
    assert.is_nil(got.files.cmd:find("--follow", 1, true), got.files.cmd)
  end)

  it("greps with -e last, so a query starting with '-' stays a pattern", function()
    State.set_enabled(true)
    pickers.grep("-Wall")
    assert.are.equal("-Wall", got.grep.query)
    local ending = ancestor_cwd(got.grep.cwd) and " --with-filename -e" or " <--glob=!**/gen/**> -e"
    assert.is_true(vim.endswith(got.grep.rg_opts, case .. ending))
    assert.are.same({ Path.normalize(p.root .. "/src") }, got.grep.search_paths)
  end)

  it("greps the whole project while scoping is off", function()
    pickers.grep()
    assert.is_nil(got.grep.search_paths)
    assert.is_nil(got.grep.rg_opts:find("gen", 1, true))
  end)

  it("hands ripgrep an absolute exclude relative to the project", function()
    State.add_excludes(Path.normalize(p.root) .. "/src/gen")
    State.set_enabled(true)
    pickers.grep()
    if ancestor_cwd(got.grep.cwd) then
      assert.is_function(got.grep.fn_transform)
      assert.equals("-- " .. escape(Path.normalize(p.root .. "/src")), got.grep.filespec)
    else
      assert.is_true(vim.endswith(got.grep.rg_opts, " <--glob=!**/gen/**> <--glob=!/src/gen> -e"))
    end
  end)

  it("keeps project-relative excludes after :lcd or :tcd", function()
    State.add_excludes("src/gen")
    State.set_enabled(true)
    for _, command in ipairs({ "lcd", "tcd" }) do
      vim.cmd[command](vim.fn.fnameescape(p.root .. "/src"))
      pickers.find()
      pickers.grep()
      assert.equals(got.files.cwd, got.grep.cwd)
      if ancestor_cwd(got.files.cwd) then
        assert.is_truthy(got.files.cmd:find(escape(Path.normalize(p.root .. "/src")), 1, true))
        assert.is_nil(got.files.fn_transform(p.root .. "/src/gen/block.c", {}))
      else
        assert.is_truthy(got.files.cmd:find("<src>", 1, true))
        assert.is_truthy(got.files.cmd:find("<--glob=!src/gen>", 1, true))
      end
      vim.cmd.cd(vim.fn.fnameescape(p.root))
    end
  end)

  it("runs ripgrep from the project even when the caller has :lcd", function()
    if saved.executable("rg") ~= 1 then
      pending("ripgrep is required for the integration check")
      return
    end
    vim.fn.writefile({ "generated" }, p.root .. "/src/gen/a.c")
    vim.fn.writefile({ "keep" }, p.root .. "/src/keep.c")
    State.remove_excludes("**/gen/**")
    State.add_excludes("src/gen")
    State.set_enabled(true)
    vim.cmd.lcd(vim.fn.fnameescape(p.root .. "/src"))
    local opts = pickers._fzf_files_opts(pickers._context(), vim.fn.shellescape)
    assert.are.same({ "src/keep.c" }, run_files(opts))
    assert.is_false(State.is_in_scope(p.root .. "/src/gen/a.c"))
    vim.cmd.cd(vim.fn.fnameescape(p.root))
  end)

  it("visits nested operands once and still enters explicitly ignored roots", function()
    if saved.executable("rg") ~= 1 then
      pending("ripgrep is required")
      return
    end
    local cwd = Path.normalize(p.root)
    local ctx = { cwd = cwd, name = "overlap", excludes = {}, dirs = { cwd .. "/src" } }
    for _, sub in ipairs({ "lib[1]", "ignored" }) do
      local dir = cwd .. "/src/" .. sub
      ctx.dirs[#ctx.dirs + 1] = dir
      vim.fn.mkdir(dir, "p")
      vim.fn.writefile({ "hit" }, dir .. "/a.c")
    end
    vim.fn.writefile({ "ignored/" }, cwd .. "/src/.ignore")
    local opts = pickers._fzf_files_opts(ctx, vim.fn.shellescape)
    local rows = run_files(opts)
    local counts = {}
    for _, row in ipairs(rows) do
      counts[row] = (counts[row] or 0) + 1
    end
    assert.equals(1, counts["src/ignored/a.c"])
    assert.equals(opts.cwd == cwd and 1 or 2, counts["src/lib[1]/a.c"])
  end)

  it("treats a leading-dash include as a directory, never a ripgrep option", function()
    if saved.executable("rg") ~= 1 then
      pending("ripgrep is required for the integration check")
      return
    end
    vim.fn.mkdir(p.root .. "/-U", "p")
    vim.fn.writefile({ "in scope" }, p.root .. "/-U/scoped.c")
    vim.fn.writefile({ "outside scope" }, p.root .. "/src/outside.c")
    State.clear_active()
    State.add_paths("-U")
    State.set_enabled(true)
    local opts = pickers._fzf_files_opts(pickers._context(), vim.fn.shellescape)
    assert.are.same({ "-U/scoped.c" }, run_files(opts))
  end)
end)

describe("scoper.pickers with telescope", function()
  local p, saved, got, config
  local module_names = {
    "telescope.builtin",
    "telescope.actions.state",
    "telescope.config",
    "telescope.make_entry",
    "telescope.utils",
  }

  before_each(function()
    p = setup_project()
    saved = { modules = {}, picker = vim.g.scoper_picker, notify = vim.notify }
    for _, name in ipairs(module_names) do
      saved.modules[name] = package.loaded[name]
    end
    got = { notifications = {} }
    config = { values = { disable_devicons = true }, pickers = {} }
    package.loaded["telescope.config"] = config
    package.loaded["telescope.utils"] = {
      path_expand = function(path)
        return path
      end,
    }
    package.loaded["telescope.make_entry"] = {
      gen_from_file = function(opts)
        got.file_maker_opts = opts
        return function(line)
          return { filename = line, path = Path.absolute(line, opts.cwd), value = line }
        end
      end,
      gen_from_vimgrep = function(opts)
        got.grep_maker_opts = opts
        -- Native Telescope determines output mode AFTER additional_args runs.
        local filenames_only = opts.__matches
        return function(line)
          local file = filenames_only and line or line:match("^(.-):%d+:%d+:")
          if file then
            return { filename = file, path = Path.absolute(file, opts.cwd), value = line }
          end
        end
      end,
    }
    package.loaded["telescope.builtin"] = {
      find_files = function(opts)
        got.find = vim.tbl_extend("force", config.pickers.find_files or {}, opts)
      end,
      live_grep = function(opts)
        got.grep = vim.tbl_extend("force", config.pickers.live_grep or {}, opts)
        got.args = got.grep.additional_args(got.grep)
        for _, arg in ipairs(got.args) do
          if arg == "--files-with-matches" then got.grep.__matches = true end
        end
      end,
    }
    package.loaded["telescope.actions.state"] = {}
    vim.notify = function(message, level)
      table.insert(got.notifications, { message = message, level = level })
    end
    vim.g.scoper_picker = "telescope"
  end)

  after_each(function()
    for _, name in ipairs(module_names) do
      package.loaded[name] = saved.modules[name]
    end
    vim.g.scoper_picker, vim.notify = saved.picker, saved.notify
    teardown_project(p)
  end)

  local function found(path)
    return got.find.entry_maker(path)
  end
  local function grepped(path)
    return got.grep.entry_maker(path .. ":1:1:needle")
  end

  it("passes dash-leading Telescope search roots as path operands", function()
    vim.fn.mkdir(p.root .. "/-U", "p")
    vim.fn.writefile({ "needle" }, p.root .. "/-U/in.c")
    State.clear_active()
    State.add_paths("-U")
    State.set_enabled(true)
    pickers.find()
    pickers.grep("needle")
    assert.same({ "./-U" }, got.find.search_dirs)
    assert.same(got.find.search_dirs, got.grep.search_dirs)
  end)

  it("drops .git and excluded entries while retaining valid file entries", function()
    State.set_enabled(true)
    pickers.find()
    assert.is_nil(found("src/.git/config"))
    assert.is_nil(found("src/gen/x.c"))
    assert.equals("src/x.c", found("src/x.c").filename)
    assert.is_nil(found("outside/x.c"))
    assert.are.same({ "src" }, got.find.search_dirs)
  end)

  it("applies exclude-only scopes to both find and grep", function()
    State.set_enabled(true)
    State.clear_active()
    State.add_excludes("**/gen/**")
    pickers.find()
    pickers.grep("needle")
    assert.same({ "." }, got.find.search_dirs)
    assert.same({ "." }, got.grep.search_dirs)
    for _, entry in ipairs({ found, grepped }) do
      assert.is_nil(entry("src/gen/hidden.c"))
      assert.is_not_nil(entry("src/main.c"))
      assert.is_not_nil(entry("other/main.c"))
    end
  end)

  it("follows directory links unless vim.g.scoper_follow_links is false", function()
    pickers.find()
    assert.is_true(got.find.follow)
    vim.g.scoper_follow_links = false
    pickers.find()
    vim.g.scoper_follow_links = nil
    assert.is_false(got.find.follow)
  end)

  it("ignores ancestors above the project when matching excludes", function()
    teardown_project(p)
    p = setup_project("/build/proj")
    State.add_excludes("**/build/**")
    State.set_enabled(true)
    pickers.grep()
    assert.are.same({ "src" }, got.grep.search_dirs)
    assert.is_not_nil(grepped("src/x.c"))
    assert.is_nil(grepped("src/build/x.c"))
  end)

  it("matches excludes below an outside include, never above it", function()
    teardown_project(p)
    p = setup_project("/project")
    local ext = Path.normalize(p.base .. "/build/ext")
    vim.fn.mkdir(ext, "p")
    State.add_paths(ext)
    State.add_excludes("**/build/**")
    State.set_enabled(true)
    pickers.grep()
    assert.is_not_nil(grepped(ext .. "/a.c"))
    assert.is_nil(grepped(ext .. "/sub/build/a.c"))
    assert.is_nil(grepped("src/build/x.c"))
  end)

  it("accepts all project entries while scoping is off", function()
    pickers.grep()
    assert.is_nil(got.grep.search_dirs)
    assert.is_not_nil(grepped("src/gen/x.c"))
    assert.is_not_nil(grepped("root.c"))
  end)

  it("honors brace alternatives and negated character classes", function()
    State.add_excludes({ "src/{gen,tmp}/**", "src/[!a]*.c" })
    State.set_enabled(true)
    pickers.find()
    assert.is_nil(found("src/gen/x.c"))
    assert.is_nil(found("src/tmp/x.c"))
    assert.is_nil(found("src/b.c"))
    assert.is_not_nil(found("src/a.c"))
    assert.is_not_nil(found("src/generated/x.c"))
    pickers.grep()
    assert.is_nil(grepped("src/tmp/x.c"))
    assert.is_nil(grepped("src/b.c"))
    assert.is_not_nil(grepped("src/a.c"))
  end)

  it("captures the scope for the lifetime of both pickers", function()
    State.set_enabled(true)
    pickers.find()
    pickers.grep()
    State.remove_excludes({ "**/gen/**" })
    State.add_excludes({ "src/a.c" })
    assert.is_nil(found("src/gen/x.c"))
    assert.is_nil(grepped("src/gen/x.c"))
    assert.is_not_nil(found("src/a.c"))
    assert.is_not_nil(grepped("src/a.c"))
  end)

  it("preserves configured file entry makers, their entries and nil drops", function()
    local entry = { filename = "src/a.c", custom = true }
    config.pickers.find_files = {
      entry_maker = function(line)
        if line == "keep" then return entry end
        if line == "excluded" then return { filename = "src/gen/x.c" } end
      end,
    }
    State.set_enabled(true)
    pickers.find()
    assert.is_true(rawequal(entry, found("keep")))
    assert.is_nil(found("excluded"))
    assert.is_nil(found("drop"))
    assert.is_nil(got.file_maker_opts)
  end)

  it("passes configured options to the default file entry maker", function()
    config.pickers.find_files = { file_entry_encoding = "latin1" }
    pickers.find()
    assert.is_not_nil(found("src/a.c"))
    assert.equals("latin1", got.file_maker_opts.file_entry_encoding)
    assert.is_true(got.file_maker_opts.disable_devicons)
  end)

  it("preserves configured grep makers and additional_args callbacks", function()
    local entry = { filename = "src/a.c", custom = true }
    local args = { "--fixed-strings" }
    config.pickers.live_grep = {
      entry_maker = function(line)
        return line == "keep" and entry or nil
      end,
      additional_args = function(opts)
        assert.equals(Path.normalize(p.root), opts.cwd)
        return args
      end,
    }
    State.set_enabled(true)
    pickers.grep()
    assert.is_true(rawequal(args, got.args))
    assert.is_true(rawequal(entry, got.grep.entry_maker("keep")))
    assert.is_nil(got.grep.entry_maker("drop"))
    assert.is_nil(got.grep_maker_opts)
  end)

  it("builds the default grep maker after Telescope determines filename-only mode", function()
    config.pickers.live_grep = { additional_args = { "--files-with-matches" } }
    State.set_enabled(true)
    pickers.grep()
    assert.is_nil(got.grep_maker_opts)
    assert.equals("src/a.c", got.grep.entry_maker("src/a.c").filename)
    assert.is_nil(got.grep.entry_maker("src/gen/a.c"))
  end)

  it("refuses paths Telescope would expand before starting a search", function()
    package.loaded["telescope.utils"].path_expand = function(path)
      return path == State.root() and path .. "/different" or path
    end
    pickers.find()
    pickers.grep()
    assert.is_nil(got.find)
    assert.is_nil(got.grep)
    assert.equals(2, #got.notifications)
    assert.equals(vim.log.levels.WARN, got.notifications[1].level)
    assert.is_truthy(
      got.notifications[1].message:find("cannot preserve the literal directory", 1, true)
    )
  end)

  it("refuses an expanded search directory even when cwd remains literal", function()
    package.loaded["telescope.utils"].path_expand = function(path)
      return path == "src" and "different" or path
    end
    State.set_enabled(true)
    pickers.find()
    assert.is_nil(got.find)
    assert.equals(1, #got.notifications)
  end)

  it("shows literal full paths without expanding environment variables", function()
    pickers.find()
    local shown, mapping
    local path = p.root .. "/$HOME/file.c"
    package.loaded["telescope.actions.state"] = {
      get_selected_entry = function()
        return { path = path }
      end,
      get_current_picker = function()
        return {
          prompt_border = {
            change_title = function(_, title)
              shown = title
            end,
          },
        }
      end,
    }
    got.find.attach_mappings(0, function(_, key, callback)
      if key == "<M-p>" then mapping = callback end
    end)
    mapping()
    assert.equals(Path.normalize(path), shown)
  end)

  it("registers path and native help keys through map, keeping defaults", function()
    pickers.find()
    local maps = {}
    local keep = got.find.attach_mappings(0, function(modes, key)
      table.insert(maps, { modes = modes, key = key })
    end)
    assert.is_true(keep)
    assert.are.same({
      { modes = { "i", "n" }, key = "<M-p>" },
      { modes = { "i", "n" }, key = "<F1>" },
      { modes = "n", key = "g?" },
    }, maps)
  end)

  it("retains the project root and scope after a window-local directory change", function()
    State.set_enabled(true)
    vim.cmd.lcd(vim.fn.fnameescape(p.root .. "/src"))
    pickers.find()
    pickers.grep()
    assert.equals(Path.normalize(p.root), got.find.cwd)
    assert.equals(Path.normalize(p.root), got.grep.cwd)
    assert.are.same({ "src" }, got.find.search_dirs)
    assert.is_nil(found("src/gen/a.c"))
    assert.is_nil(grepped("src/gen/a.c"))
    vim.cmd.cd(vim.fn.fnameescape(p.root))
  end)
end)

describe("scoper.pickers plain-vim grep", function()
  local p

  before_each(function()
    p = setup_project()
    vim.fn.writefile({ "needle" }, p.root .. "/src/a.c")
    vim.fn.writefile({ "needle" }, p.root .. "/src/gen/b.c")
  end)

  after_each(function()
    vim.cmd("cclose")
    vim.fn.setqflist({}, "r")
    teardown_project(p)
  end)

  local function hits()
    return vim.tbl_map(function(item)
      return vim.fs.basename(vim.api.nvim_buf_get_name(item.bufnr))
    end, vim.fn.getqflist())
  end

  it("drops matches in excluded files from the quickfix list", function()
    State.set_enabled(true)
    pickers.grep("needle")
    assert.are.same({ "a.c" }, hits(), scope_details())
  end)

  it("takes slashes, escaped slashes, bars and quotes as part of the pattern", function()
    vim.fn.writefile({ 'abc/def x|y "q"' }, p.root .. "/src/s.c")
    State.set_enabled(true)
    for _, pat in ipairs({ "abc/def", [[abc\/def]], "x|y", '"q"' }) do
      vim.fn.setqflist({}, "r")
      pickers.grep(pat)
      assert.are.same({ "s.c" }, hits(), pat .. " " .. scope_details())
    end
  end)

  it("searches the whole project with scoping off after :lcd", function()
    vim.fn.writefile({ "needle" }, p.root .. "/root.c")
    vim.cmd.lcd(vim.fn.fnameescape(p.root .. "/src"))
    pickers.grep("needle")
    local found = hits()
    table.sort(found)
    assert.are.same({ "a.c", "b.c", "root.c" }, found)
    vim.cmd.cclose()
    vim.cmd.cd(vim.fn.fnameescape(p.root))
  end)
end)

describe("scoper.pickers plain-vim find", function()
  local p

  before_each(function()
    p = setup_project()
    vim.fn.mkdir(p.root .. "/src/gen", "p")
    vim.fn.writefile({ "x" }, p.root .. "/src/gen/dup.h")
    vim.fn.writefile({ "x" }, p.root .. "/src/gen/only.h")
  end)

  after_each(function()
    teardown_project(p)
  end)

  it("skips files the scope's excludes hide", function()
    vim.fn.mkdir(p.root .. "/src/inc", "p")
    vim.fn.writefile({ "x" }, p.root .. "/src/inc/dup.h")
    State.set_enabled(true)
    local file, found = pickers._find_in_scope(pickers._context(), "dup.h")
    assert.are.equal(2, found)
    assert.are.equal(
      Path.key(Path.expand_short(Path.normalize(p.root .. "/src/inc/dup.h"), {})),
      Path.key(Path.expand_short(Path.normalize(file), {})),
      scope_details()
    )
    assert.is_nil((pickers._find_in_scope(pickers._context(), "only.h")))
  end)

  it("leaves 'path' alone while the prompt is open and after it", function()
    State.set_enabled(true)
    local saved_input, pending = vim.ui.input, nil
    vim.ui.input = function(_, cb)
      pending = cb
    end
    local before = vim.o.path
    pickers.find()
    assert.are.equal(before, vim.o.path)
    vim.ui.input = saved_input
    pending(nil)
    assert.are.equal(before, vim.o.path)
  end)
end)

describe("scoper.pickers replace", function()
  it("refuses restricted replacement before starting any backend operation", function()
    local p = setup_project()
    State.set_enabled(true)
    local saved, opened, msg = package.loaded["grug-far"], false, nil
    package.loaded["grug-far"] = {
      open = function()
        opened = true
      end,
    }
    local notify = vim.notify
    vim.notify = function(m)
      msg = m
    end
    for _, excludes in ipairs({ {}, { "src/gen" }, { "old stuff" } }) do
      State.remove_excludes(vim.deepcopy(State.active_scope().exclude))
      State.add_excludes(excludes)
      pickers.replace({ search = "needle", replacement = "changed" })
      assert.is_false(opened)
      assert.is_truthy(msg and msg:find("scoped replace is unavailable", 1, true), msg)
    end
    vim.notify, package.loaded["grug-far"] = notify, saved
    teardown_project(p)
  end)

  it("preserves ordinary unscoped grug-far behavior and caller directory", function()
    local p = setup_project()
    local saved, got = package.loaded["grug-far"], nil
    vim.cmd.lcd(vim.fn.fnameescape(p.root .. "/src"))
    package.loaded["grug-far"] = {
      open = function(opts)
        got = opts
      end,
    }
    pickers.replace({ search = "needle" })
    assert.are.same({ prefills = { search = "needle" } }, got)
    assert.equals(Path.normalize(p.root .. "/src"), Path.normalize(vim.fn.getcwd()))
    vim.cmd.cd(vim.fn.fnameescape(p.root))
    package.loaded["grug-far"] = saved
    teardown_project(p)
  end)
end)
