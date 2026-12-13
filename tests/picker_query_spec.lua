local Files = dofile("tests/fixtures/files.lua")
local State = require("scoper.state")
local Pickers = require("scoper.pickers")
local Path = require("scoper.path")

describe("shared scope queries in pickers", function()
  local root, previous, data, saved

  before_each(function()
    root, previous, data = vim.fn.tempname(), vim.fn.getcwd(), vim.env.XDG_DATA_HOME
    vim.fn.mkdir(root .. "/project/src/inc", "p")
    vim.fn.mkdir(root .. "/data", "p")
    vim.fn.writefile({ "needle" }, root .. "/project/src/one.c")
    vim.fn.writefile({ "needle" }, root .. "/project/src/two.c")
    vim.fn.writefile({ "needle" }, root .. "/project/src/inc/one.h")
    vim.env.XDG_DATA_HOME = root .. "/data"
    vim.cmd.cd(vim.fn.fnameescape(root .. "/project"))
    State.load({ quiet = true })
    State.clear_active()
    State.set_enabled(true)
    saved = {}
    for _, mod in ipairs({ "fzf-lua", "fzf-lua.make_entry", "fzf-lua.path", "telescope.builtin" }) do
      saved[mod] = package.loaded[mod]
      package.loaded[mod] = nil
    end
  end)

  after_each(function()
    for mod, value in pairs(saved) do
      package.loaded[mod] = value
    end
    for _, mod in ipairs({ "fzf-lua", "fzf-lua.make_entry", "fzf-lua.path", "telescope.builtin" }) do
      package.loaded[mod] = saved[mod]
    end
    vim.cmd("silent! cclose")
    vim.fn.setqflist({}, "r")
    vim.cmd("silent! %bwipeout!")
    vim.cmd.cd(vim.fn.fnameescape(previous))
    vim.env.XDG_DATA_HOME = data
    State.load({ quiet = true })
    vim.fn.delete(root, "rf")
  end)

  local function save_external_change(update)
    local path = Files.state_file()
    local contents = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
    update(contents)
    assert.is_true(require("scoper.util").atomic_write(path, { vim.json.encode(contents) }))
  end

  it(
    "refreshes saved changes before the first search can reject an obsolete missing root",
    function()
      State.add_paths("missing-old-root")
      save_external_change(function(contents)
        contents.active = "remote"
        contents.scopes.remote = { include = { "src/two.c" }, exclude = { "**/*.h" } }
      end)

      local ctx = Pickers._context()
      assert.is_not_nil(ctx)
      assert.equals("remote", ctx.name)
      assert.same({ Path.normalize(root .. "/project/src/two.c") }, ctx.dirs)
      assert.same({ "**/*.h" }, ctx.excludes)
      assert.is_true(ctx.in_scope("src/two.c"))
      assert.is_false(ctx.in_scope("src/one.c"))
      assert.same(State.context(), ctx.context)
      assert.is_not_nil((Pickers._find_in_scope(ctx, "two.c")))
      assert.is_nil((Pickers._find_in_scope(ctx, "one.c")))
    end
  )

  it("honors an externally saved restriction before the first replace invocation", function()
    save_external_change(function(contents)
      contents.scopes.default.include = { "src/one.c" }
    end)
    local previous_grug, opened = package.loaded["grug-far"], false
    package.loaded["grug-far"] = {
      open = function()
        opened = true
      end,
    }
    local ok, err = pcall(Pickers.replace)
    package.loaded["grug-far"] = previous_grug
    assert.is_true(ok, err)
    assert.is_false(opened, "A restricted scope must refuse replacement on the first call")
    assert.same({ "src/one.c" }, State.active_scope().include)
  end)

  it("accepts a single file include and keeps exact native find/grep results", function()
    State.add_paths("src/one.c")
    local ctx = Pickers._context()
    assert.same({ Path.normalize(root .. "/project/src/one.c") }, ctx.dirs)
    local file = Pickers._find_in_scope(ctx, "one.c")
    assert.equals(Path.key(root .. "/project/src/one.c"), Path.key(file))
    assert.is_nil((Pickers._find_in_scope(ctx, "two.c")))
    Pickers.grep("needle")
    local hits = vim.fn.getqflist()
    assert.equals(1, #hits)
    -- Native Windows buffers expand 8.3 temp-directory aliases. Compare the
    -- same logical filename without resolving symlinks in scope membership.
    assert.equals(
      Path.key(Path.expand_short(file, {})),
      Path.key(Path.expand_short(vim.api.nvim_buf_get_name(hits[1].bufnr), {}))
    )
  end)

  it("bounds a glob by its literal ancestor and filters native matches exactly", function()
    State.add_paths("src/**/*.h")
    local ctx = Pickers._context()
    assert.same({ Path.normalize(root .. "/project/src") }, ctx.dirs)
    assert.is_true(ctx.in_scope("src/inc/one.h"))
    assert.is_false(ctx.in_scope("src/one.c"))
    assert.is_nil((Pickers._find_in_scope(ctx, "one.c")))
    assert.is_not_nil((Pickers._find_in_scope(ctx, "one.h")))
    Pickers.grep("needle")
    local hits = vim.fn.getqflist()
    assert.equals(1, #hits)
    assert.equals("one.h", vim.fs.basename(vim.api.nvim_buf_get_name(hits[1].bufnr)))
  end)

  it("filters fzf file rows with a captured predicate before decoration", function()
    State.add_paths("src/**/*.h")
    local ctx = Pickers._context()
    local transformed = {}
    package.loaded["fzf-lua.make_entry"] = {
      file = function(line)
        transformed[#transformed + 1] = line
        return "decorated:" .. line
      end,
    }
    local opts = Pickers._fzf_files_opts(ctx, vim.fn.shellescape)
    assert.is_false(opts.multiprocess)
    assert.is_nil(opts.fn_transform("src/one.c", {}))
    assert.equals("decorated:src/inc/one.h", opts.fn_transform("src/inc/one.h", {}))
    State.clear_active()
    State.add_paths("src/*.c")
    assert.is_nil(opts.fn_transform("src/one.c", {}))
    assert.same({ "src/inc/one.h" }, transformed)
  end)

  it("does not prune an outside result relative to a glob that never admitted it", function()
    local lib = Path.normalize(root .. "/lib")
    vim.fn.mkdir(lib .. "/src/vendor", "p")
    State.add_paths({ lib, lib .. "/src/**/*.h" })
    State.add_excludes("vendor/**")
    local ctx = Pickers._context()
    assert.is_true(ctx.in_scope(lib .. "/src/vendor/keep.c"))
    assert.is_false(ctx.in_scope(lib .. "/src/vendor/skip.h"))
    local find = Pickers._fzf_files_opts(ctx, vim.fn.shellescape)
    local grep = Pickers._fzf_grep_opts(ctx, "", vim.fn.shellescape)
    assert.is_nil((find.cmd or find.fd_opts):find("vendor", 1, true))
    assert.is_nil(grep.rg_opts:find("vendor", 1, true))
    assert.is_function(find.fn_transform)
    assert.is_function(grep.fn_transform)
  end)

  it("filters parsed fzf grep filenames without interpreting text as a path", function()
    State.add_paths("src/**/*.h")
    local seen
    package.loaded["fzf-lua.path"] = {
      entry_to_file = function(line, opts)
        assert.equals(State.root(), opts.cwd)
        return { path = line:match("^(.-):%d+:%d+:") }
      end,
    }
    package.loaded["fzf-lua.make_entry"] = {
      file = function(line)
        seen = line
        return line
      end,
    }
    local opts = Pickers._fzf_grep_opts(Pickers._context(), "needle", vim.fn.shellescape)
    assert.is_nil(opts.fn_transform("src/one.c:1:1:src/inc/one.h", {}))
    assert.equals("src/inc/one.h:1:1:needle", opts.fn_transform("src/inc/one.h:1:1:needle", {}))
    assert.equals("src/inc/one.h:1:1:needle", seen)
  end)

  it("filters raw rg fields before decoration and defers unfamiliar rows to fzf-lua", function()
    State.add_paths("src/**/*.h")
    local parsed = {}
    package.loaded["fzf-lua.path"] = {
      entry_to_file = function(line, opts)
        assert.equals(Path.normalize(root .. "/project"), opts.cwd)
        table.insert(parsed, line)
        return { path = "src/other.c" }
      end,
    }
    package.loaded["fzf-lua.make_entry"] = {
      file = function(line)
        return line
      end,
    }
    local transform = Pickers._fzf_transform(Pickers._context(), true)
    local function color(path)
      return "\27[0m\27[35m" .. path .. "\27[0m:\27[0m\27[32m2\27[0m:\27[0m5\27[0m:hit:9:7:"
    end
    local row = color("src/[lib] $SDK/one.h")
    State.clear_active()
    assert.equals(row, transform(row, {}))
    assert.is_nil(transform(color("src/two.c"), {}))
    local fallback = {
      "src/inc/one.h:1:1:x",
      color("src/a:b.h"),
      color("~/src/a.h"),
      color("src/\226\128\130icon.h"),
    }
    for _, line in ipairs(fallback) do
      assert.is_nil(transform(line, {}))
    end
    assert.same(fallback, parsed)
  end)

  it("keeps quickfix positions and only reads adjacent buffer names once", function()
    State.add_paths("src/**/*.h")
    local get, set = vim.fn.getqflist, vim.fn.setqflist
    local name, cmd = vim.api.nvim_buf_get_name, vim.api.nvim_cmd
    local names, rows, result = {}, {}
    for i, buf in ipairs({ 1, 1, 2, 2, 0, 1 }) do
      rows[i] = { bufnr = buf, lnum = i }
    end
    vim.fn.getqflist = function()
      return rows
    end
    vim.fn.setqflist = function(_, _, opts)
      result = opts.items
    end
    vim.api.nvim_buf_get_name = function(buf)
      names[#names + 1] = buf
      return buf == 1 and "src/inc/one.h" or "src/two.c"
    end
    vim.api.nvim_cmd = function() end
    local ok, err = pcall(Pickers.grep, "needle")
    vim.fn.getqflist, vim.fn.setqflist = get, set
    vim.api.nvim_buf_get_name, vim.api.nvim_cmd = name, cmd
    assert.is_true(ok, tostring(err))
    assert.same({ 1, 2, 1 }, names)
    assert.same(
      { 1, 2, 5, 6 },
      vim.tbl_map(function(item)
        return item.lnum
      end, result)
    )
  end)
end)
