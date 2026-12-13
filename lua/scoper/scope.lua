-- Stateless scope compilation shared by state, search and the CDB worker.
local Path = require("scoper.path")
local Platform = require("scoper.platform")
local M = {}

function M.valid_name(name)
  return type(name) == "string"
    and name:match("^[%w_%-%.]+$") ~= nil
    and name ~= "."
    and name ~= ".."
end

function M.fallback_name(scopes)
  if scopes.default then return "default" end
  local first
  for name in pairs(scopes) do
    if not first or name < first then first = name end
  end
  return first
end

-- Only the include expression supplies glob syntax. Its project directory
-- may itself contain brackets, so keep the literal ancestor out of the glob.
local function include_region(entry, root, brackets)
  if not Path.has_glob_syntax(entry) then return Path.absolute(entry, root) end
  local pattern = Path.normalize(entry)
  local first = (brackets and brackets[entry]) or Path.first_glob(pattern)
  if not first or first == 0 then return Path.absolute(pattern, root) end
  local prefix = pattern:sub(1, first - 1):match("^.*/")
    or (Path.is_windows and pattern:match("^%a:"))
    or ""
  return Path.absolute(prefix == "" and "." or prefix, root), pattern:sub(#prefix + 1)
end

-- For large literal lists, visit only roots on component boundaries of
-- the candidate. A filesystem root includes its slash in the comparison key.
-- A visitor can veto an external path relative to any admitting ancestor.
local function literal_match(roots, key, visit)
  local found = false
  for slash in key:gmatch("()/") do
    local root = key:sub(1, slash - 1)
    if slash == 1 or (Path.is_windows and slash == 3 and root:match("^%a:$")) then
      root = key:sub(1, slash)
    end
    if roots[root] and root ~= key then
      if not visit then return true end
      if not visit(key, Path.relative_under(key, root)) then return false, true end
      found = true
    end
  end
  if roots[key] then
    if visit and not visit(key, key:match("[^/]+$") or ".") then return false, true end
    return true
  end
  return found
end

local function compile(scope, cwd, already_absolute, brackets, on_region, trace)
  cwd = Path.normalize(cwd)
  local includes = scope.include or {}
  local aliases = {}
  local function canonical(path)
    return Path.expand_short(path, aliases)
  end
  local cwd_key = Path.fold(canonical(cwd))
  local dirs, globs, excludes = {}, {}, {}
  -- Only single-path explanations need the original rule spellings. Keep the
  -- membership index and allocation-free predicate for bulk callers.
  local names = trace and {}
  -- Repeated input must still appear in missing-root diagnostics. Reuse
  -- the first bracket decision and predicate for identical query entries.
  local resolved = on_region and {}
  local function add_include(entry)
    if resolved and resolved[entry] then
      on_region(entry, resolved[entry])
      return
    end
    local region, pattern = include_region(entry, cwd, brackets)
    if on_region then
      resolved[entry] = region
      on_region(entry, region)
    end
    if pattern then
      local base = Path.fold(canonical(region))
      local prefix = base:sub(-1) == "/" and base or base .. "/"
      globs[#globs + 1] = { matcher = Path.absolute_glob(pattern), prefix = prefix }
      if names then names[globs[#globs]] = entry end
    else
      dirs[#dirs + 1] = Path.fold(canonical(region))
      if names then names[dirs[#dirs]] = entry end
    end
  end
  for _, entry in ipairs(includes) do
    add_include(entry)
  end
  local indexed, project, all_project
  if not trace and #dirs >= 16 then
    indexed, project = {}, {}
    for _, dir in ipairs(dirs) do
      -- Local paths need no walk over the absolute workspace prefix.
      if Path.key_under(cwd_key, dir) then all_project = true end
      if Path.key_under(dir, cwd_key) then
        project[Path.relative_under(dir, cwd_key)] = true
      else
        indexed[dir] = true
      end
    end
  end
  -- A **/literal/** exclusion matches a complete directory component with a
  -- following slash. A final file of the same name remains eligible. Compile
  -- all other patterns through the general glob matcher.
  local components = {}
  for _, pat in ipairs(scope.exclude or {}) do
    local component = pat:match("^%*%*/([%w_.-]+)/%*%*$")
    if component then
      components[Path.fold(component)] = pat
    else
      local original = pat
      if Path.is_absolute(pat) then pat = canonical(pat) end
      local matcher = Path.exclude_matcher(pat)
      if matcher then
        excludes[#excludes + 1] = matcher
        if names then names[matcher] = original end
      end
    end
  end
  if next(components) then
    excludes[#excludes + 1] = function(_, rel)
      for component in rel:gmatch("([^/]+)/") do
        if components[component] then
          if trace then trace.exclude = components[component] end
          return true
        end
      end
      return false
    end
  end

  local unrestricted_includes = #includes == 0
  local function allowed(key, rel, rule)
    if trace then
      trace.include = names[rule]
      trace.relative = rel
    end
    for _, ex in ipairs(excludes) do
      if ex(key, rel) then
        if trace and names[ex] then trace.exclude = names[ex] end
        return false
      end
    end
    return true
  end

  local function match_key(key)
    local project_rel = Path.key_under(key, cwd_key) and Path.relative_under(key, cwd_key)
    if unrestricted_includes then return allowed(key, project_rel or key) end

    -- Inside the project every include shares the same exclusion base. Outside,
    -- an exclusion relative to ANY admitting include wins, regardless of order.
    local included = false
    if indexed and project_rel then
      if all_project or project[project_rel] then return allowed(key, project_rel) end
      for slash in project_rel:gmatch("()/") do
        if project[project_rel:sub(1, slash - 1)] then return allowed(key, project_rel) end
      end
    elseif indexed then
      local veto
      included, veto = literal_match(indexed, key, #excludes > 0 and allowed)
      if veto then return false end
      if included and #excludes == 0 then return true end
    else
      for _, d in ipairs(dirs) do
        if Path.key_under(key, d) then
          if #excludes == 0 and not trace then return true end
          if project_rel then return allowed(key, project_rel, d) end
          -- An individual external file has its own name relative to its parent.
          local rel = key == d and d:match("[^/]+$") or Path.relative_under(key, d)
          if not allowed(key, rel, d) then return false end
          included = true
        end
      end
    end
    for _, g in ipairs(globs) do
      if g.matcher and key:sub(1, #g.prefix) == g.prefix then
        local rel = key:sub(#g.prefix + 1)
        if g.matcher:match(rel) ~= nil then
          if #excludes == 0 and not trace then return true end
          if project_rel then return allowed(key, project_rel, g) end
          if not allowed(key, rel == "" and "." or rel, g) then return false end
          included = true
        end
      end
    end
    return included
  end

  if already_absolute then
    return function(path)
      return match_key(Path.fold(canonical(path)))
    end
  end
  local base_cache = {}
  local function key_for(path)
    return Path.fold(canonical(Path.absolute(path, cwd, nil, base_cache)))
  end
  local function matches(path)
    return match_key(key_for(path))
  end
  -- Query adapters may need the same comparison key for additional filters.
  -- Keep compile() and the public predicate single-valued.
  if on_region then
    return matches,
      function(path)
        local key = key_for(path)
        return match_key(key), key
      end
  end
  return matches
end

function M.compile(scope, cwd, already_absolute, brackets)
  return compile(scope, cwd, already_absolute, brackets)
end

-- Report one decisive pair of rules. In particular, an external path can
-- match several includes with different bases. Keep checking until a veto.
function M.explain(scope, root, path, enabled)
  local result = { path = path, matched = true }
  if enabled == false then
    result.reason = "disabled"
    return result
  end
  result.matched = compile(scope, root, false, nil, nil, result)(path)
  if result.exclude then
    result.reason = "excluded"
  elseif not result.matched then
    result.reason = "no_include"
  elseif result.include then
    result.reason = "included"
  else
    result.reason = "default"
  end
  return result
end

function M.describe(decision)
  local reasons = {
    disabled = "scope disabled",
    default = "no include restriction",
    no_include = "no matching include",
  }
  local detail = decision.include and ("include " .. decision.include)
    or reasons[decision.reason]
    or "no include restriction"
  if decision.exclude then detail = detail .. ", exclude " .. decision.exclude end
  if decision.exclude and decision.relative then detail = detail .. " on " .. decision.relative end
  return ("%s %s (%s)"):format(
    decision.matched and "In scope" or "Out of scope",
    decision.path,
    detail
  )
end

-- Prove a directory cannot contain an admitted file without scanning it.
-- Literal includes may overlap in either direction (ancestor or descendant).
-- For globs, only their complete literal ancestor constrains the search region;
-- everything below it remains uncertain. Exclusions always take precedence.
function M.excluded_directory_matcher(scope, root, enabled)
  if enabled == false then
    return function()
      return false
    end
  end
  scope = scope or {}
  local aliases = {}
  local function key(path)
    return Path.fold(Path.expand_short(Path.absolute(path, root), aliases))
  end
  root = Path.normalize(root)
  local root_key = key(root)
  local regions, seen = {}, {}
  for _, entry in ipairs(scope.include or {}) do
    local region = key(include_region(entry, root))
    if not seen[region] then
      regions[#regions + 1], seen[region] = region, true
    end
  end
  -- A sorted lower bound finds a descendant without building every possible
  -- ancestor string (quadratic space for one deeply nested include).
  local large = #regions >= 16
  if large then table.sort(regions) end
  local function has_descendant(directory)
    local prefix = directory .. "/"
    local lo, hi = 1, #regions + 1
    while lo < hi do
      local mid = math.floor((lo + hi) / 2)
      if regions[mid] < prefix then
        lo = mid + 1
      else
        hi = mid
      end
    end
    return regions[lo] and regions[lo]:sub(1, #prefix) == prefix
  end
  local matches = #(scope.exclude or {}) > 0
    and M.compile({ include = {}, exclude = scope.exclude }, root, true)
  local descendants = {}
  for _, pattern in ipairs(scope.exclude or {}) do
    if pattern:sub(-3) == "/**" then
      if Path.is_absolute(pattern) then pattern = Path.expand_short(pattern, aliases) end
      descendants[#descendants + 1] = Path.exclude_matcher(pattern)
    end
  end
  local function classify(path)
    local directory = key(path)
    -- Outside-root exclusion bases depend on which include admitted each file.
    if directory == root_key or not Path.key_under(directory, root_key) then return false end
    if matches and not matches(directory) then return true end
    -- Match the trailing slash itself against the original /** pattern.
    -- Trimming vendor/** to vendor would also hide nested vendor directories.
    if #descendants > 0 then
      local rel = Path.relative_under(directory, root_key)
      for _, excludes in ipairs(descendants) do
        if excludes(directory .. "/", rel .. "/") then return true end
      end
    end
    if #regions == 0 then return false end -- empty includes admit everything
    if large then return not (literal_match(seen, directory) or has_descendant(directory)) end
    for _, region in ipairs(regions) do
      if Path.key_under(directory, region) or Path.key_under(region, directory) then
        return false
      end
    end
    return true
  end
  -- Repeated redraws are table lookups. Bound memory for long-lived scopes;
  -- paths beyond the cap still get the same result, without being memoized.
  local cached, count = {}, 0
  return function(path)
    if type(path) ~= "string" then return false end
    if cached[path] ~= nil then return cached[path] end
    local result = classify(path)
    if count < 4096 then
      cached[path], count = result, count + 1
    end
    return result
  end
end

local function everything()
  return true
end

-- Search roots never require scanning a whole filesystem to expand a glob.
-- The exact matcher is normative; adapters must not broaden these results.
function M.query(scope, root, enabled)
  scope = scope or {}
  local includes = scope.include or {}
  if enabled == false or (#includes == 0 and #(scope.exclude or {}) == 0) then
    return {
      roots = nil,
      restricted = false,
      in_scope = everything,
      matches = everything,
      excludes = {},
      missing = {},
    }
  end
  local roots, missing, seen = {}, {}, {}
  local function add_root(entry, path)
    local key = Path.fold(path)
    if seen[key] == nil then
      local stat = Platform.uv.fs_stat(path)
      seen[key] = stat ~= nil and (stat.type == "directory" or stat.type == "file")
      if seen[key] then roots[#roots + 1] = path end
    end
    if not seen[key] then missing[#missing + 1] = entry end
  end
  -- Resolve each include once so a bracket directory appearing or disappearing
  -- mid-query cannot change the search boundary independently of the matcher.
  local matches, matches_with_key = compile(scope, root, false, nil, add_root)
  if #includes == 0 then add_root(".", Path.absolute(".", root)) end
  return {
    roots = roots,
    restricted = true,
    in_scope = matches,
    matches = matches,
    _matches_with_key = matches_with_key,
    excludes = Platform.copy(scope.exclude or {}),
    missing = missing,
  }
end

return M
