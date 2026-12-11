# scoper.nvim

Scope searches to selected directories, files or globs. Optionally select a
compilation database for clangd, with or without filtering it. Built for
monorepos and large C/C++ codebases.

## Idea

You're working in `repo/services/api/` for the next three days. You don't
want `<leader>fg` to grep through `repo/legacy/`, `repo/vendor/`, and
`repo/third-party/`. With Scoper:

```vim
:ScoperNew api
:ScoperAdd services/api/ shared/proto/
:ScoperExclude **/node_modules/**
:ScoperToggle
:ScoperGrep TODO
```

Now `:ScoperGrep` and `:ScoperFind` return in-scope paths. Your
existing `<leader>ff` / `<leader>fg` are untouched — Scoper deliberately
provides separate commands.

For clangd users, `filtered` mode writes an immutable scoped database to the
cache and refreshes this project's clients. `selected` mode uses the complete
chosen build; `native` leaves clangd's own discovery under your control. Search
scopes and build selection remain independent.

## Install (lazy.nvim)

Scoper supports Neovim 0.12.x and 0.13.x. The minimum version is 0.12.0.

Local plugin:

```lua
{
  dir = "~/projects/scoper.nvim",
  config = function()
    require("scoper").setup({
      lsp = {
        mode = "filtered",            -- opt in to managed filtered integration
        -- Base flags scoper launches clangd with (it prepends its own
        -- --compile-commands-dir on top when applicable). Optional —
        -- shown here with the defaults. Pass your own list to REPLACE
        -- this list wholesale; lists are not merged element-by-element.
        -- Existing server argv is inherited unless lsp.cmd is supplied.
        clangd_args = {
          "--background-index",
          "--clang-tidy",
          "--completion-style=detailed",
          "--header-insertion=iwyu",
        },
      },
      default_excludes = {            -- every new scope starts with these
        "**/node_modules/**",
        "**/.git/**",
        "**/target/**",
      },
    })
  end,
}
```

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

| Command | What |
|---|---|
| `:ScoperAdd [path...]` | Add directories, files or globs (`~` and `$VARS` expand). Missing paths remain selected with a warning. Path-prefix completion stops at glob syntax to avoid recursive scans while typing. No args → interactive directory-input loop. |
| `:ScoperRemove [path...]` | Remove include paths/globs. No args → multi-select picker of current includes. |
| `:ScoperExclude [glob]` | Add a deny pattern (e.g. `**/dist/**`); the whole argument is one glob. A glob `vim.glob` can't parse is refused with a warning. No args → prompt. |
| `:ScoperRemoveExclude [glob]` | Remove a deny pattern. No args → multi-select picker of current excludes. |
| `:ScoperClear` | Empty includes of active scope (excludes kept). |
| `:ScoperShow` | Panel: scope, project/revision, persistence and selected/effective database status. |

### Project configuration

Optional [`.scoper.json`](https://github.com/abhi-k9/nvim-config/blob/27f1f799663f8cb9e1a74ae49369ef0b54b5a9a5/docs/scoper/scoper-project-config.md) files provide settings
and initial named scopes per configured root. Existing saved state is retained.

| Command | What |
|---|---|
| `:ScoperConfigExport[!]` | Export current settings/scopes as readable JSON; `!` replaces an existing file. |
| `:ScoperConfigReload[!]` | Reload project settings; `!` also applies configured scope definitions. |

### Scope management

| Command | What |
|---|---|
| `:ScoperNew [name]` | Create a new scope and switch to it. Names may contain letters, digits, `.`, `-`, `_` only — they become directory components in the clangd cache, so `/`, `\`, `:`, `*` etc. are rejected with an error. |
| `:ScoperUse [name]` | Switch active scope. No args → picker. |
| `:ScoperDelete [name...]` | Delete one or more scopes. No args → multi-select picker. |
| `:ScoperScopes` | List all scopes for this project. |
| `:ScoperReload[!]` | Reload saved state; `!` explicitly discards unsaved local edits. |

### Toggle / status

| Command | What |
|---|---|
| `:ScoperToggle` | Enable / disable scoping. When disabled, everything is in scope (see below). |
| `:ScoperStatus` | Echo `Scoper: ON · scope="foo" · N include · M exclude`. |

Fresh projects start with scoping disabled. `:ScoperToggle` inverts the saved
state rather than always enabling it; check `:ScoperStatus` when reopening an
existing project. The enabled state is persisted alongside the active scope.

### Search within scope

See the [glob cheatsheet](https://github.com/abhi-k9/nvim-config/blob/27f1f799663f8cb9e1a74ae49369ef0b54b5a9a5/docs/scoper/glob-cheatsheet.md) for common include/exclude patterns.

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

`:ScoperShow` has a `q` / Esc footer and named close mappings. It needs no
separate help plugin. When hosted by this config, Normal-mode F1 / `<leader>?`
also lists those local mappings.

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

The [state and scope guide](https://github.com/abhi-k9/nvim-config/blob/27f1f799663f8cb9e1a74ae49369ef0b54b5a9a5/docs/scoper/scoper-core-notes.md) documents the shared
query representation, project resolver, snapshots and compatibility boundaries.

### Displaying scope membership in Neo-tree

The host configuration also provides `:ScoperMarkersToggle` for optional Neo-tree
markers and `:ScoperFilterToggle` for an optional includes-minus-excludes view.
These host commands change presentation only and are not part of the standalone
Scoper plugin. Filtering retains navigation ancestors and uncertain directories;
see the host [explorer settings](https://github.com/abhi-k9/nvim-config/blob/27f1f799663f8cb9e1a74ae49369ef0b54b5a9a5/docs/configuration/search-session-configuration.md#optional-scoped-only-neo-tree-view).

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

So per project you can keep as many scopes as you want; one is active at
a time, and switching is cheap. The typical monorepo setup:

```vim
:cd ~/work/monorepo

:ScoperNew frontend
:ScoperAdd apps/web packages/ui
:ScoperExclude **/dist/**

:ScoperNew backend
:ScoperAdd services packages/shared
:ScoperExclude **/__pycache__/**

:ScoperUse frontend     " telescope/grep/clangd all filter to web/ui
" ... work for a while ...
:ScoperUse backend      " clangd auto-reloads (debounced) against the new scope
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

> If you're reading this inside the bundled Neovim config: `<leader>S`
> is free there today, but check `:checkhealth which-key` after adding
> a prefix — the host config owns `<leader>s` (grug-far search/replace)
> and single-key flash motions live on `s`/`S` in visual mode, so a
> slow-typed chord behaves best with a prefix registered as a
> which-key group.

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

Lualine component:

```lua
sections = {
  lualine_x = { require("scoper").lualine, "encoding", ... },
}
```

## clangd integration

The integration is optional in standalone Scoper. The bundled host retains its
existing automatic filtered behavior. Select an explicit mode in `setup()`:

| `lsp.mode` | Behavior |
| --- | --- |
| `"disabled"` | Release owned configuration; no automatic or manual reload. |
| `"native"` | Keep clangd's existing configuration and native database discovery. |
| `"selected"` | Use the complete selected database, independently of search scope. |
| `"filtered"` | Use an immutable scoped copy while scoping is active; otherwise use the selected complete database. |

If mode is absent, legacy `lsp.clangd=true` maps to automatic filtered integration;
`false` disables automatic integration while preserving explicit manual reloads.
An explicit disabled mode is stricter than that legacy boolean.

Standalone setup defaults to `lsp.clangd=false`, so it does not automatically
reconfigure clangd until integration is enabled. The host supplies its filtered
default explicitly; copying a standalone setup does not implicitly reproduce
every host policy.

Select arbitrary nested/external databases through `compilation_database.path`,
a main-editor resolver or ordered candidates, or persist a selection with
`:ScoperDatabase`. No build generator is run and Debug/Release databases are never
merged automatically. Explicit modes refuse ambiguous default discovery; choose
a path or an ordered candidate list to express priority.
Automatic discovery stops after 4,096 root entries or 256 candidates (including
the three fixed locations), returning a limit reason instead of selecting from
an incomplete list. Set an explicit path to bypass the scan. Configured candidate
lists also have a maximum of 256 entries.

Managed modes preserve inherited or explicit clangd argv and server environment.
Scoper only replaces the compilation-directory flag when selecting an input.
Native mode preserves the user's existing `.clangd`/upward discovery behavior.
`lsp.query_drivers` is a compiler execution whitelist; use trusted exact paths or
intentionally chosen globs. The host no longer infers broad permissions from a
compiler prefix or grants hard-coded MSYS paths.

Filtering and reloads normally prepare data in a background editor. If a worker
cannot run, compatibility reloads may filter in the main editor and report that
fallback once; strict `startup="prepare"` reports failure instead. The default
`lsp.startup="fallback"` uses a previous filtered object or the selected full
input on a cold miss, then refreshes asynchronously. For a filtered first
attachment, `startup="prepare"` provides a bounded asynchronous startup gate;
a failure or timeout leaves the buffer unattached with a reported reason.
Parent-directory watching notices source-database atomic replacement, with a
cheap `FocusGained` check as fallback. Source-only changes can therefore refresh
without editing the scope. Automatic semantic no-ops suppress restarts.

Other projects' clients remain untouched. Restarting retains graceful-shutdown,
exit-poll and duplicate-client guards; obsolete project/scope/build work cannot
restart a newly selected context. Setup disposes owned listeners/watchers and
restores command/root providers only while Scoper still owns them.

Restart recovery waits asynchronously for confirmed client exit before reattaching.
The defaults are `lsp.shutdown_timeout_ms=5000` (grace before requesting forced
termination) and `lsp.exit_timeout_ms=15000` (additional exit-recovery time).
These are maximum waits, not fixed delays: an exited client is replaced on the
next poll. Slow shutdowns can recover automatically within the combined budget
without a warning at the former 3.5-second deadline. A client still registered
at the final deadline is reported and left alone; after it exits, use
`:ScoperLspReload` to retry. Retries also wait for clients already stopping and
do not resend stop requests. A forced-stop request does not prove process exit.

Both options accept integer milliseconds from 1 to 600000 in setup options or
`.scoper.json` under `settings.lsp`; `:ScoperConfigExport` preserves explicit
values. In the host config, personal overrides go in `local.lua`, for example:

```lua
return {
  scoper = {
    lsp = { shutdown_timeout_ms = 8000, exit_timeout_ms = 20000 },
  },
}
```

Scope changes during recovery use the latest configuration; a project change or
cancelled automatic integration does not reattach the old project's buffers.
Timing uses elapsed monotonic time, so a busy event loop does not count queued
timer callbacks as separate elapsed intervals. Forced termination can discard
unfinished index work; increasing the graceful budget can help large projects.
On Windows, a shell launcher may complicate child-process termination; these
budgets do not provide process-tree killing. Prefer a directly configured clangd
executable if a launcher is confirmed to leave a child running.

Outputs are immutable content-addressed cache objects. Source changes during
preparation are retried once, then reported. Metadata checks establish freshness,
not protection against deliberate metadata-preserving tampering. Close editors
using the cache before deleting it; automatic cross-editor cache deletion is not
performed.

See the [integration guide](https://github.com/abhi-k9/nvim-config/blob/27f1f799663f8cb9e1a74ae49369ef0b54b5a9a5/docs/scoper/scoper-integration-notes.md) for full mode
and compatibility tables, source precedence/limits, query-driver trust,
startup/refresh policy, ownership and public status fields. This guide's
remaining sections describe clangd behavior that filtering cannot generalize
away.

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
- Tilde (`~/foo`) is expanded relative to the user's home.
- Relative include paths are stored relative to the project directory.
  The state filename hashes the normalized absolute project path. Moving a
  checkout changes that lookup key, so its old saved state is not discovered
  automatically at the new location.

## Data location

| Thing | Path |
|---|---|
| Per-project state | `stdpath("data")/scoper/<hash>.json` |
| Filtered compile_commands | `stdpath("cache")/scoper/<hash>/<scope>/<scope-hash>/objects/<digest>/` |

`<hash>` is the first 16 hex digits of the sha256 of the project path
(lower-cased on Windows). State must be a JSON object; arrays and other root
types are invalid even if their JSON syntax is valid. A corrupt state file is kept
next to it as `<hash>.json.corrupt-<time>` before Scoper starts over.
If the backup fails, saves remain blocked so the original data is preserved.
`<scope-hash>` is a 32-hex prefix of a fingerprint including layout version,
project identity, selected source, mode and include/exclude lists. Old objects
are retained while another editor may still read them; remove old cache layouts
only after closing relevant editors.

State files carry schema version 1. Unversioned files migrate on save; newer
unsupported schemas block saves instead of being overwritten.

Deleting the state directory resets saved scopes and the saved build selection.
Deleting the cache directory after closing its editors only removes rebuildable
filtered databases.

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

`require("scoper").snapshot()` and `status_snapshot()` return isolated copies.
Use supported mutators and capture revisions for delayed work; legacy mutable
accessors do not track direct writes. See the [state guide](https://github.com/abhi-k9/nvim-config/blob/27f1f799663f8cb9e1a74ae49369ef0b54b5a9a5/docs/scoper/scoper-core-notes.md)
for field/return contracts and explicit conflict recovery.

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

Unit tests live under `tests/` and use [plenary.nvim](https://github.com/abhi-k9/plenary.nvim)'s
busted-style runner, one Neovim process per spec file, run sequentially. The Windows-only
rules (case-insensitive paths, device prefixes, root- and
drive-relative paths) run on every OS by forcing the Windows branch.
This repository’s CI runs the suite on Ubuntu, macOS and Windows.

```bash
make test      # plenary specs (uses its own Plenary clone under stdpath('cache')/config-tests)
make lint      # luacheck lua/ plugin/ tests/
make format    # stylua in place (aligned blocks are fenced with
               #   -- stylua: ignore start / -- stylua: ignore end)
make fmt-check # stylua --check (no writes)
make check     # lint + fmt-check
make clean     # delete the cloned test dependencies
```

Or, without make, the raw command for running tests:

```bash
nvim --headless --noplugin -u NONE -l tests/run.lua
```

Static-analysis tools:

| Tool | Purpose | Install |
|---|---|---|
| luacheck | unused locals, accidental globals, typos | `luarocks install luacheck` |
| stylua   | code formatting | `cargo install stylua` (or download release) |

### What's covered

- `path_spec`: normalization (trailing slashes, drive casing, device
  prefixes, `.`/`..`), `is_absolute`, `absolute` (root- and
  drive-relative paths), `is_under` (including the `/foo` vs `/foobar`
  segment boundary), `relative`, `match_glob` and its cache, exclude
  matching (never above the search root) and glob validation.
- `state_spec`: includes and excludes (missing directories, invalid
  globs, `$VARS`), scopes and the fallback when the active one goes,
  `default_excludes`, `is_in_scope`, save/load including corrupt files
  and failed saves, two instances on one state file, and the project
  root under `:lcd` and `:cd`.
- `lsp_spec`: the compile_commands filter and its cache, legacy behavior,
  remembered extra args, the per-project cmd, and the
  restart (only this project's clients, the exit poll, the guard,
  queued reloads, automatic skips) against fake clients.
- `pickers_spec`: the scope context (scoping off means the whole cwd),
  the options passed to stub fzf-lua and telescope modules, shell quoting,
  refusal of restricted replacement, captured Telescope entry filtering,
  the rewriting of
  absolute excludes and of those of includes outside the cwd, and the
  plain-vim grep filter.
- `state_contract_spec` covers isolated snapshots, revisioned events, schema
  migration/refusal, unsaved recovery across projects and deterministic setup.
  `scope_query_spec` covers shared file/glob queries and exact predicates.
- `commands_spec` sources `plugin/scoper.lua` (the runner starts with
  `--noplugin`) and runs the commands and their completion;
  `init_spec` covers `setup()` and which directory changes it follows.

`state_concurrency_spec` starts two real editors at a save barrier and tests
dead-owner recovery. The host config's `tests/scoper_telescope_spec.lua` runs
the actual pinned Telescope and ripgrep. Standalone specs still use controlled
picker modules and LSP clients; a full native debugger/clangd matrix is not
covered by this suite.


## Standalone companion and shared state

For cold compilation database jobs, Neovim probes the configured executable, then uses the bundled binary or the first Scoper on PATH when no path was configured. Set `require("scoper").setup({ executable = "/absolute/path/to/scoper" })` or set `SCOPER_EXECUTABLE` to choose a binary. The Lua option takes precedence. An unavailable or incompatible companion uses the headless Neovim worker. Set `executable = false` to select that worker explicitly. Picker row matching runs inside the editor in both modes.

The CLI and plugin use Neovim's legacy project data location by default. Use the same absolute `SCOPER_STATE_DIR` for both when sharing a custom store. Follow the migration guide to move a project to the portable state directory and retain rollback information. [State migration](interface.md#state-migration)
