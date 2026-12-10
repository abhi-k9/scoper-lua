local Scope = require("scoper.scope")
local Path = require("scoper.path")

describe("compiled literal scope rules", function()
  local windows
  before_each(function()
    windows = Path.is_windows
  end)
  after_each(function()
    Path.is_windows = windows
  end)

  for _, root in ipairs({ "/project", "/", "c:/repo", "c:/", "//server/share/project" }) do
    it("preserves membership across the include index threshold under " .. root, function()
      Path.is_windows = root:sub(1, 2) == "//" or root:sub(2, 2) == ":"
      local includes = { "src", "src/sub", "one.c", "lib/*.c" }
      local excludes = { "**/target/**", "**/.git/**", "**/gen*/**", "skip.c" }
      local small = Scope.compile({ include = includes, exclude = excludes }, root)
      local large = vim.deepcopy(includes)
      for i = 1, 16 do
        large[#large + 1] = "unrelated-" .. i
      end
      local indexed = Scope.compile({ include = large, exclude = excludes }, root)
      for _, path in ipairs({
        "src",
        "src/a.c",
        "src2/a.c",
        "one.c",
        "lib/a.c",
        "lib/a.h",
        "src/target",
        "src/target/a.c",
        "src/targets/a.c",
        "src/.git/config",
        "src/generated/x",
        "src/sub/skip.c",
        "SRC/TARGET/a.c",
      }) do
        assert.equals(small(path), indexed(path), path)
      end
      assert.is_true(indexed("src/target"))
      assert.is_false(indexed("src/target/a.c"))
      assert.is_true(indexed("lib/a.c"))
      assert.is_false(indexed("src2/a.c"))
    end)
  end

  it("honors ancestor includes and each admitting external exclusion base", function()
    Path.is_windows = false
    local includes = { "/project", "/external", "/external/lib" }
    for i = 1, 16 do
      includes[#includes + 1] = "other-" .. i
    end
    local matches = Scope.compile(
      { include = includes, exclude = { "/generated", "**/target/**" } },
      "/project/sub"
    )
    assert.is_true(matches("any/depth/a.c"))
    assert.is_true(matches("/external/lib/ok.c"))
    assert.is_false(matches("/external/lib/generated/a.c"))
    assert.is_false(matches("/external/lib/target/a.c"))
  end)

  it("matches the general glob predicate for literal directory exclusions", function()
    local pats = { "**/node_modules/**", "**/.git/**", "**/a-b_2/**" }
    local match = Scope.compile({ exclude = pats }, "/repo")
    for _, rel in ipairs({
      ".git",
      ".git/file",
      "src/.git",
      "src/.git/file",
      "src/.github/file",
      "node_modules/x",
      "node_modules.extra/x",
      "src/a-b_2/file",
      "src/a-b_2",
      "pkg/main.c",
    }) do
      local expected = false
      for _, pat in ipairs(pats) do
        if Path.exclude_matcher(pat)("/repo/" .. rel, rel) then expected = true end
      end
      assert.equals(not expected, match(rel), rel)
    end
  end)
end)
