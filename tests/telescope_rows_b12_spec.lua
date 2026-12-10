local Pickers = require("scoper.pickers")
local State = require("scoper.state")
local Path = require("scoper.path")

describe("Telescope scope filtering", function()
  local ctx
  before_each(function()
    local cwd = Path.normalize(vim.fn.tempname())
    ctx = {
      cwd = cwd,
      in_scope = State.build_matcher({ include = { "src" }, exclude = { "src/skip" } }, cwd),
    }
  end)
  it("keeps rows beneath literal bracket roots while hiding .git", function()
    local cwd = ctx.cwd .. "/project[ab]"
    local maker = Pickers._telescope_entry_maker({
      cwd = cwd,
      dirs = { cwd .. "/src" },
      in_scope = State.build_matcher({ include = { "src" } }, cwd),
    }, function()
      return function(filename)
        return { filename = filename }
      end
    end, {}, true)
    assert.is_truthy(maker("src/a.c"))
    assert.is_nil(maker("src/.git/config"))
    assert.is_nil(maker("other/a.c"))
  end)

  it("uses every admitting literal root for external .git exclusions", function()
    local outside = ctx.cwd .. "-outside[ab]"
    local make = Pickers._telescope_entry_maker({
      cwd = ctx.cwd,
      dirs = { outside .. "/.git/objects", outside },
      in_scope = function()
        return true
      end,
    }, function()
      return function(filename)
        return { filename = filename }
      end
    end, {}, true)
    assert.is_nil(make(outside .. "/.git/objects/aa"))
    assert.is_truthy(make(outside .. "/lib/b.c"))
    assert.is_nil(make(ctx.cwd .. "/unlisted.c"))
  end)

  it("filters standard file and grep rows without requesting their lazy path", function()
    for _, find in ipairs({ true, false }) do
      local probes = 0
      local function factory()
        return function(filename)
          return setmetatable({ filename = filename }, {
            __index = function(_, key)
              if key == "path" then
                probes = probes + 1
                return Path.absolute(filename, ctx.cwd)
              end
            end,
          })
        end
      end
      local wrap = Pickers._telescope_entry_maker(ctx, factory, {}, find)
      for i = 1, 256 do
        local dir = i % 2 == 0 and "keep" or "skip"
        local filename = ("src/%s/%d"):format(dir, i)
        local entry = wrap(filename)
        if i % 2 == 0 then
          assert.equals(filename, entry.filename)
        else
          assert.is_nil(entry)
        end
      end
      assert.equals(0, probes)
    end
  end)

  it("reuses grep membership for adjacent hits including rejected files", function()
    local calls = {}
    ctx.in_scope = function(path)
      calls[#calls + 1] = path
      return path == "yes"
    end
    local make = Pickers._telescope_entry_maker(ctx, function()
      return function(line)
        return { filename = line:match("^%a+"), value = line }
      end
    end, {}, false)
    assert.equals("yes:1", make("yes:1").value)
    assert.equals("yes:2", make("yes:2").value)
    assert.is_nil(make("no:1"))
    assert.is_nil(make("no:2"))
    assert.equals("yes:3", make("yes:3").value)
    assert.same({ "yes", "no", "yes" }, calls)
  end)

  it("honors a custom entry's path over its display filename, including nil drops", function()
    local item = { path = "src/keep/file", filename = "other" }
    local function custom(line)
      if line == "keep" then return item end
      if line == "skip" then return { path = "src/skip/file", filename = "src/keep/file" } end
    end
    for _, opts in ipairs({ { entry_maker = custom }, { entry_index = { path = function() end } } }) do
      local wrap = Pickers._telescope_entry_maker(ctx, function()
        return custom
      end, opts, true)
      assert.is_true(rawequal(item, wrap("keep")))
      assert.is_nil(wrap("skip"))
      assert.is_nil(wrap("drop"))
    end
  end)
end)
