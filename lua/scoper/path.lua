-- lua/scoper/path.lua
--
-- Cross-platform path utilities.
--
-- Path quirks this module handles:
--   * Windows backslashes  ─ "C:\foo\bar"            → "c:/foo/bar"
--   * Windows drive case   ─ "C:/foo" vs "c:/foo"    → both compare equal
--   * Device prefixes      ─ "\\?\C:\foo"            → "c:/foo"
--                            "\\?\UNC\srv\share\x"   → "//srv/share/x"
--   * Root-relative        ─ "\src" (Windows)        → "<drive of base>/src"
--   * Drive-relative       ─ "C:foo" (Windows)       → "<base>/foo" on the base's drive
--   * Tilde expansion      ─ "~/foo"                 → "/home/me/foo"
--   * Trailing slashes     ─ "/foo/"                 → "/foo" (but "/" kept)
--   * Symlinks             ─ NOT resolved by default (matches logical paths;
--                            avoids exploding on node_modules symlink farms)
--   * UNC paths            ─ "\\server\share\foo"    → "//server/share/foo"
--
-- Path-valued results use forward slashes regardless of OS, matching the form
-- expected by Neovim and picker integrations.

local Platform = require("scoper.platform")
local M = {}

-- ---------------------------------------------------------------------------
-- OS detection. Cached once because uname() is a syscall. Specs flip it to
-- run the Windows rules on every OS, so everything below reads this flag
-- (and passes it to vim.fs.normalize) instead of asking the OS again.
-- ---------------------------------------------------------------------------
M.is_windows = Platform.uv.os_uname().sysname:match("Windows") ~= nil

-- ---------------------------------------------------------------------------
-- The global working directory (`:cd`), not the window or tab one (`:lcd`,
-- `:tcd`) the process happens to be in: scoper keeps one state per project
-- and follows `:cd` only.
-- ---------------------------------------------------------------------------
function M.cwd()
  return Platform.cwd()
end

-- ---------------------------------------------------------------------------
-- Normalize a single path to canonical form. vim.fs.normalize does the
-- work (~ expansion, backslash → slash, "." / ".." collapse, redundant
-- slashes, device and UNC prefix parsing); on top of it:
--   * Windows device prefixes are dropped: //?/C:/x → c:/x, //?/UNC/s/x → //s/x
--   * the drive letter is lower-cased on Windows
--   * a trailing separator is stripped (except for a root)
--
-- Environment variables are expanded only with `opts.expand_env` (user
-- input). Compile-database and picker paths are taken literally, so a real
-- folder named `$FOO` stays itself.
--
-- Does NOT touch the filesystem (no stat, no realpath). Pure string work.
-- ---------------------------------------------------------------------------
-- Generated compilation databases often repeat fully qualified source paths.
-- Ordinary absolute paths need no component-by-component normalization. Leave
-- dot-prefixed components, roots, and UNC/device prefixes to vim.fs.normalize.
local function plain_absolute(path)
  if M.is_windows then
    if not path:match("^%a:[/\\]") then return nil end
    path = path:sub(1, 1):lower() .. path:sub(2):gsub("\\", "/")
  elseif path:sub(1, 1) ~= "/" then
    return nil
  end
  if path:sub(-1) ~= "/" and not path:find("//", 1, true) and not path:find("/.", 1, true) then
    return path
  end
end

function M.normalize(path, opts)
  if not path or path == "" then return "" end

  if not (opts and opts.expand_env) then
    local absolute = plain_absolute(path)
    if absolute then return absolute end
  end

  -- Neovim also expands the tilde in literal names such as "~draft".
  if path:sub(1, 1) == "~" and #path > 1 and path:sub(2, 2) ~= "/" then
    if not M.is_windows or path:sub(2, 2) ~= "\\" then path = "./" .. path end
  end
  path = Platform.normalize(path, {
    expand_env = (opts and opts.expand_env) == true,
    win = M.is_windows,
  })

  if M.is_windows then
    path = path:gsub("^//[?.]/[Uu][Nn][Cc]/", "//"):gsub("^//[?.]/(%a:)", "%1")
    -- vim.fs.normalize upper-cases the drive letter. Keep it lower-case:
    -- state files of existing projects are found by a hash of this form
    -- (store.lua's legacy path), and stored absolute includes use it.
    path = path:gsub("^%a:", string.lower)
  end

  -- Strip trailing slash, but preserve roots:
  --   "/"      → "/"
  --   "c:/"    → "c:/"
  --   "/foo/"  → "/foo"
  if #path > 1 and path:sub(-1) == "/" then
    local is_drive_root = M.is_windows and path:match("^%a:/$") ~= nil
    if not is_drive_root then path = path:sub(1, -2) end
  end

  return path
end

-- Native buffers can expand Windows 8.3 names while getcwd() retains them.
-- Expand only the literal prefix through the last short-name component;
-- this also handles globs and not-yet-created descendants. Unlike realpath,
-- GetLongPathName keeps symbolic links logical. The caller owns the cache.
function M.expand_short(path, cache)
  if not M.is_windows or not path:find("~", 1, true) or not Platform.native_windows() then
    return path
  end
  local pos, last = 1, nil
  while true do
    local first, finish = path:find("[^/]+", pos)
    if not first then break end
    local segment = path:sub(first, finish)
    if segment:find("~%d") and not segment:find("[%*%?%[{]") then last = finish end
    pos = finish + 1
  end
  if not last then return path end
  local prefix = path:sub(1, last)
  local expanded = cache and cache[prefix]
  if not expanded then
    expanded = M.normalize(require("scoper.windows").expand(prefix) or prefix)
    if cache then cache[prefix] = expanded end
  end
  return expanded .. path:sub(last + 1)
end

-- ---------------------------------------------------------------------------
-- Is this (normalized) path absolute? Unix: "/x". Windows: "c:/x" or a UNC
-- "//server/x"; a lone "/x" there is relative to the current drive and
-- "c:x" to that drive's current directory, so neither counts.
-- ---------------------------------------------------------------------------
function M.is_absolute(path)
  if not path or path == "" then return false end
  if M.is_windows then return path:match("^%a:/") ~= nil or path:sub(1, 2) == "//" end
  return path:sub(1, 1) == "/"
end

-- ---------------------------------------------------------------------------
-- Scoper deliberately folds case on Windows, matching its usual filesystem
-- behavior, while preserving stored spelling. Case-sensitive Windows directory
-- policies are not modeled. On Unix we compare as-is.
-- ---------------------------------------------------------------------------
local function cmp_key(s)
  if M.is_windows then
    return s:lower()
  else
    return s
  end
end

-- Lexical identity for equality / dedupe / hashing: normalized, and
-- lower-cased on Windows, so "Src" and "src",
-- or "C:/Proj" and "c:/proj", are the same entry there.
function M.key(path)
  return cmp_key(M.normalize(path))
end

-- A short name is another spelling of the same logical directory. Keep
-- deliberate symlink roots distinct for scope storage and picker results.
function M.project_key(root)
  return cmp_key(M.expand_short(M.normalize(root)))
end

-- Comparison form of a path that is already normalized (cheaper than key()
-- in loops that normalized once).
M.fold = cmp_key

-- Drive ("c:") or UNC share ("//srv/share") a normalized Windows path is
-- rooted in, or "" for none.
local function win_root(path)
  return path:match("^%a:") or path:match("^//[^/]+/[^/]+") or ""
end

-- Current directory of `drive` ("d:"), for drive-relative "d:foo". Only
-- Windows keeps one per drive; with the Windows rules forced on another OS
-- (specs) the drive root stands in.
function M._drive_cwd(drive)
  if Platform.native_windows() then
    local ok, dir = pcall(Platform.drive_cwd, drive)
    if ok then return M.normalize(dir) end
  end
  return drive .. "/"
end

-- ---------------------------------------------------------------------------
-- Make `path` absolute. If it's relative, resolve against `base` (the
-- global cwd by default). Returns a normalized path. `opts` goes to
-- normalize() for `path` (expand_env for user input).
--
-- vim.fs.abspath can't do this alone: it only resolves against the process
-- cwd, and leaves a root-relative "/src" without a drive.
-- ---------------------------------------------------------------------------
function M.absolute(path, base, opts, base_cache)
  if not path or path == "" then return "" end
  -- A literal relative operand on POSIX can be normalized in one pass.
  -- Keep home/environment expansion and drive-relative resolution below.
  if
    not M.is_windows
    and base
    and base:sub(1, 1) == "/"
    and base:sub(-1) ~= "/"
    and path:sub(1, 1) ~= "/"
    and path:sub(1, 1) ~= "~"
    and not (opts and opts.expand_env)
  then
    -- Compile databases repeat the same relative directory across many files.
    -- Reuse normalized parents within one base. Cap the cache so projects with
    -- a different directory for every file use bounded space. A final "." or
    -- ".." still needs the ordinary normalizer.
    if base_cache and path:sub(1, 3) == "../" then
      local parent, leaf = path:match("^(.*)/([^/]+)$")
      if parent and leaf ~= "." and leaf ~= ".." then
        if base_cache.base ~= base then
          base_cache.base, base_cache.parents, base_cache.count = base, {}, 0
        end
        local prefix = base_cache.parents[parent]
        if not prefix then
          prefix = M.normalize(base .. "/" .. parent):gsub("/$", "") .. "/"
          if base_cache.count < 256 then
            base_cache.parents[parent] = prefix
            base_cache.count = base_cache.count + 1
          end
        end
        return prefix .. leaf
      end
    end
    return M.normalize(base .. "/" .. path)
  end
  local norm = M.normalize(path, opts)
  if M.is_absolute(norm) then return norm end
  -- CDB entries commonly share a working directory. A caller-owned one-entry
  -- cache saves only its lexical normalization; drive-relative resolution below
  -- still uses the current entry, and absolute files never touch the cache.
  base = base or M.cwd()
  if base_cache and base_cache.raw == base then
    base = base_cache.normalized
  else
    local normalized = M.normalize(base)
    if base_cache then
      base_cache.raw, base_cache.normalized = base, normalized
    end
    base = normalized
  end
  if M.is_windows then
    if norm:sub(1, 1) == "/" then return win_root(base) .. norm end
    local drive, rest = norm:match("^(%a:)(.*)$")
    if drive then
      if drive ~= win_root(base) then return M.normalize(M._drive_cwd(drive) .. "/" .. rest) end
      if rest == "" then return base end
      norm = rest
    end
  end
  return M.normalize((base:gsub("/$", "")) .. "/" .. norm)
end

-- ---------------------------------------------------------------------------
-- Project roots and database selectors name filesystem objects. On POSIX
-- the kernel follows a link before "..". Resolve through the last parent
-- component before normalizing, leaving a possibly missing suffix literal.
-- Never invent a valid selection by cancelling a missing directory with "..".
function M.selection(path, base)
  if not M.is_windows and path:find("..", 1, true) then
    local raw = path
    if raw:sub(1, 2) ~= "~/" and not M.is_absolute(raw) then raw = base .. "/" .. raw end
    local prefix, suffix = (raw .. "/"):match("^(.*/%.%.)/(.*)$")
    if prefix then
      if prefix:sub(1, 2) == "~/" then
        prefix = assert(Platform.uv.os_homedir()) .. prefix:sub(2)
      end
      local resolved, err = Platform.uv.fs_realpath(prefix)
      assert(resolved, err)
      return M.normalize(resolved .. "/" .. suffix)
    end
  end
  return M.absolute(path, base)
end

-- True iff `child` is `parent` or a descendant of `parent`. Both paths are
-- normalized inside; callers don't need to pre-normalize.
--
-- On Windows Scoper's comparison is case-insensitive.
-- The "+ '/'" check is important: without it, "/foo" would match "/foobar"
-- as a child of "/foo", which is wrong.
-- ---------------------------------------------------------------------------

-- Membership test is "child starts with parent + separator". A normal
-- parent has its trailing slash stripped by normalize(), so we add one
-- back to form the boundary. But a filesystem root ("/" on Unix, "c:/"
-- on Windows) KEEPS its trailing slash — appending another would make
-- the boundary "//" (or "c://") and no real child would ever match it.
-- Reuse the existing slash in that case.
local function boundary(p)
  return (p:sub(-1) == "/") and p or (p .. "/")
end

-- is_under() for two paths already in key form (see M.key / M.fold).
function M.key_under(c, p)
  if p == "" then return false end
  if c == p then return true end
  local b = boundary(p)
  return c:sub(1, #b) == b
end

-- Both paths are normalized and child is known to be under base. Use the
-- separator already present on filesystem roots and preserve child spelling.
function M.relative_under(child, base)
  if #child == #base then return "." end
  return child:sub(#boundary(base) + 1)
end

function M.is_under(child, parent)
  return M.key_under(M.key(child), M.key(parent))
end

-- ---------------------------------------------------------------------------
-- Convert an absolute path to one relative to `base`. If `path` is not under
-- `base`, returns the original (normalized) absolute path.
-- ---------------------------------------------------------------------------
function M.relative(path, base)
  path = M.normalize(path)
  base = M.normalize(base or M.cwd())
  local c, p = cmp_key(path), cmp_key(base)
  if not M.key_under(c, p) then return path end
  return M.relative_under(path, base)
end

-- For tools discovered implicitly, skip relative PATH entries and binaries
-- inside the workspace (including links into it). Passing an absolute path
-- to the process API also avoids Windows' implicit cwd search.
-- A package manager can point to a native binary behind a launcher. Apply
-- the same workspace checks to it before considering the next PATH entry.
function M.find_program(name, root, path, alternate, project)
  local uv = Platform.uv
  local separator = M.is_windows and ";" or ":"
  local cwd = uv.cwd()
  root = root or cwd
  local function trusted(candidate)
    local stat = candidate and uv.fs_stat(candidate)
    if
      not stat
      or stat.type ~= "file"
      or (not M.is_windows and not uv.fs_access(candidate, "X"))
    then
      return
    end
    local real = uv.fs_realpath(candidate)
    local function inside(base)
      return base
        and (M.is_under(candidate, base) or M.is_under(real, uv.fs_realpath(base) or base))
    end
    -- The server root, global project and window cwd can all differ.
    if real and not inside(root) and not inside(cwd) and not inside(project) then
      return candidate
    end
  end
  for directory in (path or ""):gmatch("[^" .. separator .. "]+") do
    if M.is_windows then directory = directory:gsub('^"(.*)"$', "%1"):gsub("\\", "/") end
    if M.is_absolute(directory) then
      local program = trusted(M.absolute(name, directory))
      if not program and alternate then program = trusted(alternate(directory)) end
      if program then return program end
    end
  end
end

function M.has_glob_syntax(s)
  return s:find("[%*%?%[{]") ~= nil
end

-- Given a normalized include, skip bracket components that already name a
-- literal absolute path. A later wildcard still belongs to the expression.
function M.first_glob(path)
  local pos = path:find("[%*%?%[{]")
  if not pos or not M.is_absolute(path) then return pos end
  while pos and path:sub(pos, pos) == "[" do
    local slash = path:find("/", pos, true)
    local prefix = slash and path:sub(1, slash - 1) or path
    if prefix:find("[%*%?{]", pos) or not Platform.uv.fs_stat(prefix) then break end
    pos = slash and path:find("[%*%?%[{]", slash + 1)
  end
  return pos
end

-- Existing literal bracket components can change the meaning of an absolute
-- include even when the stored pattern and compilation database are unchanged.
function M.capture_brackets(includes)
  local positions
  for _, entry in ipairs(includes or {}) do
    if entry:find("[", 1, true) then
      local path = M.normalize(entry)
      if M.is_absolute(path) then
        positions = positions or {}
        positions[entry] = M.first_glob(path) or 0
      end
    end
  end
  return positions
end

function M.is_glob(s)
  if not s:find("[", 1, true) then return M.has_glob_syntax(s) end
  return M.first_glob(M.normalize(s)) ~= nil
end

-- ---------------------------------------------------------------------------
-- Validation and matching share successful LPeg compilations. The cache is
-- process-wide, so bound it even when an editor visits many projects. Active
-- scope predicates hold their matchers directly and survive FIFO eviction.
local glob_cache, order, next_slot = {}, {}, 1
local CACHE_LIMIT = 1024

-- vim.glob rejects the empty segment at the start of a UNC path. Compile
-- that one separator away, then require and remove the same UNC prefix from
-- the subject. This keeps UNC patterns distinct from ordinary /root globs.
local function glob_source(pattern)
  return pattern:sub(1, 2) == "//" and pattern:sub(2) or pattern
end

local function compiled(pattern, quiet)
  local matcher = glob_cache[pattern]
  if matcher == nil then
    local ok, m = pcall(Platform.compile_glob, glob_source(pattern))
    matcher = ok and m or false
    if ok and pattern:sub(1, 2) == "//" then
      matcher = {
        match = function(_, path)
          if path:sub(1, 2) == "//" then return m:match(path:sub(2)) end
        end,
      }
    end
    -- Validation is silent. Leave invalid input uncached until a real
    -- matcher requests it, so that first use still warns.
    if not ok and quiet then return false end
    local previous = order[next_slot]
    if previous then glob_cache[previous] = nil end
    order[next_slot], glob_cache[pattern] = pattern, matcher
    next_slot = next_slot % CACHE_LIMIT + 1
    if not ok then Platform.warn(("Scoper: invalid glob %q is ignored"):format(pattern)) end
  end
  return matcher
end

-- True if `pattern` is an exclude the matchers below can use: vim.glob
-- parses it, and the forms exclude_matcher derives from it (trailing or
-- leading slashes removed).
local function parses_glob(pattern)
  return compiled(pattern, true) ~= false
end

function M.valid_glob(pattern)
  if not pattern:find("[^/]") or not parses_glob(pattern) then return false end
  if pattern:sub(-1) == "/" and not parses_glob((pattern:gsub("/+$", ""))) then return false end
  return pattern:sub(1, 1) ~= "/" or parses_glob((pattern:gsub("^/+", "")))
end

-- Compile a path pattern for already-folded subjects. Scope matchers strip
-- the literal search directory from both pattern and subject before matching.
function M.absolute_glob(pattern)
  return compiled(cmp_key(pattern))
end

-- Include globs: tested against the absolute path and the cwd-relative
-- form, so "**/*.proto" and "src/**/*.proto" both work.
function M.match_glob(path, pattern, cwd)
  local matcher = compiled(cmp_key(pattern))
  if matcher == false then return false end
  path = cmp_key(path)
  if matcher:match(path) ~= nil then return true end
  local rel = M.relative(path, cwd)
  if rel ~= path and matcher:match(cmp_key(rel)) ~= nil then return true end
  return false
end

-- ---------------------------------------------------------------------------
-- Shared exclude matching uses component/glob rules relative to a search root.
-- Picker adapters translate these for ripgrep/fd and retain the exact captured
-- matcher for final result filtering:
--   * a pattern without "/" (`build`, `*.o`, `node_modules`) matches any
--     single path component at any depth, so it excludes a directory of
--     that name together with everything below it;
--   * a pattern with "/" (`src/gen`, `**/gen/**`) matches the relative
--     path or one of its leading directories;
--   * a trailing "/" (`build/`) is accepted and means the same as `build`;
--   * a leading "/" (`/build`) anchors the pattern at the search root, as
--     in gitignore; on Unix it may also be an absolute path;
--   * a drive or UNC pattern (`c:/proj/vendor/**`) matches the absolute
--     path or one of its ancestors.
--
-- Relative patterns never see the part of the path above the search root:
-- with the project in `d:/build/proj`, `**/build/**` must not exclude it.
--
-- exclude_matcher compiles a pattern once and returns
-- fn(abs_key, rel_key) → bool (both in M.fold form, rel relative to the
-- search root), or nil for a pattern that can never match.
-- ---------------------------------------------------------------------------

-- The relative path itself, then each leading directory of it — or, for a
-- slashless unanchored pattern, each single component.
local function rel_matcher(pat, anchored)
  local trimmed = pat:gsub("/+$", "")
  if trimmed == "" then return nil end
  if not anchored and pat:match("^[%w_.-]+$") then
    -- Surround both strings with separators so "build" matches a whole
    -- component, even at either end of the path, and leaves "rebuild" alone.
    local component = "/" .. pat .. "/"
    return function(rel)
      return ("/" .. rel .. "/"):find(component, 1, true) ~= nil
    end
  end
  local full, part = compiled(pat), compiled(trimmed)
  if full == false or part == false then return nil end
  local slashless = not anchored and not trimmed:find("/", 1, true)
  if slashless then
    return function(rel)
      -- A trailing slash or a globstar can match the whole subject.
      if full:match(rel) ~= nil then return true end
      for component in rel:gmatch("[^/]+") do
        if part:match(component) ~= nil then return true end
      end
      return false
    end
  end
  -- A relative glob with a literal first directory cannot match any
  -- ancestor on another branch. Avoid constructing and testing each prefix
  -- there. Keep absolute subjects on the general path (it skips leading /).
  local first = trimmed:match("^([%w_.-]+/)")
  return function(rel)
    if first and rel:sub(1, 1) ~= "/" and rel:sub(1, #first) ~= first then return false end
    if full:match(rel) ~= nil then return true end
    local prefix
    for seg in rel:gmatch("[^/]+") do
      prefix = prefix and (prefix .. "/" .. seg) or seg
      if part:match(prefix) ~= nil then return true end
    end
    return false
  end
end

-- The absolute path itself, or one of its ancestors.
local function abs_matcher(pat)
  local trimmed = pat:gsub("/+$", "")
  if trimmed == "" then return nil end
  local full, part = compiled(pat), compiled(trimmed)
  if full == false or part == false then return nil end
  return function(abs)
    if full:match(abs) ~= nil or part:match(abs) ~= nil then return true end
    local i = 1
    while true do
      i = abs:find("/", i + 1, true)
      if not i then return false end
      if part:match(abs:sub(1, i - 1)) ~= nil then return true end
    end
  end
end

function M.exclude_matcher(pattern)
  local pat = cmp_key(pattern)
  if pat:match("^%a:") or pat:sub(1, 2) == "//" then
    local abs = abs_matcher(pat)
    return abs and function(a)
      return abs(a)
    end
  end
  if pat:sub(1, 1) == "/" then
    local abs, rel = abs_matcher(pat), rel_matcher((pat:gsub("^/+", "")), true)
    if not (abs or rel) then return nil end
    return function(a, r)
      return (abs ~= nil and abs(a)) or (rel ~= nil and rel(r))
    end
  end
  local rel = rel_matcher(pat, false)
  return rel and function(_, r)
    return rel(r)
  end
end

-- One-off form of exclude_matcher: does `path` match exclude `pattern`
-- when searching from `base` (cwd by default)?
function M.match_exclude(path, pattern, base)
  local matcher = M.exclude_matcher(pattern)
  if not matcher then return false end
  return matcher(cmp_key(M.normalize(path)), cmp_key(M.relative(path, base)))
end

-- ---------------------------------------------------------------------------
-- Check whether a path resolves to a directory. Used by :ScoperAdd to warn
-- on typos and by active_dirs() to filter include entries.
--
-- Uses Platform.uv.fs_stat which DOES follow symlinks: if a scope includes
-- `vendored -> ../shared`, that's a directory as far as Scoper is
-- concerned. (Logical-not-resolved matching applies to glob exclusion
-- against scope members — not to existence checks.)
-- ---------------------------------------------------------------------------
function M.is_dir(path)
  local stat = Platform.uv.fs_stat(path)
  return stat ~= nil and stat.type == "directory"
end

return M
