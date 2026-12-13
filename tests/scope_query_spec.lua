local Scope = require("scoper.scope")
local Path = require("scoper.path")

describe("shared scope query plans", function()
  local root

  before_each(function()
    root = Path.normalize(vim.fn.tempname())
    vim.fn.mkdir(root .. "/src/nested", "p")
    vim.fn.mkdir(root .. "/outside/lib", "p")
    vim.fn.writefile({}, root .. "/src/main.c")
  end)

  after_each(function()
    vim.fn.delete(root, "rf")
  end)

  it("checks all external bases and both ancestor directions with many roots", function()
    local entries = { "../outside/lib", "../outside", "src/nested", "z?/other" }
    for i = 1, 40 do
      entries[#entries + 1] = "vendor" .. i
    end
    local scope = { include = entries, exclude = { "/lib/skip.c", "/other.c" } }
    local match = Scope.compile(scope, root)
    for _, path in ipairs({
      "../outside/lib/skip.c",
      "../outside/lib/other.c",
      "../outside/lib/ok.c",
      "../outsider/lib/ok.c",
      "src/nested/file",
      "src/notnested/file",
    }) do
      assert.equals(Scope.explain(scope, root, path).matched, match(path), path)
    end
    -- A rootless glob makes every subtree potentially eligible.
    assert.is_false(Scope.excluded_directory_matcher(scope, root)("unrelated"))
    table.remove(entries, 4)
    local prune = Scope.excluded_directory_matcher(scope, root)
    assert.is_false(prune("src"))
    assert.is_false(prune("src/nested/child"))
    assert.is_true(prune("src/nested-other"))
    assert.is_true(prune("sr"))
    assert.is_false(prune("vendor1"))
    assert.is_true(prune("vendor10a"))
  end)

  it("explains the external include whose relative exclusion wins", function()
    local scope = { include = { "../outside", "../outside/lib" }, exclude = { "/skip.c" } }
    local path = root .. "/outside/lib/skip.c"
    local result = Scope.explain(scope, root .. "/src", path, true)
    assert.is_false(result.matched)
    assert.equals("../outside/lib", result.include)
    assert.equals("skip.c", result.relative)
    assert.equals("/skip.c", result.exclude)
    assert.equals("excluded", result.reason)
  end)

  it("explains the same decision as the optimized matcher", function()
    local many = {}
    for i = 1, 24 do
      many[i] = "dir" .. i
    end
    for _, includes in ipairs({ {}, { "src/**/*.c" }, { "src", "*.h" }, many }) do
      local scope = { include = includes, exclude = { "**/generated/**", "*.o" } }
      local match = Scope.compile(scope, root)
      for _, path in ipairs({
        "src/main.c",
        "src/generated/a.c",
        "src/no.o",
        "dir19/main.c",
        "other.c",
        "file.h",
      }) do
        local decision = Scope.explain(scope, root, path, true)
        assert.equals(match(path), decision.matched)
        assert.equals(decision.reason == "excluded", decision.exclude ~= nil)
        if decision.matched and #includes > 0 then assert.is_string(decision.include) end
      end
    end
  end)

  it("keeps glob syntax in a project directory literal for relative includes", function()
    local project = root .. "/repo[ab]"
    vim.fn.mkdir(project .. "/src", "p")
    local definition = { include = { "src/**/*.c" }, exclude = {} }
    local query = Scope.query(definition, project, true)
    assert.same({ project .. "/src" }, query.roots)
    assert.is_true(query.matches(project .. "/src/a.c"))
    assert.is_false(query.matches(root .. "/repoa/src/a.c"))
    local excluded = Scope.excluded_directory_matcher(definition, project, true)
    assert.is_true(excluded(project .. "/docs"))
    assert.is_false(excluded(project .. "/src"))
  end)

  it(
    "bounds absolute includes to existing bracket directories and preserves class globs",
    function()
      local literal, sibling = root .. "/external[ab]/lib", root .. "/externala/lib"
      vim.fn.mkdir(literal, "p")
      vim.fn.mkdir(sibling, "p")
      local project = root .. "/src"
      local query = Scope.query({ include = { literal } }, project, true)
      assert.same({ literal }, query.roots)
      assert.is_true(query.matches(literal .. "/b.c"))
      assert.is_false(query.matches(sibling .. "/b.c"))
      local children = Scope.query({ include = { literal .. "/**/*.cpp" } }, project, true)
      assert.same({ literal }, children.roots)
      assert.is_true(children.matches(literal .. "/deep/a.cpp"))
      assert.is_false(children.matches(sibling .. "/deep/a.cpp"))
      local glob = Scope.query({ include = { root .. "/external[ac]/lib" } }, project, true)
      assert.is_true(glob.matches(sibling))
      assert.is_false(glob.matches(literal))
    end
  )

  it("shares one bracket resolution between the matcher and search roots", function()
    local prefix = root .. "/external[ab]"
    vim.fn.mkdir(prefix .. "/lib", "p")
    local stat, calls = vim.uv.fs_stat, 0
    vim.uv.fs_stat = function(path, ...)
      if path == prefix then
        calls = calls + 1
        if calls > 1 then return nil end
      end
      return stat(path, ...)
    end
    local ok, query = pcall(Scope.query, { include = { prefix .. "/lib/*.c" } }, root, true)
    vim.uv.fs_stat = stat
    assert.is_true(ok, query)
    assert.equals(1, calls)
    assert.same({ prefix .. "/lib" }, query.roots)
    assert.is_true(query.matches(prefix .. "/lib/main.c"))
    assert.is_false(query.matches(root .. "/externala/lib/main.c"))
  end)

  it("applies basename exclusions to an individually included external file", function()
    local file = root .. "/outside/lib/skip.c"
    vim.fn.writefile({}, file)
    local query = Scope.query({ include = { file }, exclude = { "skip.c" } }, root .. "/src", true)
    assert.same({ file }, query.roots)
    assert.is_false(query.matches(file))
  end)

  it("does not admit a literal bracket directory through a filename glob", function()
    local matches = Scope.compile({ include = { "src/[ab].c" } }, root)
    assert.is_true(matches("src/a.c"))
    assert.is_false(matches("src/[ab].c/other.h"))
  end)

  it("stats a shared glob root once and reports each missing include", function()
    local stat, calls = vim.uv.fs_stat, 0
    vim.uv.fs_stat = function(...)
      calls = calls + 1
      return stat(...)
    end
    local ok, q =
      pcall(Scope.query, { include = { "src/*.c", "src/*.h", "no/*.c", "no/*.h" } }, root, true)
    vim.uv.fs_stat = stat
    assert.is_true(ok, tostring(q))
    assert.same({ root .. "/src" }, q.roots)
    assert.same({ "no/*.c", "no/*.h" }, q.missing)
    assert.equals(2, calls)
  end)

  it("uses literal files as bounded search roots", function()
    local query = Scope.query({ include = { "src/main.c" }, exclude = {} }, root, true)
    assert.is_true(query.restricted)
    assert.same({ root .. "/src/main.c" }, query.roots)
    assert.is_true(query.matches(root .. "/src/main.c"))
    assert.is_false(query.matches(root .. "/src/main.c.old"))
    assert.is_false(query.matches(root .. "/src/other.c"))
  end)

  it("bounds glob searches to their literal ancestor while applying exact membership", function()
    local query =
      Scope.query({ include = { "src/**/*.c" }, exclude = { "**/nested/**" } }, root, true)
    assert.same({ root .. "/src" }, query.roots)
    assert.is_true(query.matches(root .. "/src/main.c"))
    assert.is_false(query.matches(root .. "/src/main.h"))
    assert.is_false(query.matches(root .. "/src/nested/other.c"))
    assert.is_false(query.matches(root .. "/outside/other.c"))
  end)

  it("keeps outside includes and their relative excludes consistent with the matcher", function()
    local query = Scope.query(
      { include = { root .. "/outside/lib/*.c" }, exclude = { "skip.c" } },
      root .. "/src",
      true
    )
    assert.same({ root .. "/outside/lib" }, query.roots)
    assert.is_true(query.matches(root .. "/outside/lib/main.c"))
    assert.is_false(query.matches(root .. "/outside/lib/skip.c"))
  end)

  it("applies exclusions from every admitting outside include in either order", function()
    local lib = root .. "/outside/lib"
    local project = root .. "/src"
    for _, includes in ipairs({
      { lib, lib .. "/generated" },
      { lib .. "/generated", lib },
      { lib .. "/generated", lib .. "/**/*.c" },
    }) do
      local definition = { include = includes, exclude = { "generated/**" } }
      local query = Scope.query(definition, project, true)
      local entry = { directory = lib, file = "generated/a.c" }
      assert.is_false(query.matches(lib .. "/" .. entry.file))
      local keep = require("scoper.cdb").classifier(Scope.compile(definition, project), project)
      assert.is_false(keep(entry))
      assert.is_true(query.matches(lib .. "/ok.c"))
    end
  end)

  it("deduplicates roots but captures the full include and exclude predicate", function()
    local definition = { include = { "src/*.c", "src/*.h" }, exclude = { "main.c" } }
    local query = Scope.query(definition, root, true)
    assert.same({ root .. "/src" }, query.roots)
    definition.include[1], definition.exclude[1] = "outside", "nothing"
    assert.is_false(query.matches(root .. "/src/main.c"))
    assert.is_true(query.matches(root .. "/src/other.c"))
    assert.is_true(query.matches(root .. "/src/other.h"))
  end)

  it("refuses to broaden missing paths to the project root", function()
    local query =
      Scope.query({ include = { "missing", "missing/deeper/**/*.c" }, exclude = {} }, root, true)
    assert.is_true(query.restricted)
    assert.same({}, query.roots)
    assert.same({ "missing", "missing/deeper/**/*.c" }, query.missing)
    assert.is_false(query.matches(root .. "/src/main.c"))
  end)

  it("applies excludes with empty includes while bounding searches to the project", function()
    local definition = { include = {}, exclude = { "**/nested/**" } }
    local query = Scope.query(definition, root, true)
    assert.is_true(query.restricted)
    assert.same({ root }, query.roots)
    assert.same(definition.exclude, query.excludes)
    for _, matches in ipairs({ query.matches, Scope.compile(definition, root) }) do
      assert.is_true(matches(root .. "/src/main.c"))
      assert.is_true(matches(root .. "/../other.c"))
      assert.is_false(matches(root .. "/src/nested/hidden.c"))
    end
    definition.exclude = { "**" }
    assert.is_false(Scope.query(definition, root, true).matches(root .. "/src/main.c"))
  end)

  it("retains unrestricted disabled and empty-definition semantics", function()
    for _, fixture in ipairs({
      { scope = { include = { "src" }, exclude = { "**" } }, enabled = false },
      { scope = { include = {}, exclude = {} }, enabled = true },
    }) do
      local query = Scope.query(fixture.scope, root, fixture.enabled)
      assert.is_false(query.restricted)
      assert.is_nil(query.roots)
      assert.is_true(query.matches(root .. "/outside/file.c"))
      assert.same({}, query.excludes)
    end
  end)

  it(
    "keeps symlink membership logical rather than following an alias into another include",
    function()
      local linked = vim.uv.fs_symlink(root .. "/outside", root .. "/src/link", { dir = true })
      if not linked then
        pending("symlink creation is unavailable on this host")
        return
      end
      local query = Scope.query({ include = { "src" }, exclude = {} }, root, true)
      assert.is_true(query.matches(root .. "/src/link/file.c"))
      assert.is_false(query.matches(root .. "/outside/file.c"))
    end
  )
end)

describe("conservative directory exclusions", function()
  it("keeps root-relative descendant exclusions anchored", function()
    local root = Path.normalize(vim.fn.getcwd())
    local scope = { include = {}, exclude = { "vendor/**" } }
    local excluded = Scope.excluded_directory_matcher(scope, root, true)
    assert.is_true(excluded(root .. "/vendor"))
    assert.is_false(excluded(root .. "/src/vendor"))
    assert.is_true(Scope.compile(scope, root)("src/vendor/keep.c"))
    scope.exclude = { "*/**" }
    assert.is_false(Scope.excluded_directory_matcher(scope, root, true)(root))
    assert.is_true(Scope.compile(scope, root)("keep.c"))
  end)

  it("marks excluded subtrees but not mixed directories or include mismatches", function()
    local root = require("scoper.path").normalize(vim.fn.getcwd())
    local excluded = Scope.excluded_directory_matcher({
      include = { "**/*.cpp" },
      exclude = { "**/vendor/**", "build", "src/generated/**", "**/*.o" },
    }, root, true)
    for _, name in ipairs({ "vendor", "vendor/nested", "src/vendor", "build", "src/generated" }) do
      assert.is_true(excluded(root .. "/" .. name), name)
    end
    for _, name in ipairs({ "src", "headers", "vendor-other", "" }) do
      assert.is_false(excluded(root .. "/" .. name), name)
    end
    assert.is_false(excluded(root .. "-other/vendor"))
    local disabled = Scope.excluded_directory_matcher({ exclude = { "build" } }, root, false)
    assert.is_false(disabled(root .. "/build"))
  end)
end)

describe("include-aware directory markers", function()
  local root = Path.normalize(vim.fn.getcwd())
  local function matcher(include, exclude, enabled)
    return Scope.excluded_directory_matcher(
      { include = include, exclude = exclude or {} },
      root,
      enabled
    )
  end

  it("keeps literal includes and ancestors but marks disjoint subtrees", function()
    local excluded = matcher({ "src/lib", "tests/unit.cpp" }, { "src/lib/generated/**" })
    for _, name in ipairs({
      "docs",
      "src/other",
      "src/library",
      "tests/integration",
      "src/lib/generated",
    }) do
      assert.is_true(excluded(root .. "/" .. name), name)
    end
    for _, name in ipairs({ "", "src", "src/lib", "src/lib/nested", "tests" }) do
      assert.is_false(excluded(root .. "/" .. name), name)
    end
  end)

  it("bounds uncertain globs by complete literal path components", function()
    local excluded = matcher({ "src/**/*.cpp", "assets/{images,icons}/**" })
    assert.is_true(excluded(root .. "/docs"))
    assert.is_true(excluded(root .. "/src-other"))
    assert.is_false(excluded(root .. "/src/headers"))
    assert.is_false(excluded(root .. "/assets/other"))
    for _, glob in ipairs({ "**/*.cpp", "test*/unit/*.cpp", "{src,docs}/**" }) do
      assert.is_false(matcher({ glob })(root .. "/docs"), glob)
    end
  end)

  it("captures includes and preserves empty, disabled and outside-root behavior", function()
    local includes = { "src" }
    local excluded = matcher(includes)
    includes[1] = "docs"
    assert.is_true(excluded(root .. "/docs"))
    assert.is_false(excluded(root .. "/src"))
    assert.is_false(matcher({ "src" }, {}, false)(root .. "/docs"))
    assert.is_false(matcher({})(root .. "/docs"))
    assert.is_false(excluded(root .. "-elsewhere/docs"))
  end)

  it("handles literal Windows paths and component boundaries", function()
    local windows = Path.is_windows
    Path.is_windows = true
    local ok, err = pcall(function()
      local excluded = Scope.excluded_directory_matcher({
        include = { [[SRC\Library]] },
        exclude = {},
      }, [[C:\Work $NAME\Project]], true)
      assert.is_false(excluded("c:/work $name/project/src/library/nested"))
      assert.is_false(excluded("C:/Work $NAME/Project/SRC"))
      assert.is_true(excluded("C:/Work $NAME/Project/docs"))
      assert.is_true(excluded("C:/Work $NAME/Project/src/library-other"))
    end)
    Path.is_windows = windows
    assert.is_true(ok, err)
  end)
  it("reuses results during redraws without directory scans", function()
    local scan, under = vim.uv.fs_scandir, Path.key_under
    local checks = 0
    vim.uv.fs_scandir = function()
      error("must not scan directories")
    end
    Path.key_under = function(...)
      checks = checks + 1
      return under(...)
    end
    local ok, err = pcall(function()
      local excluded = matcher({ "src" })
      assert.is_true(excluded(root .. "/docs"))
      local first = checks
      assert.is_true(first > 0)
      for _ = 1, 100 do
        assert.is_true(excluded(root .. "/docs"))
      end
      assert.equals(first, checks)
      assert.is_false(matcher({ "docs" })(root .. "/docs"))
    end)
    vim.uv.fs_scandir, Path.key_under = scan, under
    assert.is_true(ok, err)
  end)
end)

describe("query compilation and membership", function()
  it("resolves identical bracket entries once without dropping duplicate diagnostics", function()
    local root = Path.normalize(vim.fn.tempname())
    local dir = root .. "/[lib] $ SDK"
    vim.fn.mkdir(dir, "p")
    local glob = dir .. "/**/*.cpp"
    local first, calls = Path.first_glob, 0
    Path.first_glob = function(path)
      calls = calls + 1
      return first(path)
    end
    local ok, query = pcall(Scope.query, {
      include = { glob, glob, "gone", "gone" },
      exclude = { "other/gen/**" },
    }, root, true)
    Path.first_glob = first
    vim.fn.delete(root, "rf")
    assert.is_true(ok)
    assert.equals(1, calls)
    assert.same({ "gone", "gone" }, query.missing)
    assert.same({ dir }, query.roots)
    local path = dir .. "/src/one.cpp"
    assert.equals(1, select("#", query.matches(path)))
    assert.is_true(query.matches(path))
    assert.is_false(query.matches(dir .. "/src/one.c"))
  end)

  it("checks literal first directories against each admitting ancestor", function()
    local root = Path.normalize(vim.fn.tempname())
    local match = Scope.compile({
      include = { "src", "../outside", "../outside/lib" },
      exclude = { "src/gen/**", "cache/private/**" },
    }, root)
    assert.is_true(match("src/gen"))
    assert.is_false(match("src/gen/deep/x"))
    assert.is_true(match("src/cache/private/x"))
    assert.is_false(match("../outside/lib/cache/private/deep/file.cpp"))
    assert.is_true(match("../outside/lib/cache/private2/file.cpp"))
    assert.is_true(Path.exclude_matcher("cache/private/**")("", "/cache/private/sub/file"))
  end)
end)
