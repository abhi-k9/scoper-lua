-- lua/scoper/pickers.lua
--
-- Search-within-scope commands. Three operations, three backends auto-
-- detected at call time so the user can drop either dependency without
-- crashing the plugin.
--
--   :ScoperFind     – fuzzy-find files within active scope
--   :ScoperGrep     – live grep within active scope
--   :ScoperReplace  – ordinary grug-far only for unrestricted scope queries
--
-- Backend preference (in order):
--   1. fzf-lua    – accepts `cwd` + multiple search paths
--   2. telescope  – accepts `search_dirs` and a filtering `entry_maker`
--   3. plain vim  – findfile() / :vimgrep with explicit project paths
--
-- Ripgrep receives anchored exclude globs. Telescope filters its parsed
-- entries through the same captured matcher as the compilation database;
-- it does not approximate Neovim globs with Lua patterns.
--
-- Empty includes search the whole loaded project, still applying excludes.
-- Scoping off ignores both lists. Unrestricted replace retains grug-far's cwd.

local State = require("scoper.state")
local Path = require("scoper.path")
local Util = require("scoper.util")

local M = {}

-- ---------------------------------------------------------------------------
-- Helper: get scope context as a single struct, or nil with a notify when
-- the active scope has includes but none has an existing file/search root
-- (so the user gets a clear error, not silent "search everything"
-- behavior). Unrestricted queries use nil roots. An exclude-only query starts
-- at the loaded project root and applies its matcher.
-- ---------------------------------------------------------------------------
local function get_context()
  -- Refresh external saves before reading membership or rejecting stale roots.
  local context = State.context()
  local scope = State.active_scope()
  if not scope then
    vim.notify("Scoper: no active scope", vim.log.levels.WARN)
    return nil
  end
  local cwd = State.root()
  local query = State.query()
  if query.restricted and #query.roots == 0 then
    vim.notify(
      ("Scoper: scope %q has no existing search roots. Use :ScoperAdd first."):format(
        State.active_name()
      ),
      vim.log.levels.WARN
    )
    return nil
  end
  return {
    name = query.restricted and State.active_name() or "all",
    cwd = cwd,
    dirs = query.roots,
    excludes = query.excludes,
    restricted = query.restricted,
    in_scope = query.matches,
    matches_with_key = query._matches_with_key,
    context = context,
  }
end
M._context = get_context

-- ---------------------------------------------------------------------------
-- The tools match an exclude against the paths they list: relative to the
-- cwd for a search dir inside it, but the full path for a dir outside it,
-- where is_in_scope matches relative to that include dir. So each exclude
-- is paired with what it is relative to: { glob = g } for the cwd, and
-- { glob = g, root = dir } for each search dir outside the cwd. An
-- absolute exclude is made relative to the cwd or the outside dir it lies
-- in. One in neither, or with a wildcard above them (C:/**/vendor), is
-- dropped on Windows; on Unix it anchors at each root, as any "/x" does.
-- The second result says whether any dir is outside the cwd.
-- ---------------------------------------------------------------------------
function M._anchor_excludes(excludes, dirs, cwd)
  local roots = { cwd }
  for _, d in ipairs(dirs or {}) do
    if not Path.is_under(d, cwd) then table.insert(roots, d) end
  end
  local out = {}
  for _, ex in ipairs(excludes) do
    local abs, placed = Path.is_absolute(ex), false
    -- the directory the pattern names before its first wildcard
    local lit = ex:match("^[^*?[{]*")
    if lit ~= ex then lit = lit:match("^(.*)/") or "" end
    for i, root in ipairs(roots) do
      if abs and Path.is_under(lit, root) then
        local rel = Path.relative(ex, root)
        rel = rel == "." and "**" or rel
        table.insert(out, { glob = "/" .. rel, root = i > 1 and root or nil })
        placed = true
      end
    end
    if not placed and not (abs and Path.is_windows) then
      for i, root in ipairs(roots) do
        table.insert(out, { glob = ex, root = i > 1 and root or nil })
      end
    end
  end
  return out, #roots > 1
end

-- Query roots are already resolved. Keep them literal, including bracket
-- characters. Like Scope.compile, use the project's exclusion base inside
-- cwd and each admitting root's exclusion base for external results.
local function find_row_visible(ctx)
  local aliases = {}
  local function key(path)
    return Path.fold(Path.expand_short(path, aliases))
  end
  local project = key(ctx.cwd)
  local roots = vim.tbl_map(key, ctx.dirs or { ctx.cwd })
  local is_git = Path.exclude_matcher(".git")
  return function(path, absolute)
    absolute = absolute or key(Path.absolute(path, ctx.cwd))
    local inside_project = Path.key_under(absolute, project)
    local admitted = false
    for _, root in ipairs(roots) do
      if Path.key_under(absolute, root) then
        if inside_project then
          return not is_git(absolute, Path.relative_under(absolute, project))
        end
        local rel = absolute == root and vim.fs.basename(root)
          or Path.relative_under(absolute, root)
        if is_git(absolute, rel) then return false end
        admitted = true
      end
    end
    return admitted
  end
end

-- Match every distinct run of grep filenames against this picker's snapshot.
-- Cache the decision (including false), never the row: coordinates and text
-- belong to each hit. Keeping one key bounds memory across live query edits.
local function grep_matcher(matches)
  local last, accepted
  return function(path)
    if path ~= last then
      last, accepted = path, matches(path)
    end
    return accepted
  end
end

-- Telescope entry_maker is a public filtering hook: returning nil discards
-- an entry. Wrap the normal/configured maker after it has parsed the filename,
-- so every supported glob uses State's matcher without a lossy translation.
-- Keep a matcher snapshot for the picker lifetime, even if the active scope
-- or global project changes while a picker is open.
function M._telescope_entry_maker(ctx, factory, opts, hide_git)
  local make = opts.entry_maker
  local custom = make or opts.entry_index
  local in_scope = (hide_git and ctx.matches_with_key) or ctx.in_scope or State.matcher(ctx.cwd)
  if not hide_git then in_scope = grep_matcher(in_scope) end
  local outside_git = hide_git and find_row_visible(ctx)
  return function(line)
    if not make then make = factory(opts) end
    local entry = make(line)
    if not entry then return nil end
    -- Default makers parse filename relative to the captured project. Reading
    -- their lazy path probes the filesystem even for rows we discard. Custom
    -- makers and index overrides can intentionally supply a different path.
    local path = (custom and entry.path) or entry.filename or (hide_git and entry.value)
    if type(path) ~= "string" or path == "" then return nil end
    local accepted, key = in_scope(path)
    if not accepted or outside_git and not outside_git(path, ctx.matches_with_key and key) then
      return nil
    end
    return entry
  end
end

-- The backend expands environment variables and special leading characters
-- even in supplied paths. Refuse a search whose actual target would change;
-- filtering wrong-directory results alone would only conceal missing results.
local function telescope_literal_paths(ctx)
  local expand = require("telescope.utils").path_expand
  local function literal(path)
    local ok, expanded = pcall(expand, path)
    if
      not ok
      or (
        expanded ~= path
        and Path.fold(Path.absolute(expanded, ctx.cwd)) ~= Path.fold(Path.absolute(path, ctx.cwd))
      )
    then
      vim.notify(
        ("Scoper: Telescope cannot preserve the literal directory %q; search refused."):format(path),
        vim.log.levels.WARN
      )
      return false
    end
    return true
  end
  if not literal(ctx.cwd) then return false end
  if not ctx.dirs then return true end
  local paths = {}
  for _, dir in ipairs(ctx.dirs) do
    local path = Path.relative(dir, ctx.cwd)
    if not literal(path) then return false end
    -- Telescope appends these operands directly to the finder argv.
    paths[#paths + 1] = path:sub(1, 1) == "-" and "./" .. path or path
  end
  return true, paths
end

-- Re-check per call so a backend installed mid-session is picked up.
local has = Util.has

-- ---------------------------------------------------------------------------
-- Telescope: non-closing <M-p> mapping that shows the highlighted entry's
-- absolute path in the prompt title without dismissing the picker.
-- This mapping is implemented only for Telescope. Registered through
-- telescope's `map`: keys set behind its back are overwritten by its
-- defaults, and <C-p> is its "previous entry".
--
-- We update the prompt's title rather than firing vim.notify so the path
-- doesn't fight the picker for screen real estate.
-- ---------------------------------------------------------------------------
local function attach_show_path_mapping(prompt_bufnr, map)
  local action_state = require("telescope.actions.state")

  local function show_path()
    local entry = action_state.get_selected_entry()
    if not entry then return end
    local p = entry.path or entry.filename or entry.value
    if type(p) ~= "string" then return end
    local picker = action_state.get_current_picker(prompt_bufnr)
    p = Path.absolute(p, picker and picker.cwd or Path.cwd())
    if picker and picker.prompt_border and picker.prompt_border.change_title then
      picker.prompt_border:change_title(p)
    else
      -- Older telescope, or different border type — fall back to notify.
      vim.notify(p, vim.log.levels.INFO, { title = "Scoper" })
    end
  end

  map({ "i", "n" }, "<M-p>", show_path, { desc = "Scoper: show full path" })
  local function show_help()
    require("telescope.actions").which_key(prompt_bufnr)
  end
  map({ "i", "n" }, "<F1>", show_help, { desc = "Show picker keys" })
  map("n", "g?", show_help, { desc = "Show picker keys" })
  -- Returning true keeps telescope's own default mappings active.
  return true
end

-- ---------------------------------------------------------------------------
-- One ripgrep exclude flag, shell-quoted. fzf-lua's rg_opts / fd_opts are
-- spliced into a SHELL command line, so the glob must be escaped:
-- unquoted, a glob containing a space splits into two arguments and `*` /
-- `**` are exposed to the shell's pathname expansion. The pickers pass
-- fzf-lua's own escaper (it knows the cmd.exe rules fzf-lua runs with on
-- Windows); vim.fn.shellescape follows 'shell' and 'shellslash' instead.
-- Not used for grug-far, whose `flags` field is parsed by grug-far itself
-- rather than by a shell. Extracted (underscore = internal) so
-- pickers_spec can assert the quoting.
-- ---------------------------------------------------------------------------
function M._rg_exclude(glob, escape)
  return (escape or vim.fn.shellescape)("--glob=!" .. glob)
end

-- ripgrep globs for `excludes` when searching `dirs` (M._anchor_excludes).
-- Below a dir outside the cwd ripgrep matches the full path, so the glob
-- goes below that dir, with the dir's glob syntax escaped and a leading
-- "/" doubled (ripgrep strips one as the anchor). With such a dir in the
-- search, a cwd glob matching at any depth is split into forms whose
-- first component must be a name — not "" or a drive, as in a full path —
-- so it can't match the folders above that dir.
function M._rg_globs(excludes, dirs, cwd)
  local anchored, outside = M._anchor_excludes(excludes, dirs, cwd or vim.uv.cwd())
  local out = {}
  for _, a in ipairs(anchored) do
    local body, deep = a.glob, not a.glob:gsub("/+$", ""):find("/", 1, true)
    while body:sub(1, 3) == "**/" do
      body, deep = body:sub(4), true
    end
    if a.root then
      local dir = a.root:gsub("[%[{}*?]", "[%0]")
      local glob = dir .. (deep and "/**/" or "/") .. body:gsub("^/+", "")
      table.insert(out, (glob:gsub("^/", "//")))
    elseif outside and deep then
      table.insert(out, "/" .. body)
      for _, head in ipairs(Path.is_windows and { "?", "?*[!:]" } or { "?*" }) do
        table.insert(out, head .. "/**/" .. body)
      end
    else
      table.insert(out, a.glob)
    end
  end
  return out
end

-- Keep every explicit operand: rg may enter an ignored directory or symlink
-- supplied on the command line even when it skips it during a parent walk.
-- An anchored negative glob skips just that entry during traversal; rg still
-- visits the explicit operand. Only relative, in-project operands share this
-- glob namespace. Leave rebased literal/external paths to their existing logic.
local function overlap_flags(dirs, cwd)
  local flags, roots = {}, {}
  if not dirs or #dirs < 2 then return flags end
  for _, dir in ipairs(dirs) do
    roots[Path.fold(dir)] = true
  end
  local project = Path.fold(cwd)
  for _, dir in ipairs(dirs) do
    local key = Path.fold(dir)
    if key ~= project and Path.key_under(key, project) then
      local parent = vim.fs.dirname(key)
      while parent and Path.key_under(parent, project) do
        if roots[parent] then
          local rel = Path.relative(dir, cwd)
          flags[#flags + 1] = "--glob=!/" .. rel:gsub("([*?%[%]{}\\])", "\\%1")
          break
        end
        local next_parent = vim.fs.dirname(parent)
        if parent == project or next_parent == parent then break end
        parent = next_parent
      end
    end
  end
  return flags
end

-- ripgrep matches globs case-sensitively unless told otherwise; on Windows
-- the clangd filter and is_in_scope ignore case, so ripgrep must too.
local function rg_case_flag()
  return Path.is_windows and " --glob-case-insensitive" or ""
end

-- :ScoperFind lists files reached through directory links below the
-- scope's dirs, even when the link points outside them; set
-- `vim.g.scoper_follow_links = false` to stay inside the dirs themselves.
-- Read at call time, applied to both the fzf-lua and telescope backends.
local function follow_links()
  return vim.g.scoper_follow_links ~= false
end

-- A query may include individual files/globs, whose literal search roots
-- are intentionally broader than the exact include predicate. Filter raw
-- backend rows before decorating them, using the captured scope. Closures
-- stay in this editor: fzf-lua's subprocess serializer cannot retain them.
function M._fzf_transform(ctx, grep)
  local matches = grep and grep_matcher(ctx.in_scope) or ctx.in_scope
  local parse_opts = { cwd = ctx.cwd }
  return function(line, opts)
    local path = line
    if grep then
      -- Our --color=always rg command delimits the filename independently
      -- of the hit text. fzf-lua's general action parser stats every colon
      -- prefix and looks up buffers. Only trust this exact raw field layout.
      -- Leave plain rows, colon paths, home expansion and icons to fzf-lua.
      path = line:match(
        "^\27%[0m\27%[35m([^\27:\r\n]+)\27%[0m:\27%[0m\27%[32m%d+\27%[0m:\27%[0m%d+\27%[0m:"
      )
      if not path or path:sub(1, 1) == "~" or path:find("\226\128\130", 1, true) then
        path = require("fzf-lua.path").entry_to_file(line, parse_opts).path
      end
    end
    if type(path) ~= "string" or not matches(path) then return nil end
    return require("fzf-lua.make_entry").file(line, opts)
  end
end

local function exact_fzf(opts, ctx, grep)
  if ctx.restricted then
    opts.multiprocess = false
    opts.fn_transform = M._fzf_transform(ctx, grep)
  end
  return opts
end

-- ---------------------------------------------------------------------------
-- :ScoperFind
-- ---------------------------------------------------------------------------

-- Build the 'path' value the plain-vim :find fallback uses: each scope dir
-- with a recursive "/**" suffix, comma-joined. Spaces and commas inside a
-- dir are backslash-escaped, as 'path' requires (:h 'path'); an unescaped
-- comma would split one dir into two bogus entries. Dirs are normalized to
-- forward slashes, so a backslash here is always an escape, never a
-- Windows separator.
--
-- The "/**" MUST be appended to EVERY dir: `table.concat(dirs, ",") ..
-- "/**"` would attach it to only the LAST dir, and `:find` would treat the
-- others as non-recursive. Extracted (underscore = internal) so
-- pickers_spec can assert the per-dir behaviour.
function M._find_path(dirs)
  local parts = {}
  for _, d in ipairs(dirs) do
    if Path.is_windows then d = Path.expand_short(Path.normalize(d)) end
    parts[#parts + 1] = (d:gsub("[ ,]", "\\%0")) .. "/**"
  end
  return table.concat(parts, ",")
end

-- External roots can overlap the project or each other, and a glob may admit
-- only some files below its search root. Only the exact per-row matcher knows
-- which exclusion bases apply there. Keep early pruning for in-project searches.
local function search_excludes(ctx, cwd)
  for _, dir in ipairs(ctx.dirs or {}) do
    if not Path.is_under(dir, cwd) then return {} end
  end
  return ctx.excludes
end

-- fzf-lua expands cwd during setup and resume. Run from a literal ancestor
-- when a component has expand() syntax. Pass the actual roots as quoted
-- operands and keep the captured matcher for project-relative exclusions.
local function fzf_roots(ctx)
  local cwd = ctx.cwd or State.root()
  local base = cwd
  while base:find("[$*`?%[{]") do
    local parent = vim.fs.dirname(base)
    if not parent or parent == base then return nil end
    base = parent
  end
  return base, base ~= cwd and (ctx.dirs or { cwd }) or nil
end

local function quoted_roots(roots, escape)
  return table.concat(vim.tbl_map(escape, roots), " ")
end

-- fzf-lua files() options for `ctx`. ripgrep lists the files when it is
-- installed (fzf-lua would pick fd first; fd can't match excludes
-- case-insensitively), with the search dirs appended to the command the
-- way fzf-lua appends `search_paths`: relative to the project root and quoted.
-- `.git` is excluded explicitly because hidden files are listed.
function M._fzf_files_opts(ctx, escape)
  local cwd, literal_roots = fzf_roots(ctx)
  if not cwd then return nil end
  local opts = { prompt = ("Find [%s]> "):format(ctx.name), cwd = cwd }
  local excludes = vim.list_extend({ ".git" }, literal_roots and {} or search_excludes(ctx, cwd))
  local follow = follow_links() and " --follow" or ""
  if vim.fn.executable("rg") == 1 then
    local parts = { "rg --files --color=never --hidden" .. follow .. rg_case_flag() }
    for _, ex in ipairs(M._rg_globs(excludes, ctx.dirs, cwd)) do
      table.insert(parts, M._rg_exclude(ex, escape))
    end
    if not literal_roots then
      for _, flag in ipairs(overlap_flags(ctx.dirs, cwd)) do
        parts[#parts + 1] = escape(flag)
      end
    end
    -- Quoting protects shell syntax; -- protects directory names that rg
    -- would otherwise parse as options (for example an include named -U).
    if literal_roots then
      table.insert(parts, "-- " .. quoted_roots(literal_roots, escape))
    elseif ctx.dirs and #ctx.dirs > 0 then
      table.insert(parts, "--")
      for _, d in ipairs(ctx.dirs) do
        table.insert(parts, escape(Path.relative(d, cwd)))
      end
    end
    opts.cmd = table.concat(parts, " ")
    return exact_fzf(opts, ctx, false)
  end
  -- Setting fd_opts REPLACES fzf-lua's default fd options wholesale (it
  -- doesn't merge), so the essentials are rebuilt around our excludes,
  -- which fd gets as written.
  local parts = { "--color=never --type f --type l --hidden" .. follow }
  for _, ex in ipairs(excludes) do
    table.insert(parts, "--exclude " .. escape(ex))
  end
  if literal_roots then
    local fd = vim.fn.executable("fdfind") == 1 and "fdfind" or "fd"
    if vim.fn.executable(fd) == 0 then return nil end
    opts.cmd = fd
      .. " "
      .. table.concat(parts, " ")
      .. " -- . "
      .. quoted_roots(literal_roots, escape)
    return exact_fzf(opts, ctx, false)
  end
  opts.fd_opts = table.concat(parts, " ")
  opts.search_paths = ctx.dirs
  return exact_fzf(opts, ctx, false)
end

function M.find()
  local ctx = get_context()
  if not ctx then return end
  -- fd accepts only directory roots. With individual-file includes and no
  -- ripgrep, retain the exact native lookup instead of handing fd bad roots.
  local files_without_rg = vim.fn.executable("rg") ~= 1
    and vim.iter(ctx.dirs or {}):any(function(root)
      local stat = vim.uv.fs_stat(root)
      return stat and stat.type == "file"
    end)

  -- fzf-lua first (snappier on big trees). We search ALL of the scope's
  -- directories, not just the first.
  --
  -- Resolve every picker from the loaded project root. A window-local or
  -- tab-local cwd must not change the meaning of project-relative excludes.
  --
  -- To force the telescope backend instead, set
  -- `vim.g.scoper_picker = "telescope"`.
  if not files_without_rg and Util.prefer_fzf() then
    local opts = M._fzf_files_opts(ctx, require("fzf-lua.libuv").shellescape)
    if opts then
      require("fzf-lua").files(opts)
      return
    end
  end

  if not files_without_rg and has("telescope.builtin") then
    local ok, paths = telescope_literal_paths(ctx)
    if not ok then return end
    local config = require("telescope.config")
    local opts = {
      prompt_title = ("Find [%s]"):format(ctx.name),
      cwd = ctx.cwd,
      search_dirs = paths,
      hidden = true,
      follow = follow_links(),
      attach_mappings = attach_show_path_mapping,
    }
    local entry_opts = vim.tbl_extend("force", config.values, config.pickers.find_files or {}, opts)
    local flags = overlap_flags(ctx.dirs, ctx.cwd)
    local cmd = entry_opts.find_command or { "rg", "--files", "--color", "never" }
    if
      #flags > 0
      and type(cmd) == "table"
      and cmd[1] == "rg"
      and not vim.tbl_contains(cmd, "--")
    then
      opts.find_command = vim.list_extend(vim.deepcopy(cmd), flags)
    end
    opts.entry_maker =
      M._telescope_entry_maker(ctx, require("telescope.make_entry").gen_from_file, entry_opts, true)
    require("telescope.builtin").find_files(opts)
    return
  end

  -- Plain-vim fallback: findfile() over the scope dirs (each made
  -- recursive, see M._find_path), then the first match that is in scope.
  -- The search path is passed to findfile() rather than set in 'path', so
  -- a prompt left open or cancelled can't leave the option changed.
  local source = vim.api.nvim_get_current_win()
  vim.ui.input({ prompt = ("Find [%s] file: "):format(ctx.name) }, function(name)
    if not name or name == "" or not vim.api.nvim_win_is_valid(source) then return end
    local ok, err = pcall(vim.api.nvim_win_call, source, function()
      local file, found = M._find_in_scope(ctx, name, true)
      if not file then
        vim.notify(
          found > 0
              and ("Scoper: %q only matches excluded files in scope %q"):format(name, ctx.name)
            or ("Scoper: no file %q in scope %q"):format(name, ctx.name),
          vim.log.levels.WARN
        )
        return
      end
      vim.cmd.edit(vim.fn.fnameescape(file))
    end)
    if not ok then vim.notify(tostring(err), vim.log.levels.ERROR) end
  end)
end

local function literal_glob_path(path)
  if not Path.is_windows then return vim.fn.fnameescape(path) end
  -- In a Windows glob a backslash may be a directory separator. Character
  -- classes quote literal metacharacters without changing the path components.
  path = path:gsub("\\", "/")
  if Path.is_absolute(path) then path = Path.expand_short(path) end
  return (path:gsub("[$%[%]*?{}`]", "[%0]"))
end

-- findfile() expands environment variables in its directory list, even when
-- the caller escapes the dollar sign. For literal-dollar roots, glob() can
-- quote the directory and the requested filename separately from the **.
local function native_matches(name, dirs)
  if not vim.iter(dirs):any(function(dir)
    return dir:find("$", 1, true)
  end) then
    return vim.fn.findfile(name, M._find_path(dirs), -1)
  end
  local matches = {}
  local suffixes = vim.list_extend({ "" }, vim.opt_local.suffixesadd:get())
  for _, dir in ipairs(dirs) do
    for _, suffix in ipairs(suffixes) do
      local pattern = literal_glob_path(name .. suffix)
      if not Path.is_absolute(name) then pattern = literal_glob_path(dir) .. "/**/" .. pattern end
      for _, file in ipairs(vim.fn.glob(pattern, true, true)) do
        if vim.fn.filereadable(file) == 1 then table.insert(matches, file) end
      end
    end
    if Path.is_absolute(name) then break end
  end
  return matches
end

-- The plain-vim :ScoperFind lookup: the absolute path of the first file
-- called `name` below the scope's dirs that the scope's excludes don't
-- hide (or nil), and how many files of that name there were in all.
-- The prompt only needs to distinguish zero matches from all excluded.
-- Stop at the first eligible row there. Other callers still get an exact
-- distinct count. Explicit files keep precedence over directory walks.
function M._find_in_scope(ctx, name, first_only)
  local dirs, seen = {}, {}
  local count, selected = 0, nil
  local in_scope = ctx.in_scope or State.matcher(ctx.cwd)
  local function visit(file, key)
    if seen[key] then return end
    seen[key] = true
    count = count + 1
    if not selected then
      local full = vim.fn.fnamemodify(file, ":p")
      if in_scope(full) then selected = full end
    end
    return first_only and selected
  end
  for _, root in ipairs(ctx.dirs or { ctx.cwd or State.root() }) do
    local stat = vim.uv.fs_stat(root)
    if stat and stat.type == "file" then
      local key = Path.key(root)
      if name == vim.fs.basename(root) or Path.fold(Path.absolute(name, ctx.cwd)) == key then
        if visit(root, key) then return selected, count end
      end
    else
      dirs[#dirs + 1] = root
    end
  end
  if #dirs > 0 then
    for _, file in ipairs(native_matches(name, dirs)) do
      if visit(file, Path.fold(Path.absolute(file, ctx.cwd))) then break end
    end
  end
  return selected, count
end

-- ---------------------------------------------------------------------------
-- :ScoperGrep
-- ---------------------------------------------------------------------------

-- fzf-lua live_grep() options for `ctx`. fzf-lua appends the query after
-- rg_opts, so they must end in `-e` like its defaults do: a query starting
-- with "-" (`-Wall`) is then still a pattern, not a flag. Use the loaded
-- project root for cwd, just as M.find does.
function M._fzf_grep_opts(ctx, query, escape)
  local cwd, literal_roots = fzf_roots(ctx)
  if not cwd then return nil end
  local parts = {
    "--column --line-number --no-heading --color=always --smart-case --max-columns=4096"
      .. rg_case_flag(),
  }
  for _, ex in ipairs(M._rg_globs(literal_roots and {} or search_excludes(ctx, cwd), ctx.dirs, cwd)) do
    table.insert(parts, M._rg_exclude(ex, escape))
  end
  if literal_roots then
    table.insert(parts, "--with-filename")
  else
    for _, flag in ipairs(overlap_flags(ctx.dirs, cwd)) do
      parts[#parts + 1] = escape(flag)
    end
  end
  table.insert(parts, "-e")
  return exact_fzf({
    prompt = ("Grep [%s]> "):format(ctx.name),
    cwd = cwd,
    search_paths = ctx.dirs,
    filespec = literal_roots and ("-- " .. quoted_roots(literal_roots, escape)) or nil,
    query = query or "",
    rg_opts = table.concat(parts, " "),
  }, ctx, true)
end

-- `pattern` for :vimgrep /…/: every "/" not already escaped gets a
-- backslash, since "/" is the delimiter. An escaped one (an odd number of
-- backslashes before it, as in "abc\/def") is left alone; escaping it again
-- would end the pattern there.
function M._vimgrep_pattern(pattern)
  return (
    pattern:gsub("(\\*)/", function(bs)
      return #bs % 2 == 0 and bs .. "\\/" or bs .. "/"
    end)
  )
end

function M.grep(initial_query)
  local ctx = get_context()
  if not ctx then return end

  if Util.prefer_fzf() then
    local opts = M._fzf_grep_opts(ctx, initial_query, require("fzf-lua.libuv").shellescape)
    if opts then
      require("fzf-lua").live_grep(opts)
      return
    end
  end

  if has("telescope.builtin") then
    local ok, paths = telescope_literal_paths(ctx)
    if not ok then return end
    local config = require("telescope.config")
    local configured = config.pickers.live_grep or {}
    local flags = overlap_flags(ctx.dirs, ctx.cwd)
    local additional = configured.additional_args or config.values.additional_args
    require("telescope.builtin").live_grep({
      prompt_title = ("Grep [%s]"):format(ctx.name),
      cwd = ctx.cwd,
      search_dirs = paths,
      default_text = initial_query or "",
      attach_mappings = attach_show_path_mapping,
      -- Telescope passes its resolved options here before starting a job.
      -- Construct the default maker lazily, after it has also determined
      -- whether custom rg arguments omit coordinates or invert matches.
      additional_args = function(opts)
        local args = additional
        if type(args) == "function" then args = args(opts) end
        args = args or {}
        opts.entry_maker =
          M._telescope_entry_maker(ctx, require("telescope.make_entry").gen_from_vimgrep, opts)
        local argv = opts.vimgrep_arguments or config.values.vimgrep_arguments
        if #flags > 0 and (not argv or argv[1] == "rg") and not vim.tbl_contains(args, "--") then
          return vim.list_extend(vim.deepcopy(args), flags)
        end
        return args
      end,
    })
    return
  end

  -- Plain-vim fallback: :vimgrep across the dirs. Slow on big trees.
  local pattern = initial_query
  if not pattern or pattern == "" then
    pattern = vim.fn.input("Grep pattern: ")
    if pattern == "" then return end
  end
  local files = {}
  -- Expand DOS short names before the native wildcard parser sees them.
  for _, d in ipairs(ctx.dirs or { ctx.cwd }) do
    d = Path.expand_short(d)
    local stat = vim.uv.fs_stat(d)
    table.insert(files, vim.fn.fnameescape(d) .. (stat and stat.type == "file" and "" or "/**/*"))
  end
  -- nvim_cmd with bar = false: a "|" or '"' in the pattern is part of it,
  -- not a command separator or comment. vimgrep THROWS E480 when nothing
  -- matches; report that as a message instead of an error trace.
  local ok, err = pcall(vim.api.nvim_cmd, {
    cmd = "vimgrep",
    args = { ("/%s/gj"):format(M._vimgrep_pattern(pattern)), unpack(files) },
    magic = { file = true, bar = false },
  }, {})
  if not ok then
    if tostring(err):find("E480", 1, true) then
      vim.notify(("Scoper: no matches in scope %q"):format(ctx.name))
    else
      vim.notify(tostring(err), vim.log.levels.ERROR)
    end
    return
  end
  -- vimgrep can't take excludes; apply the scope's excludes to the result
  -- so this backend agrees with the fzf-lua / telescope ones.
  if ctx.restricted or #ctx.excludes > 0 then
    local in_scope = ctx.in_scope or State.matcher()
    -- getqflist() returns a private copy. Compact it in order and cache
    -- just one buffer decision, never its hit coordinates or text.
    local kept = vim.fn.getqflist()
    local last, accepted
    local write = 1
    for i = 1, #kept do
      local item = kept[i]
      if item.bufnr ~= last then
        last = item.bufnr
        accepted = last == 0 or in_scope(vim.api.nvim_buf_get_name(last))
      end
      if accepted then
        kept[write] = item
        write = write + 1
      end
    end
    for i = write, #kept do
      kept[i] = nil
    end
    vim.fn.setqflist({}, "r", { items = kept })
    if #kept == 0 then
      vim.notify(("Scoper: no matches in scope %q (all excluded)"):format(ctx.name))
      return
    end
  end
  vim.cmd("copen")
end

-- ---------------------------------------------------------------------------
-- :ScoperReplace delegates only unrestricted searches to grug-far. Its
-- pinned backend resolves paths and spawns deferred jobs against whichever
-- window is current at that later time; it has no durable per-instance cwd
-- API. A result-window :lcd therefore cannot enforce an active scope.
-- ---------------------------------------------------------------------------
function M.replace(prefills)
  local ctx = get_context()
  if not ctx then return end

  if ctx.restricted then
    vim.notify(
      "Scoper: scoped replace is unavailable: grug-far cannot preserve the project directory "
        .. "for deferred searches and writes after window changes. Use :ScoperGrep to inspect "
        .. "the scope, or use :GrugFar explicitly for unscoped replacement.",
      vim.log.levels.WARN
    )
    return
  end

  if not has("grug-far") then
    vim.notify("Scoper: grug-far.nvim is not installed", vim.log.levels.ERROR)
    return
  end

  require("grug-far").open({ prefills = prefills or {} })
end

-- ---------------------------------------------------------------------------
-- :ScoperTogglePicker
-- ---------------------------------------------------------------------------
-- Flips `vim.g.scoper_picker` between "fzf" (default — uses fzf-lua) and
-- "telescope". The value is only read at the moment a picker is invoked,
-- so flipping it takes effect on the very next :ScoperFind / :ScoperGrep
-- with no restart needed.
--
-- We treat any unset / nil value as "fzf" so the default behaviour is
-- preserved. Setting it to "telescope" gives you the <M-p>-shows-path
-- feature documented above; nothing else changes.
function M.toggle_picker()
  local current = vim.g.scoper_picker or require("scoper").config.picker or "auto"
  local next_picker = (current == "telescope") and "fzf" or "telescope"
  vim.g.scoper_picker = next_picker
  vim.notify(("Scoper picker → %s"):format(next_picker), vim.log.levels.INFO)
end

return M
