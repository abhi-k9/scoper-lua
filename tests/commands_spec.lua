-- tests/commands_spec.lua
--
-- The user commands and their completion. The test runner starts Neovim
-- with --noplugin, so plugin/scoper.lua is sourced here.

local State = require("scoper.state")
local Path = require("scoper.path")

local COMMANDS = {
  "ScoperAdd",
  "ScoperRemove",
  "ScoperExclude",
  "ScoperRemoveExclude",
  "ScoperClear",
  "ScoperShow",
  "ScoperExplain",
  "ScoperCompileInfo",
  "ScoperNew",
  "ScoperUse",
  "ScoperDelete",
  "ScoperScopes",
  "ScoperToggle",
  "ScoperStatus",
  "ScoperFind",
  "ScoperGrep",
  "ScoperReplace",
  "ScoperTogglePicker",
  "ScoperLspReload",
  "ScoperReload",
  "ScoperDatabase",
  "ScoperConfigExport",
  "ScoperConfigReload",
}

describe("scoper commands", function()
  local root, data, prev, env, notes, orig_notify

  before_each(function()
    root, data, prev, env =
      vim.fn.tempname(), vim.fn.tempname(), vim.fn.getcwd(), vim.env.XDG_DATA_HOME
    vim.env.XDG_DATA_HOME = data
    vim.fn.mkdir(root .. "/src", "p")
    vim.fn.mkdir(root .. "/my dir", "p")
    vim.cmd.cd(vim.fn.fnameescape(root))
    vim.g.loaded_scoper = nil
    vim.cmd.runtime("plugin/scoper.lua")
    State.load()
    notes = {}
    orig_notify = vim.notify
    vim.notify = function(msg, level)
      table.insert(notes, { msg = msg, level = level })
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    vim.cmd.cd(vim.fn.fnameescape(prev))
    vim.env.XDG_DATA_HOME = env
    vim.fn.delete(root, "rf")
    vim.fn.delete(data, "rf")
  end)

  it("registers every command", function()
    for _, name in ipairs(COMMANDS) do
      assert.equals(2, vim.fn.exists(":" .. name), name)
    end
  end)

  it("shows decisive rules before a long include list and guards delayed build choices", function()
    local entries = { "src" }
    for i = 1, 60 do
      entries[#entries + 1] = "other" .. i
    end
    State.add_paths(entries)
    State.add_excludes("*.o")
    State.set_enabled(true)
    vim.api.nvim_buf_set_name(0, root .. "/src/test.o")
    vim.fn.writefile({ "[]" }, root .. "/compile_commands.json")
    vim.cmd.ScoperShow()
    local lines = table.concat(vim.api.nvim_buf_get_lines(0, 0, 14, false), " ")
    assert.is_truthy(lines:find("exclude *.o on src/test.o", 1, true))
    assert.matches("Database:", lines)
    local pick, callback, choices = vim.ui.select
    vim.ui.select = function(items, _, cb)
      choices, callback = items, cb
    end
    vim.fn.maparg("b", "n", false, true).callback()
    vim.ui.select = pick
    assert.equals(Path.normalize(root .. "/compile_commands.json"), choices[1])
    State.new_scope("changed")
    callback(choices[1], 1)
    assert.is_nil(State.database())
    vim.cmd.ScoperShow()
    vim.fn.maparg("t", "n", false, true).callback()
    assert.is_false(State.is_enabled())
    vim.api.nvim_buf_set_name(0, "")
  end)

  it("explains a path with spaces and the current buffer", function()
    State.add_paths("my dir")
    State.add_excludes("*.o")
    State.set_enabled(true)
    vim.cmd([[ScoperExplain my\ dir/test.o]])
    assert.is_truthy(notes[#notes].msg:find("include my dir, exclude *.o", 1, true))
    vim.api.nvim_buf_set_name(0, root .. "/other.c")
    vim.cmd("ScoperExplain")
    assert.matches("no matching include", notes[#notes].msg)
    vim.api.nvim_buf_set_name(0, "")
  end)

  it(":ScoperAdd takes several directories, with escaped spaces", function()
    vim.cmd([[ScoperAdd src my\ dir]])
    assert.are.same({ "src", "my dir" }, State.active_scope().include)
  end)

  it("does not expand glob arguments during automatic or Tab completion", function()
    local getcompletion = vim.fn.getcompletion
    local scans = 0
    vim.fn.getcompletion = function(...)
      scans = scans + 1
      return getcompletion(...)
    end
    local ok, err = pcall(function()
      for _, lead in ipairs({ "*", "**", "**/*.cpp", "src/?", "src/[", "src/{" }) do
        assert.same({}, getcompletion("ScoperAdd " .. lead, "cmdline"))
      end
      assert.equals(0, scans)
    end)
    vim.fn.getcompletion = getcompletion
    assert.is_true(ok, err)
    vim.cmd("ScoperAdd **/*.cpp")
    assert.same({ "**/*.cpp" }, State.active_scope().include)
  end)

  it("retains literal path completion including escaped spaces", function()
    -- Neovim chooses the native completion separator on Windows. Verify the
    -- candidate itself and keep checking Scoper's escaping of embedded spaces.
    local native = vim.fn.getcompletion("sr", "file", true)
    local separator = assert(native[1]:match("^src([/\\])$"))
    assert.same({ "src" .. separator }, vim.fn.getcompletion("ScoperAdd sr", "cmdline"))
    assert.same({ "my\\ dir" .. separator }, vim.fn.getcompletion("ScoperAdd my", "cmdline"))
    assert.same({ "my\\ dir" .. separator }, vim.fn.getcompletion([[ScoperAdd my\ d]], "cmdline"))
  end)

  it("completes project files and prompt directories after a window-local cd", function()
    local function relative_paths(lead, kind)
      return vim.tbl_map(function(path)
        return Path.is_windows and path:gsub("\\", "/") or path
      end, vim.fn.getcompletion(lead, kind))
    end
    vim.cmd.lcd(vim.fn.fnameescape(root .. "/src"))
    assert.same({ "src/" }, relative_paths("ScoperAdd sr", "cmdline"))
    local completion = "customlist,v:lua.require'scoper.ui'.complete_dirs"
    assert.same({ "src/" }, relative_paths("sr", completion))
    assert.same({}, vim.fn.getcompletion("**", completion))
  end)

  it(":ScoperAdd warns about a directory that doesn't exist, and keeps it", function()
    vim.cmd("ScoperAdd nope")
    assert.equals(vim.log.levels.WARN, notes[#notes].level)
    assert.are.same({ "nope" }, State.active_scope().include)
  end)

  it(":ScoperExclude takes the whole argument as one glob and refuses invalid ones", function()
    vim.cmd("ScoperExclude **/my gen/**")
    assert.are.same({ "**/my gen/**" }, State.active_scope().exclude)
    vim.cmd("ScoperExclude x[")
    assert.equals(vim.log.levels.WARN, notes[#notes].level)
    assert.are.same({ "**/my gen/**" }, State.active_scope().exclude)
  end)

  it(":ScoperToggle switches scoping and :ScoperStatus reports it", function()
    vim.cmd("ScoperToggle")
    assert.is_true(State.is_enabled())
    vim.cmd("ScoperStatus")
    assert.is_truthy(notes[#notes].msg:find("ON", 1, true))
  end)

  it(":ScoperNew, :ScoperUse and :ScoperDelete manage scopes", function()
    vim.cmd("ScoperNew alpha")
    vim.cmd("ScoperNew beta")
    vim.cmd("ScoperUse alpha")
    assert.equals("alpha", State.active_name())
    vim.cmd("ScoperDelete alpha beta")
    assert.are.same({ "default" }, State.scope_names())
  end)

  it("completes scope names by what has been typed", function()
    vim.cmd("ScoperNew alpha")
    vim.cmd("ScoperNew beta")
    assert.are.same({ "alpha" }, vim.fn.getcompletion("ScoperUse al", "cmdline"))
    assert.are.same({ "beta" }, vim.fn.getcompletion("ScoperDelete alpha b", "cmdline"))
  end)

  it("completes :ScoperRemove from the scope, escaped like directory completion", function()
    vim.cmd([[ScoperAdd src my\ dir]])
    assert.are.same({ [[my\ dir]] }, vim.fn.getcompletion("ScoperRemove my", "cmdline"))
    assert.are.same({ [[my\ dir]] }, vim.fn.getcompletion([[ScoperRemove my\ d]], "cmdline"))
    vim.cmd([[ScoperRemove my\ dir]])
    assert.are.same({ "src" }, State.active_scope().include)
  end)

  it("completes :ScoperRemoveExclude by what has been typed", function()
    vim.cmd("ScoperExclude **/gen/**")
    vim.cmd("ScoperExclude build")
    vim.cmd("ScoperExclude **/my gen/**")
    assert.same({ "gen/**" }, vim.fn.getcompletion("ScoperRemoveExclude **/my g", "cmdline"))
    assert.are.same({ "build" }, vim.fn.getcompletion("ScoperRemoveExclude b", "cmdline"))
  end)

  it("completes database paths relative to the project under :lcd", function()
    vim.fn.writefile({ "[]" }, root .. "/my dir/commands#1.json")
    vim.cmd.lcd(vim.fn.fnameescape(root .. "/src"))
    local matches = vim.fn.getcompletion([[ScoperDatabase my\ dir/com]], "cmdline")
    assert.equals(1, #matches)
    vim.cmd("ScoperDatabase " .. matches[1])
    assert.equals(Path.normalize(root .. "/my dir/commands#1.json"), State.database())
  end)

  it(":ScoperDatabase selects literal paths independently and ! resets selection", function()
    vim.cmd("ScoperDatabase " .. vim.fn.fnameescape(root .. "/my dir/compile_commands.json"))
    assert.equals(Path.normalize(root .. "/my dir/compile_commands.json"), State.database())
    vim.cmd("ScoperNew other")
    assert.equals(Path.normalize(root .. "/my dir/compile_commands.json"), State.database())
    vim.cmd("ScoperDatabase!")
    assert.is_nil(State.database())
  end)

  it(":ScoperReload refuses unsaved changes until ! explicitly discards them", function()
    State.add_paths("src")
    local Util = require("scoper.util")
    local atomic = Util.atomic_write
    Util.atomic_write = function()
      return false, "disk full"
    end
    local ok, err = pcall(function()
      State.add_paths("my dir")
      vim.cmd("ScoperReload")
      assert.same({ "src", "my dir" }, State.active_scope().include)
      vim.cmd("ScoperReload!")
      assert.same({ "src" }, State.active_scope().include)
    end)
    Util.atomic_write = atomic
    assert.is_true(ok, err)
  end)
end)
