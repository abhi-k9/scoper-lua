# Scoper for Neovim

Use named scopes to narrow file searches, grep results and, optionally, the
compilation database clangd indexes. A scope can include directories, files
and globs. The project’s selected build stays the same when you switch scopes.

## Install (lazy.nvim)

Scoper supports Neovim 0.12.x and 0.13.x, starting at 0.12.0. Save this
[lazy.nvim](https://lazy.folke.io/) spec in your plugin configuration.
`main` tells lazy.nvim which module provides `setup()`.

```lua
return {
  "abhi-k9/scoper-lua",
  main = "scoper",
  lazy = false,
  opts = {},
}
```

For a local checkout, replace `"abhi-k9/scoper-lua",` with
`dir = "/absolute/path/to/scoper-lua",`. For an unpacked release, follow the
[runtime path instructions](../README.md#try-a-scope). Use one installation
per editor so the commands and Lua modules come from the same copy.

The plugin works without a standalone executable. Telescope and fzf-lua are
optional. See [search within scope](#search-within-scope) for backend details
and [clangd integration](#clangd-integration) to enable automatic filtering.

## Try a scope

Start Neovim in the project root. For a fresh project with `services/api` and
`shared/proto` directories, try these commands.

```vim
:ScoperNew api
:ScoperAdd services/api/ shared/proto/
:ScoperExclude **/node_modules/**
:ScoperToggle
:ScoperShow
:ScoperGrep TODO
```

The panel should show scope `api` with filtering enabled. Press `q` to close
it before searching. `:ScoperGrep` and `:ScoperFind` now search the two
selected directories. Your existing search mappings stay unchanged.
If you already use scopes, check `:ScoperStatus` first and skip
`:ScoperToggle` when filtering is already enabled.


## Commands

Scope membership/management commands accept a list of arguments on the command line
(whitespace-separated; a directory containing spaces is written
`my\ dir`, which is what tab completion inserts) or
zero arguments to open an interactive selector. Selectors come in
three shapes:

- **Multi-select picker** — `:ScoperRemove`, `:ScoperRemoveExclude`, `:ScoperDelete`. Choose
  any subset of an enumerable list. Backend-dependent:
  - *fzf-lua*: `<Tab>` toggles a row, `<C-a>` toggles all, `<CR>`
    confirms the selection (or just the highlighted row if you didn't
    toggle anything).
  - *telescope*: `<Tab>` / `<S-Tab>` toggle rows; `<CR>` confirms the
    toggle set, or the highlighted row if none were toggled.
  - *plain `vim.ui.select` fallback* (no picker plugin loaded): a
    loop appears with a `(done)` sentinel as the first option — pick
    one item, the picker re-opens with that item removed and the
    running count in the prompt, repeat until you select `(done)` or
    hit `<Esc>` to commit whatever you've collected so far.
- **Free-form text loop** — `:ScoperAdd`. Arbitrary directories can't
  be enumerated up front, so this is iterative text input rather than
  a picker. Each `<CR>` adds the typed path and re-prompts with the
  parent pre-filled; empty input ends. Tab completes literal directory prefixes
  from the Scoper project root. Glob input skips filesystem completion.
- **Single-pick** — `:ScoperUse` (single-select picker over scope
  names; exactly one scope is active at a time) and `:ScoperNew`
  (free-form text input for the new scope's name).

### Scope membership

An existing `lib[ab]` directory can be selected literally by its absolute
path, including under the project root. A relative `lib[ab]/*.cpp` keeps
its character-class meaning. You can keep both rules. Use the same absolute
or relative form with `:ScoperRemove` to remove one independently. To change
a relative rule to a literal, remove it and add the absolute path.

| Command | What |
|---|---|
| `:ScoperAdd [path...]` | Add directories, files or globs (`~` and `$VARS` expand). Missing paths remain selected with a warning. Path-prefix completion stops at glob syntax to avoid recursive scans while typing. No args → interactive directory-input loop. |
| `:ScoperRemove [path...]` | Remove include paths/globs. No args → multi-select picker of current includes. |
| `:ScoperExclude [glob]` | Add a deny pattern (e.g. `**/dist/**`); the whole argument is one glob. A glob `vim.glob` can't parse is refused with a warning. No args → prompt. |
| `:ScoperRemoveExclude [glob]` | Remove a deny pattern. No args → multi-select picker of current excludes. |
| `:ScoperClear` | Empty includes of active scope (excludes kept). |
| `:ScoperCompileInfo [path]` | [Inspect recorded compilation commands](#inspect-compilation-commands) for the current buffer or a supplied path. |
| `:ScoperExplain [path]` | Explain one scope decision. With no argument, inspect the current buffer. Relative paths use the project root. |
| `:ScoperShow` | Panel: scope, project/revision, persistence and selected/effective database status. |

### Project configuration

Put an optional `.scoper.json` in the project root. This example selects the
`api` scope on first load and excludes generated files.

```json
{
  "version": 1,
  "scopes": {
    "api": {
      "include": ["services/api", "shared/proto"],
      "exclude": ["**/generated/**"]
    }
  },
  "active": "api",
  "enabled": true
}
```

Project settings apply on load. For a project with saved state, reload the
settings first. Use `:ScoperConfigReload!` only when you also want to import
the scope definitions.

| Command | Effect |
|---|---|
| `:ScoperConfigExport` | Write settings and named scopes to a new `.scoper.json`. Review paths before sharing it. |
| `:ScoperConfigExport!` | Replace an existing configuration file. |
| `:ScoperConfigReload` | Reload settings and keep saved scope definitions. |
| `:ScoperConfigReload!` | Also replace matching scopes and apply any specified `active` and `enabled` values. Other scopes and the saved build selection survive. |

Put shared options such as `picker`, `default_excludes`, `compilation_database`
and `lsp.mode` under `settings`. Keep executable paths, compiler trust and Lua
callbacks in your own Neovim configuration. See [configuration precedence](architecture.md#configuration-and-state).


### Scope management

| Command | What |
|---|---|
| `:ScoperNew [name]` | Create a new scope and switch to it. Names may contain letters, digits, `.`, `-`, `_` only — they become directory components in the clangd cache, so `/`, `\`, `:`, `*` etc. are rejected with an error. |
| `:ScoperUse [name]` | Switch active scope. No args → picker. |
| `:ScoperDelete [name...]` | Delete one or more scopes. No args → multi-select picker. |
| `:ScoperScopes` | List all scopes for this project. |
| `:ScoperReload[!]` | Resolve the configured root again and reload saved state. Use `!` to discard edits in the current project. |

### Toggle / status

| Command | What |
|---|---|
| `:ScoperToggle` | Enable / disable scoping. When disabled, everything is in scope (see below). |
| `:ScoperStatus` | Echo `Scoper: ON · scope="foo" · N include · M exclude`. |

Fresh projects start with scoping disabled. `:ScoperToggle` inverts the saved
state rather than always enabling it; check `:ScoperStatus` when reopening an
existing project. The enabled state is persisted alongside the active scope.

### Search within scope

See [scope matching](#how-it-decides-whats-in-scope) for include and exclude rules.

| Command | What |
|---|---|
| `:ScoperFind` | Fuzzy-find files within **all** active include paths/globs (fzf-lua → telescope → filename prompt). |
| `:ScoperGrep [query]` | Live grep within **all** active include paths/globs (fzf-lua → telescope → :vimgrep fallback). |
| `:ScoperReplace` | Open ordinary grug-far only when scoping is unrestricted; restricted replacement is refused. |
| `:ScoperTogglePicker` | Switch the backend of `:ScoperFind` / `:ScoperGrep` between fzf-lua and telescope (sets `vim.g.scoper_picker`). |

While scoping is off, these commands ignore includes and excludes. Empty
includes while enabled mean include everything, then apply all exclusions. Find and grep use the loaded project
root; unrestricted replacement retains grug-far's ordinary current-directory
behavior. All three find/grep backends apply the excludes; the native filename
prompt uses `findfile()` to open the first match allowed by the scope.

**Scoped replacement is unavailable with the pinned grug-far backend.** Its
deferred searches and file writes resolve relative paths using the window
that is current when each operation runs. Switching windows can therefore
change exclusion matching or file destinations even if its result window
has a project-local directory. The backend exposes no durable per-instance
working-directory API, so `:ScoperReplace` refuses an active restricted
scope before opening it. Use `:ScoperGrep` to inspect the scope. Direct
`:GrugFar` remains available for explicitly unscoped replacement.

`:ScoperFind` follows directory links below the scope's dirs, so a link to
a folder outside them is searched too, on both fzf-lua and telescope. To
keep to the dirs themselves, set `vim.g.scoper_follow_links = false`; the
plain `:find` fallback always follows links. `:ScoperGrep` does not follow
them by default (ripgrep's default).

On the telescope
backend, `<M-p>` (insert and normal mode) shows the highlighted entry's
full path in the prompt title without closing the picker.
Parsed Telescope entries use the same captured scope matcher as clangd,
including brace alternatives and negated character classes. If Telescope
would expand a supplied directory into another path (for example `$NAME`),
Scoper refuses that search with a warning.

### LSP and build selection

| Command | What |
|---|---|
| `:ScoperDatabase [path]` | Select a project-wide build database independently of named scopes; no argument shows status. |
| `:ScoperDatabase!` | Clear the saved selection and return to configured resolution. |
| `:ScoperLspReload` | Explicitly refresh/restart in selected, filtered or legacy manual mode. |

With automatic selected/filtered integration, scope or selected-source changes
refresh the effective input. An unchanged output/argv leaves warm clangd clients
running. Explicit reload requests a restart. Automatic reloads stay quiet when
this project's clangd is not running.

## Help inside panels and selectors

`:ScoperShow` lists the project root, scope, persistence and database status.
The panel shows the current file decision and matching rules before long lists.
Press `s` to switch scopes, `a` to add paths, `d` to remove includes, `e` to
exclude, `t` to toggle filtering, `f` to find files or `g` to grep. Press
`b` to choose a discovered build, enter a custom path, or restore automatic
selection. Press `i` for the current file’s recorded commands. The choices expire if the project or scope changes. Press `r` to
refresh this snapshot, `q` or Esc to close it. See `:help scoper`.

A running worker shows elapsed milliseconds. Press `x` while it runs to
cancel preparation and its queued refresh. Running clients stay attached.
Later edits can schedule a new preparation. After regenerating a complete
database, retry with `:ScoperLspReload`. A stale result
means the source or the cached object changed. During an incomplete write,
automatic refresh keeps attached clients running and reports the error.
A manual reload can still fall back to unfiltered discovery.

For multiple build trees, use an explicit priority list, for example
`compilation_database = { candidates = { "out/debug", "out/release" } }`.
A saved selection wins over that list. Use `:ScoperDatabase!` to clear it.
On Windows, use forward slashes in globs.

In selected and filtered modes, a bare `clangd` (including one with extra
arguments) uses the server's `cmd_env.PATH` or the editor's current PATH at
each launch. Only absolute entries are searched, in order. Scoper skips
workspace executables and links into the workspace. An explicit trusted
absolute command takes precedence.

On Windows, a loaded Mason installation can provide `clangd.cmd` in its
configured bin directory. At that PATH entry Scoper checks for a native
`clangd.exe` first, then reads Mason's current installation receipt to
locate the native program inside the package. It never reads or executes
the batch file, loads Mason or edits PATH. Missing or invalid packages
leave later entries eligible. After installing or upgrading clangd, even
from another editor, run `:ScoperLspReload` to restart a managed client.
For **no trusted clangd on PATH**, check `:Mason`, the server's PATH
override and `:echo $PATH`. Repair a broken installation through Mason
or put a trusted LLVM bin directory on PATH.

Bare compiler names in a database do not grant query-driver permission.

If importing scope defaults is refused, preserve the local edits first.
A failed save keeps an in-memory overlay, even across project switches.
Review disk state before running `:ScoperReload!`, which discards local edits.

Telescope searches and multi-selection dialogs provide F1 and Normal-mode `g?`
for the native key reference. Multi-selection shows Tab/Enter hints and names
the confirm/mark actions. fzf-lua retains its native F1 reference and a named
confirmation action. The plain selector fallback still uses its `(done)` row;
it does not require a fuzzy finder or acquire a new help popup.

## How it decides what's "in scope"

A path is in scope when it lies under an included directory, is an included
file, or matches an include glob, and no exclude matches it. All picker adapters
and the compilation-database filter use a captured shared matcher.

Excludes use gitignore-style component and glob semantics:

- Without `/`, `build`, `*.o` or `node_modules` matches a component at any
  depth and its descendants; `build` does not hide `builder`.
- With `/`, `src/gen` or `**/gen/**` matches relative to the loaded project,
  including parent-directory matches. A leading `/` anchors at that root.
- A trailing `/` is accepted; an absolute drive/path pattern matches absolute
  paths. For includes outside the project, relative excludes use the include's
  directory or a glob's deepest literal ancestor. If outside includes overlap, an exclusion
  relative to any include that admits the file takes precedence.

Folders above the project are not matched by a relative exclude. With a project
at `D:/build/proj`, `**/build/**` excludes `build` folders inside that project.

File includes and glob-only scopes work with find and grep. Search roots are
existing literal files/directories or a glob's deepest literal ancestor; the
exact matcher filters results within those roots. A restricted query with no
usable root is refused instead of silently searching the whole project.

Special cases:

- Disabled scoping means everything is in scope.
- An empty include list includes everything, then applies exclusions. Exclusions
  always take precedence. Find/grep still search from the loaded project root.
- Path comparison normalizes separators/device prefixes and is case-insensitive
  on Windows. Native short-name aliases are expanded for comparison. Directory
  symlinks retain their logical spelling; following them is a backend policy.
- Paths with spaces are supported. Picker paths remain literal; a backend that
  would expand a literal path into another location is refused.

Use `require("scoper").explain(path)` for the [decision and rule names](interface.md#explain-a-path).
This includes unsaved editor changes. The CLI normally uses saved state.
For a single path use `require("scoper").is_in_scope(path)`. To classify many
paths, capture `local matches = require("scoper").matcher()` once and call
`matches(path)` for each row. Capture a new matcher after a
[`ScoperChanged` event](#events).

### Displaying scope membership in Neo-tree

Explorer integrations can use Scoper’s Lua API to mark files and decide
which directories to keep visible. The explorer owns its commands and keymaps.

`require("scoper").excluded_directory_matcher(root)` returns a captured predicate
that proves a directory subtree outside the effective scope, either through
exclusions or lack of overlap with every include region. Literal includes retain
their ancestors and descendants. Glob includes conservatively retain the subtree
below their complete literal ancestor; `**/*.cpp` cannot rule out any directory.
Empty includes admit everything, and exclusions always win. Disabled Scoper,
paths outside the root and uncertain cases return false. The predicate performs
no directory traversal and caches at most 4,096 path results per snapshot.

## Multiple scopes per project

The state file is keyed by the loaded project root. Cooperating editors refresh
saved changes before a mutation and refuse conflicting publications, preserving
unsaved local changes. Its named scopes and selected build are separate:

```
{
  schema_version = 1,
  active  = "frontend",
  enabled = true,
  database_path = "/external/build/compile_commands.json",
  scopes  = {
    frontend = { include = {...}, exclude = {...} },
    backend  = { include = {...}, exclude = {...} },
    tests    = { include = {...}, exclude = {...} },
  }
}
```

Only one scope is active at a time. Try the following in a fresh monorepo.
If filtering is already enabled, skip the toggle.

```vim
:cd ~/work/monorepo
:ScoperNew frontend
:ScoperAdd apps/web packages/ui
:ScoperExclude **/dist/**
:ScoperNew backend
:ScoperAdd services packages/shared
:ScoperExclude **/__pycache__/**
:ScoperToggle
:ScoperUse frontend
:ScoperUse backend
```

`:ScoperFind`, `:ScoperGrep`, and the clangd
`--compile-commands-dir` filtering all key off the active scope, so a
single `:ScoperUse` switches search membership and, in filtered mode, the clangd
filter. It keeps the selected build unchanged.

State behavior:

- **The active scope is persisted, not session-local.** Quit and reopen
  the project later — you come back into whichever scope was last
  active. If you want a different default each session you'd have to
  `:ScoperUse <name>` on enter; usually the sticky default is what you
  want.
- **The default project is the global cwd.** Scoper follows `:cd`;
  `project.root` can instead provide a fixed path or resolver. A window/tab
  directory (`:lcd`, `:tcd`, `'autochdir'`) does not switch projects. Relative
  includes and saved state stay attached to the loaded project.
  Neovim can promote the current local directory to the global one without
  firing `DirChanged`. Scoper checks the global directory on entry to editor
  operations and at `SafeState`. An unchanged directory skips root resolution
  and project file reads. A captured matcher keeps its original definition.
- **Explicit reload resolves the root again.** Use `:ScoperReload` if a custom
  resolver's input changes outside Neovim. Switching roots loads the new
  project's settings and saved state in one step. At the same root, use
  `:ScoperConfigReload` for settings. A resolver can return a Git worktree
  root or a logical symlink path. Distinct normalized keys keep separate
  state even if both paths lead to the same physical directory.
- **Unsaved edits stay in this editor.** Return to a project to recover its
  edits after switching away. If reload itself switches projects and restores
  unsaved edits, even `:ScoperReload!` refuses to discard them on that call.
  Check `:ScoperShow` and save a copy before repeating the forced reload.
  Exiting Neovim loses anything still held only in memory.
- **One active project/scope per editor.** Two editors in the same
  project share a state file, not live memory. There is no state-file watcher:
  another editor's saved changes are read before a mutation or context capture,
  or by `:ScoperReload`, unless this editor has unsaved changes. Filtered
  databases are isolated by project, scope, source selection and loaded
  include/exclude lists, so divergent instances do not overwrite each other's
  clangd input. The state file itself is still shared.
- **Conflicting saves are refused.** Changes refresh the saved contents
  first, including equal-timestamp edits and deletions. Saves use an owned
  per-project directory lock and compare the contents read with the contents
  on disk before atomic publication. A stale save preserves the other editor's
  file and your local edits. `:ScoperReload` refuses to discard them; copy or
  reconcile them, then explicitly use `:ScoperReload!` to replace local state.
  If reload cannot read a replacement or back up corrupt data, it keeps your
  current edits, even with `!`. Ordinary I/O failures can be retried with `require("scoper.state").save()`.
  Switching projects retains unsaved state in this editor and restores it on
  return. Quitting still loses unsaved state. Dead-owner locks are
  recovered; live or unrecognized locks are retained with an error.
  External programs that ignore the lock are outside this serialization.
- **`default_excludes` seed new scopes only.** They apply to scopes
  created with `:ScoperNew` and to the `default` scope of a project
  that has no state file yet. Scopes that already exist on disk keep
  the excludes they have; edit them with `:ScoperExclude` /
  `:ScoperRemoveExclude` (or delete and recreate the scope) if you
  want them updated.

## Suggested keymaps

Scoper leaves global mappings to your configuration. Choose an unused prefix
and add the mappings you want after loading the plugin.

```lua
local s = "<leader>S"   -- pick your own prefix
vim.keymap.set("n", s .. "t", "<cmd>ScoperToggle<cr>", { desc = "Scope toggle" })
vim.keymap.set("n", s .. "a", "<cmd>ScoperAdd<cr>",    { desc = "Scope add dir" })
vim.keymap.set("n", s .. "x", "<cmd>ScoperExclude<cr>",{ desc = "Scope exclude" })
vim.keymap.set("n", s .. "s", "<cmd>ScoperShow<cr>",   { desc = "Scope show" })
vim.keymap.set("n", s .. "u", "<cmd>ScoperUse<cr>",    { desc = "Scope use" })
vim.keymap.set("n", s .. "n", "<cmd>ScoperNew<cr>",    { desc = "Scope new" })
vim.keymap.set("n", s .. "f", "<cmd>ScoperFind<cr>",   { desc = "Scope find" })
vim.keymap.set("n", s .. "g", "<cmd>ScoperGrep<cr>",   { desc = "Scope grep" })
vim.keymap.set("n", s .. "r", "<cmd>ScoperReplace<cr>",{ desc = "Scope replace (availability checked)" })
```

To show the active scope in lualine, add `require("scoper").lualine` to a
section such as `lualine_x`.

## Inspect compilation commands

Run `:ScoperCompileInfo` from a named source buffer, or press `i` in
`:ScoperShow`. To check another path or compare builds, try

```vim
:ScoperCompileInfo src/main.cpp
:ScoperCompileInfo src/file\ with\ spaces.cpp
:ScoperDatabase build/release
:ScoperCompileInfo include/engine.hpp
```

Paths are literal and relative to the project root. The source need not
exist on disk. The database selection command changes the saved build and
can trigger the usual managed refresh. Inspection itself only reads. It
works without a picker, a companion executable or a running language server.

Use `]c` and `[c` to cycle through commands in original order, `/` to
search the displayed entry, `n` and `N` to move between hits and `r` to read
again. Press `q` or Esc to return. Visually select text and yank as usual,
or press `yc` to copy just the selected invocation into the unnamed register.
This copies the JSON argument array when available, otherwise the command
string. **Treat the view, registers and CLI output as sensitive.** Build
flags can contain credentials or proprietary paths. Check your clipboard,
register history and session recording settings before copying or sharing.

### Reading the snapshot

* **Recorded command** shows the database fields. Two records for the same
  file can use different output directories, definitions or standards.
  Choose which one to read. Scoper does not know which clangd picked.
* **Scope** reports the decisive rule. A file such as `src/generated/a.cpp`
  can have a recorded command but be excluded by `**/generated/**`. With
  `selected` mode that exclusion affects search while the build stays whole.
  A current filtered object permits an exact membership deduction from the
  source record and the same predicate used by the filter.
* **Preparation** describes the available object. `pending` means no current
  object is available. `stale` means an older object remains. Neither starts
  a job or promises a refresh. Inspect `:ScoperShow` for preparation status.
  Native and disabled modes let you read a selected source without claiming
  clangd uses it. Manual mode describes what an explicit reload would use.
* **Interpretation hints** group recorded flags. Paths stay as written,
  relative to each entry's working directory. Known wrappers, POSIX quoting
  and Windows CRT quoting are best effort. Multiple standards or conflicting
  definitions remain visible. Ambiguous shell expressions can yield only
  raw text. Scoper never runs the command, expands variables or reads `@files`.
* **No exact entry** is common for headers. clangd may borrow a command
  from a source file or use fallback flags. Check the including source and
  clangd's own logs locally to establish its actual choice.

For a missing or ambiguous build, choose a path with `:ScoperDatabase`.
If the generator is still writing JSON, wait for it to finish and press `r`.
A scope change invalidates the view. While it is open, Scoper checks the
displayed database file identities once a second. Refresh to observe new
discovery candidates, a changed custom resolver or a newly prepared object.

### Lua inspection API

```lua
local scoper = require("scoper")
local cancel = scoper.compile_info(nil, function(info, err)
  if err then
    vim.notify(err.message, vim.log.levels.WARN)
    return
  end
  -- Keep command contents out of notifications.
  vim.notify(("Exact compilation entries: %d"):format(info.count))
end)
-- To abandon this request before delivery, call cancel().
```

Pass a project-relative or absolute string in place of `nil`. The callback
runs asynchronously on the editor thread with `(report, nil)` or
`(nil, {code, message})`. See the [shared result fields](interface.md#inspect-a-compilation-command).
The editor adds `manual` for legacy manual integration. `worker_failed`
covers a failed start, broken pipe or two-minute timeout. Changed project,
scope, build or database generations yield `stale`. Calling `cancel()`
repeatedly is safe and suppresses only that listener. Disposal invalidates
outstanding work. Exit abandons callbacks. A Lua caller owns the result
and should cancel when its own UI disappears.

For a compact build selector use `scoper.build_status().label`. The returned
table contains `mode`, `manual`, `database` (last resolution or configured
choice) and `resolved` (the last successful path when known). The label
defaults to `auto`. It is a display hint and may be shared by multiple
builds. Render it as plain text. This accessor performs no discovery,
filesystem checks or user callbacks. Listen to [ScoperChanged](#events)
for accepted state changes. Keep `status_snapshot()` and `compile_info()`
out of redraw callbacks.

## clangd integration

Automatic clangd integration is off by default. To enable it in the lazy.nvim
spec, replace `opts = {},` with
`opts = { lsp = { mode = "filtered", startup = "fallback" } },`.
For a manual installation, use the equivalent setup call.

```lua
require("scoper").setup({
  lsp = {
    mode = "filtered",
    startup = "fallback",
  },
})
```

Configure your clangd server first, then load Scoper before calling
`vim.lsp.enable("clangd")`. Your LSP configuration still provides the server
and filetypes. Scoper chooses the database and manages refreshes.

| `lsp.mode` | Behavior |
| --- | --- |
| `"disabled"` | Release owned configuration; no automatic or manual reload. |
| `"native"` | Keep clangd's existing configuration and native database discovery. |
| `"selected"` | Use the complete selected database, independently of search scope. |
| `"filtered"` | Use an immutable scoped copy while scoping is active; otherwise use the selected complete database. |

If mode is absent, legacy `lsp.clangd=true` maps to automatic filtered integration;
`false` disables automatic integration while preserving explicit manual reloads.
An explicit disabled mode is stricter than that legacy boolean.

### Check which clangd belongs to a project

Scoper compares existing project and clangd directories on disk. Windows
short names, expanded names, junctions and directory symlinks can all lead
to the same client. A server marker can sit above or below the working
directory within a checkout. A client rooted above the project needs an
attached project buffer for reload. A nested `.git` directory or worktree file
separates projects. Including a generated file elsewhere does not grant
control of its server.

If a build appears in `:ScoperShow` but the file still uses other flags,
check the attached client's root with `:checkhealth vim.lsp`. Confirm both
directories exist and point to the intended checkout. A new file can use
an existing parent directory. For a rootless client, configure a root
marker or use `lsp.startup = "prepare"` so Scoper can check the buffer
before assigning a root. After changing a link target, reopen the project
and check the build before running `:ScoperLspReload`.

### Select a build

If your project has several builds, run `:ScoperDatabase build/debug` or give
the full path to a database file. `:ScoperDatabase!` clears the saved choice.
Scoper never runs a build generator or merges multiple builds.

1. The saved project selection takes precedence over configured discovery.
2. Without a saved choice, Scoper uses `compilation_database.resolver` when
   supplied, otherwise `compilation_database.path`. A resolver receives the
   project snapshot. Return a path, `nil` to try candidates or `false` to stop.
3. An explicit `compilation_database.candidates` list selects the first existing
   file in order. Default discovery checks the root, `build/`, `out/` and
   top-level `cmake-build-*` directories for `compile_commands.json`.
   Explicit managed modes report ambiguity if several distinct files match.

Automatic discovery stops after 4,096 root entries or 256 candidates (including
the three fixed locations), returning a limit reason instead of selecting from
an incomplete list. Set an explicit path to bypass the scan. Configured candidate
lists also have a maximum of 256 entries.

Managed modes inherit the server arguments and environment. Set `lsp.cmd` to
supply argv explicitly, which is required when the configured command is a
function. Scoper appends `lsp.clangd_args` and `lsp.extra_args` and manages
the compilation-directory flag. The default `lsp.clangd_args` list contains
`--background-index`, `--clang-tidy`, `--completion-style=detailed` and
`--header-insertion=iwyu`. Set `clangd_args = {}` to omit all four flags.
Only add trusted compiler paths or globs to `lsp.query_drivers`, since
clangd may run matching drivers.

### Startup and refresh

| `lsp.startup` | On a cold cache |
|---|---|
| `"fallback"` (default) | Start with an intact previous result or the complete selected database, then refresh in the background. If the worker fails to start, a reload can warn once and filter in the editor. |
| `"prepare"` | Wait for preparation before attaching through `vim.lsp.enable()`. Failure or timeout leaves the buffer unattached and reports the reason. The default `lsp.prepare_timeout_ms` is 5000. |

See [worker selection](#standalone-companion-and-shared-state) for the CLI
and headless Neovim options. With `"prepare"`, a large cold database can
exceed the five-second default. Check the worker time in `:ScoperShow`,
set `lsp.prepare_timeout_ms` above the measured cold time and retry with
`:ScoperLspReload`. A cached result needs no worker. [Benchmark method](cdb-performance.md)

By default, Scoper watches the directory containing the selected database
so it can detect a build tool replacing the file. It also checks the file
when Neovim regains focus. If the effective database and launch arguments
are unchanged, an automatic refresh leaves running clients alone.

### Recover a stalled clangd

Run `:ScoperShow` and press `r` to refresh. The restart section gives the
client ID, the last protocol milestone and whether Neovim still lists the
client. For a detailed snapshot use
`:lua vim.print(require('scoper.lsp').status().restart)`. These numbers are
Neovim client IDs. Never use them as process IDs.

| State | What to do |
| --- | --- |
| `stopping` or `exiting` | Wait for exit and deregistration. You can continue editing. |
| `stalled` | Save your edits. Check `:checkhealth vim.lsp` and `:messages`. Avoid launching a second server. |
| `refreshing` or `waiting_for_database` | Finish regenerating the selected database. A later refresh or `:ScoperLspReload` can resume. |
| `attaching` or `attached` | Check the replacement ID. Only initialized clients on surviving buffers count as attached. |
| `unattached`, `exited` or `failed` | Check server startup and the build selection, then retry with `:ScoperLspReload`. |
| `idle` | No eligible target needed attachment. Check that clangd is enabled with `vim.lsp.enable()`. |

Scoper calls Neovim's `Client:stop()` once for a running client. A client
already stopping is observed without a second call. The defaults are
`lsp.shutdown_timeout_ms=5000` for Neovim's graceful stop and
`lsp.exit_timeout_ms=15000` for additional exit observation. Neovim can
terminate the transport at the first deadline. This can interrupt index
writes. Both options accept integer milliseconds from 1 to 600000 under
`lsp` in setup or `settings.lsp` in `.scoper.json`.

For Scoper's stdio launches, `acknowledged` records the shutdown reply and
`exit_sent` records a successful notification write. A closing RPC transport
and clangd's [successful exit log](clangd-shutdown.md) can precede process
termination. Scoper checks the direct child's exit callback (`exited`, `code`
and `signal`) and waits for Neovim to remove the client (`registered=false`).
For clients started outside the adapter, protocol and process observations
are unavailable. Scoper uses Neovim's exit-driven removal for those clients.
Prefer a direct executable on Windows. A wrapper's exit cannot establish
that every descendant has exited.

When the wait expires the poll stops. A later managed exit can trigger one
bounded check of deregistration and a refresh for the same project. If
service has not returned after exit, run `:ScoperLspReload`. A server that
never exits requires investigation outside the plugin. Preserve work and
check the exact editor, executable and project before closing the affected
session. Avoid repeated force stops, killing by name or removing index files.

Reloads during shutdown share the same stop. A changed scope or database
is prepared again before attachment. If a delayed exit occurs during that
refresh, the refresh retains the original targets. A project switch drops them.
If an absolute clangd executable is unavailable, Scoper warns and skips
stopping the running client. Correct the path and run `:ScoperLspReload`.
Only loaded, unchanged C-family buffers without a clangd client are eligible.
Scoper checks attachment for up to `exit_timeout_ms` after requesting it.
A failed initialization or a later crash requires an explicit retry.

If your editor intentionally blocks LSP for some files, set
`lsp.reattach_filter` in Lua `setup()` to a fast, side-effect-free function.
For example, `reattach_filter = function(buf) return not vim.b[buf].big_file end`
excludes files marked by a host's large-file policy. Scoper skips those
buffers during reload and checks the filter again while waiting for attachment.
Returning false prevents a spurious missing-client warning. Your editor still
controls initial attachment. This callback is optional and cannot be set in
`.scoper.json`.

Outputs are immutable content-addressed cache objects. Source changes during
preparation are retried once, then reported. Metadata checks establish freshness,
not protection against deliberate metadata-preserving tampering. Close editors
using the cache before deleting it; automatic cross-editor cache deletion is not
performed.

### Inspect the last preparation

Use `:ScoperShow` for a summary. For details, run this in Neovim.

```vim
:lua vim.print(require("scoper").status_snapshot().lsp)
```

The `lsp` field is present once the adapter has loaded. Inspect
`selection.path` and `selection.reason` for the selected build, `freshness` for
the current preparation and `startup.state` for the attachment gate.
`worker.outcome` and `worker.ms` describe the last background attempt. A
cache hit can update the result without launching a worker, so those fields
can describe an earlier run. Before the first attempt, `worker` is absent.

If discovery is ambiguous, select a build explicitly. If preparation fails,
check `info` and the source database. Each record needs a string `file`,
a string `directory` and either a string `command` or a list of string
`arguments`. Scoper validates records even outside the active scope and keeps
previous output intact on error. After fixing the input, run `:ScoperLspReload`.

### clang-tidy checks

Because the baseline flags include `--clang-tidy`, clangd runs
clang-tidy live and reads a project-root **`.clang-tidy`** (YAML,
discovered by walking up from the edited file — not in your Neovim
config). Use it to choose the modern-C++ / bug-catching check families
and tune naming or member-init style; clangd surfaces the results as
diagnostics and code-action fix-its. A note on the interactive case:
clangd ignores `.clang-tidy`'s `WarningsAsErrors` for editor
diagnostics (that key only affects the standalone `clang-tidy` CLI /
CI), and unknown/removed check-option keys are silently dropped, so
keep options current with your clangd version. Remove `--clang-tidy`
from `clangd_args` and any inherited/custom argv to disable tidy in-editor.

### Header files and the C++ standard

Compilation databases usually list source translation units, rather than
headers. clangd borrows a known including file's command or infers a command
from a similar source filename. Filtering may remove those donors. A scope
containing only `include/` can keep zero translation units even though its
headers are searchable. The fallback command can then lack include paths,
defines or the intended C++ standard. The resulting diagnostics do not mean
Scoper should invent compiler flags or infer which source file you meant.

Prefer including the relevant source units or use `mode="selected"` to retain
the complete build database while keeping searches restricted. If a fallback
standard is appropriate for the whole project, set it explicitly in a
project-level **`.clangd`**, discovered from the edited file. This example uses
C++20; replace it with the project's actual standard:

```yaml
If:
  PathMatch: .*\.(cc|cpp|cxx|h|hh|hpp|hxx)
CompileFlags:
  Add: [-std=c++20]   # set to your project's standard
```

`Add` affects all matching commands, including full-database entries, so choose
this policy deliberately if builds use different standards. The `If` block
keeps a C++ standard off C sources; drop `h` if `.h` headers are C. Use
`:ScoperLspReload` to request a restart after changing project policy if needed.
Do not remove cache objects while active editors may still read them.

### Manual compatibility API

Existing callers can still build a command explicitly:

```lua
local cmd, info = require("scoper").clangd_cmd({ "--log=error" })
vim.lsp.config("clangd", { cmd = cmd })
```

`clangd_cmd(extra_args)` returns argv, a readable explanation and change status.
Extra args are remembered until another explicit list replaces them. This
legacy API can synchronously prepare a missing filtered database because it must
return ready argv. Prefer managed setup/startup for responsive cold preparation;
`startup="prepare"` gates `vim.lsp.enable()` rather than arbitrary manual client
starts. The safe header handling and trusted compiler paths remain the caller's
responsibility.

## Cross-platform notes

- Windows backslashes, drive-letter casing, and the `\\?\` / `\\.\`
  device prefixes (also `\\?\UNC\server\share`) are all normalized
  internally.
- UNC paths (`\\server\share\foo`) are kept as-is after normalization
  (become `//server/share/foo` internally).
- On Windows a root-relative path (`\src`) means that folder on the
  drive (or share) of the project, and a drive-relative one (`D:src`)
  is resolved against the project on the same drive, or against that
  drive's current directory.
- On Windows, available 8.3 names expand for state and comparison. With
  short names disabled, use the existing long spelling. Scope keys fold
  ASCII case on Windows, so case-sensitive Windows directories that differ
  only by case need separate stores. Unix scope keys preserve case.
- Directory symlinks and junctions retain their logical scope and saved
  state. Use the spelling recorded in your build for includes. For POSIX
  project roots and database selections, `link/..` visits the target's parent.
- Tilde (`~/foo`) is expanded relative to the user's home.
- Relative include paths are stored relative to the project directory.
  The state filename hashes the normalized absolute project path. Moving a
  checkout changes that lookup key, so its old saved state is not discovered
  automatically at the new location.

## Data location

| Data | Default Neovim location |
|---|---|
| Per-project state | `stdpath("data")/scoper/<hash>.json` |
| Rebuildable row indexes | `stdpath("cache")/scoper/<hash>/.rows-<source-hash>` |
| Prepared databases | `stdpath("cache")/scoper/<hash>/<scope>/<scope-hash>/objects/<digest>/compile_commands.json` |

Use absolute paths for XDG base directories. Scoper ignores empty and
relative XDG values so that a change of directory cannot redirect personal
configuration, saved state or the cache. If you previously used a relative
data directory, set `XDG_DATA_HOME` to its absolute path before opening
the project. No files are moved.

An explicit `SCOPER_STATE_DIR` or a [state migration](interface.md#state-migration)
can change the state location. Scope names that cannot serve as portable
directory names use a hashed component in the cache.

`<hash>` is the first 16 hex digits of the sha256 of the project path
(expanded short names and lower case on Windows). If only the old short-name
store exists, open that spelling once and save a scope edit to populate the
expanded store. An existing expanded store wins. Back up and review separate
files before reconciling them. If the old short-name store has an active
migration, reconcile the migrated copy first. Scoper blocks imports from
the pre-migration file and never merges divergent stores automatically.

State must be a JSON object; arrays and other root
types are invalid even if their JSON syntax is valid. A corrupt state file is kept
next to it as `<hash>.json.corrupt-<time>` before Scoper starts over.
If the backup fails, saves remain blocked so the original data is preserved.
`<scope-hash>` is a 32-hex prefix of a fingerprint including layout version,
project identity, selected source, mode and include/exclude lists. Old objects
are retained while another editor may still read them; remove old cache layouts
only after closing relevant editors.

State files carry schema version 1. Unversioned files migrate on save; newer
unsupported schemas block saves instead of being overwritten.

Back up the state directory before changing storage locations. It contains
saved scopes and build selections, and may contain migration markers.
Cache objects are rebuildable. Close editors using the cache before removing
old objects.

## Events

Scoper fires `User ScoperChanged` on accepted state/project changes, even when
a change applies only to the session because saving failed. Its `args.data`
contains `root`, `scope`, monotonic `revision`, `database`, `reason`, `changed`
fields and structured `persistence`. Use it to react in your own config:

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "ScoperChanged",
  callback = function(args)
    -- args.data.persistence.persisted reports publication success.
    require("lualine").refresh()
  end,
})
```

`require("scoper").snapshot()` returns a copy of the project root, active
scope and definition, enabled flag, database selection, revision, last result
and unsaved flag. `status_snapshot()` also includes [LSP status](#inspect-the-last-preparation)
when available. Use the plugin’s commands or Lua functions to change state.
For delayed work, check the root and revision before applying a result.
See [conflict recovery](#multiple-scopes-per-project) if a save fails.

A directory change uses the same session initialization and
`ScoperChanged` payload as an ordinary project switch. Database consumers
can continue using the snapshot's root, revision and selection. No event
is sent for a different directory resolving to the same root. Inside a
transition, callbacks can read the current snapshot. A nested reload returns
a busy result. Scoper checks for a further directory change after callbacks.

`require("scoper").dispose()` removes directory hooks and disposes the
active integration. The session and unsaved edits survive another `setup()`.
To measure the added cost of unchanged status reads and idle observations,
run `nvim --headless -i NONE -u NONE -l validation/lifecycle.lua /path/to/baseline`
from the checkout. It alternates fresh editors and asserts one resolver call
per setup across both measurement loops. In the [Linux sample](../validation/linux-lifecycle.json)
the median paired overhead was 0.87 µs per status snapshot and 1.84 µs per
idle event. Each of the 11 pairs timed 10,000 calls per operation. With
nearest-rank p95, the 95th percentile is the largest of those 11 means.

## Limitations

- Symlinks are matched logically (not resolved). If you want resolved
  matching, normalize through `vim.uv.fs_realpath` before adding.
- Native Windows 8.3 aliases are expanded for comparisons, so a short cwd
  and long buffer filename still identify the same scope. Stored project
  identity and scope names retain their existing form.
- Matching folds case on Windows, including directories explicitly configured
  as case-sensitive. Such directories are not modeled as distinct path identities.
- `:ScoperReplace` refuses an active restricted scope because grug-far
  cannot preserve its working directory through deferred operations and
  window changes. Unrestricted replacement requires grug-far.nvim.
  `:ScoperFind` / `:ScoperGrep` use a plain-vim fallback if no picker
  plugin is installed.
- On the fzf-lua backend, `:ScoperFind` uses ripgrep over every search root,
  falling back to fzf-lua's fd options without ripgrep. Individual-file roots
  without ripgrep use native lookup instead, because fd expects directories.
  Live grep requires the backend's grep tool (normally ripgrep). Telescope uses
  `search_dirs` plus exact entry filtering. A compatible backend version and its
  external search tools are still required; no version-independent guarantee is
  made for third-party picker APIs.
- LSP integration is implemented only for clangd. Other servers would need
  their own source-selection, configuration and restart adapter.

## Testing

Run tests from the root of a `scoper-lua` checkout with Git and Neovim
on PATH. The runner loads the checkout and a pinned copy of
[Plenary](https://github.com/abhi-k9/plenary.nvim). It isolates the editor
configuration, clears inherited `SCOPER_STATE_DIR` and uses a temporary data
directory for each run. Each spec file runs in a separate process. The first run
needs network access to fetch Plenary. Further runs check the cached clone’s detached
revision before loading it. If the cache is incomplete or at another revision,
stop all test runs and use `make clean` before retrying.

```sh
nvim --headless --noplugin -u NONE -l tests/run.lua tests/mason_clangd_spec.lua
nvim --headless --noplugin -u NONE -l tests/run.lua tests/lsp_spec.lua
nvim --headless --noplugin -u NONE -l tests/run.lua
```

The first two commands each run one spec. The third runs the whole suite. A failed
test or invalid path gives a nonzero exit status.

For static checks, put `luacheck` and `stylua` on PATH. With LuaRocks and
Cargo available, install them with `luarocks install luacheck` and
`cargo install stylua`.

| Make target | Effect |
|---|---|
| `make test` | Run the full editor suite. |
| `make lint` | Run Luacheck on the plugin, CLI, tests and validation drivers. |
| `make fmt-check` | Check formatting with StyLua. |
| `make check` | Run both static checks. |
| `make format` | Reformat the Lua files in place. |
| `make clean` | Remove the downloaded test dependencies. The next test run fetches Plenary again. |

Use the [build instructions](../README.md#build-and-test) to exercise the
CLI worker and the [validation guide](validation.md#current-checks) to
choose a regression test.

For end-to-end checks, see the [live clangd fixture](validation.md#live-clangd-check)
and [Telescope, fzf-lua and native picker replay](../validation/pickers.md).
The [worker tests](validation.md#worker-synchronization) use separate editor processes.

## Standalone companion and shared state

Neovim selects a worker for background database jobs in this order.

1. Set `executable = false` in `setup()` to force the headless Neovim worker.
   A string value selects an absolute path to the CLI.
2. With no Lua option, `SCOPER_EXECUTABLE` can supply the absolute path.
3. With neither setting, Scoper looks for the bundled `bin/scoper`
   (`bin/scoper.exe` on Windows), then for `scoper` on PATH.

The selected executable must report protocol 1 and the `cdb.worker.v2`
capability in `scoper version --json`. This ensures that both command forms
are validated before reusing records. A new CLI still accepts v1 jobs.
Neovim probes again after an executable update. If the binary is missing,
incompatible or replaced during the probe, Neovim uses its headless worker.
A timed-out or signalled probe also falls back, even if it printed a valid
reply. The next request can probe again.
Picker row matching always runs inside the editor.

Run [`scoper doctor --json`](interface.md#diagnose-state-problems) to inspect the state paths and any migration markers.
The CLI and plugin normally share project state. If they disagree, compare
`scoper status --json` with `:lua vim.print(require("scoper").snapshot())`.
Check the project root, active scope and enabled flag. Set the same absolute
`SCOPER_STATE_DIR` in both environments for a custom store. Use the
[state migration procedure](interface.md#state-migration) to move an
existing project. Changing the variable alone selects a different directory.
