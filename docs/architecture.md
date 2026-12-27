# Shared Lua core and standalone CLI

Neovim loads the core directly.
The standalone `scoper` executable packages the same modules with Luvi.
Both can prepare compilation databases. Neovim owns the clangd client and
decides when to start, refresh or stop it.

[Neovim setup](neovim.md#install-lazynvim) · [CLI protocol](interface.md) · [Build and test](../README.md#build-and-test)

## Why this boundary

A picker may test thousands of paths for a single query. An explorer can ask
about paths that do not yet exist. Both need an immediate answer from a
captured matcher. Calling a program for every path adds process startup to
every row. Enumerating known files in advance would miss new paths.

Cold database preparation and complete terminal searches can each run as
one job. This keeps parsing off the editor thread during routine refreshes.
A warm database request can usually return from metadata checks alone.
See the [measurements](validation.md#cold-preparation-and-bulk-search) for
separate cold, warm and bulk search timings.

## Core and host contracts

| Task | Where to start |
|---|---|
| Load the plugin | [`plugin/scoper.lua`](../plugin/scoper.lua) registers commands. [`init.lua`](../lua/scoper/init.lua) implements the public API, applies configuration and initializes the project. |
| Run a CLI command | [`cli/main.lua`](../cli/main.lua) loads packaged modules. [`command.lua`](../cli/command.lua) dispatches commands. [`protocol.lua`](../cli/protocol.lua) handles byte paths, diagnostics and wire encoding for commands, project sessions and searches. [`project.lua`](../cli/project.lua) opens a session for the requested root. |
| Access host services | The editor supplies [`host.lua`](../lua/scoper/host.lua) and [`platform.lua`](../lua/scoper/platform.lua). The executable substitutes [`cli/host.lua`](../cli/host.lua) and [`cli/platform.lua`](../cli/platform.lua) under the same module names. |
| Change membership rules | [`scope.lua`](../lua/scoper/scope.lua) compiles a predicate for one definition and root. [`path.lua`](../lua/scoper/path.lua) resolves paths and handles platform comparisons. |
| Change search behavior | Editor [pickers](../lua/scoper/pickers.lua) and [CLI search](../cli/search.lua) apply the captured predicate to candidate paths. The CLI reads NUL-delimited paths and JSON grep events from ripgrep. It scans each chunk once and joins split records when their delimiter arrives. |

The executable contains only the `CLI`, `SHARED` and license inputs declared
in [the build script](../scripts/build.py). Register editor-only modules
and guides in [the package script](../scripts/package.py). The distribution
test compares both manifests to Git. An offline rebuild uses the same list
without needing a Git checkout. Start a fresh editor for plugin changes
and rebuild the executable after changing code it contains.

### Command inspection

[Inspection](../lua/scoper/inspection.lua) takes an already resolved source.
The [editor adapter](../lua/scoper/inspector.lua) uses the pipeline's selection
and context key. The CLI uses its read-only project session. Both consult
`preparation.plan` with `stale_ok` and discard any cold job. Neither publishes
output, rewrites state, calls clangd or changes the preparation queue.

1. The reader checks the source stamp. It visits a compatible, checksummed
   [row index](../lua/scoper/row_index.lua) or streams through the existing
   validator. A failed visit discards all partial ranges. `cdb.classifier`
   resolves each filename against its recorded directory and project.
2. It reads exact byte slices in source order, checks each target again and
   passes the matching records to [compiler.lua](../lua/scoper/compiler.lua).
   Only the brief interactive worker keeps a bounded map of paths to offsets.
   A different build or source generation replaces it. Scope changes can
   reuse offsets because the decision is computed separately on delivery.
   A one-shot CLI retains only this query's ranges.
3. The [client](../lua/scoper/inspection_client.lua) queues requests on one
   headless child, coalesces identical reads and validates each listener
   separately through the adapter. It uses the shared worker launcher and
   literal module loader. Preparation's one-shot file protocol would place
   command details on disk. Inspection instead sends one JSON line each way
   over private pipes. Only one query is in flight per child. Process identity
   rejects late exits and replies. The worker exits after ten idle seconds,
   on project teardown or on editor exit. The standalone companion remains
   optional and needs no new worker protocol.
4. Recheck the configured selection, scope revision and file generation
   before delivery. For an intact current object all exact matches share
   the same filter key. This lets Scoper derive membership without scanning
   the filtered copy. No statement is made about a running server's choice.
   The [view](../lua/scoper/inspection_view.lua) owns its cancellation
   handle, stamp timer and autocmd group. [Shared text formatting](../lua/scoper/inspection_text.lua)
   escapes control bytes for both hosts. Statusline consumers only see
   cached build metadata.

See [inspection measurements](cdb-performance.md#on-demand-inspection)
for limits, latency and the reason to retain offsets only on demand.

### A scope change

[`state.lua`](../lua/scoper/state.lua) creates the editor’s instance of
[`session.lua`](../lua/scoper/session.lua). A CLI invocation opens a separate
session. They share saved state through [`store.lua`](../lua/scoper/store.lua).

1. The session checks for another writer’s saved changes before a mutation.
   It keeps unsaved local edits if persistence failed.
2. The store acquires a per-project [lock](../lua/scoper/lock.lua), compares
   the original contents with the current file and publishes the change
   atomically. A conflicting edit leaves the other writer’s file intact.
3. Neovim emits [`ScoperChanged`](neovim.md#events) on accepted changes.
   Inspect `persistence.persisted` to tell whether the change reached disk.
   A failed CLI save returns an error because the process cannot retain edits.
4. Consumers capture a fresh matcher when the scope changes. A running
   query keeps its original predicate. A restricted query with no usable
   roots has zero candidates, so callers must avoid widening it to the root.

## Configuration and state

Settings apply in the following order. Later layers override earlier ones.
Dictionary settings merge and lists replace earlier lists.

1. Built-in defaults and the user `config.json` file’s `settings`.
2. Neovim’s `setup()` options, for editor sessions.
3. [`.scoper.json`](neovim.md#project-configuration) settings at the exact
   project root, unless the editor disabled project configuration.
4. User `config.json` overrides, followed in Neovim by
   `project_config.overrides`.

[`project_config.lua`](../lua/scoper/project_config.lua) validates portable
settings. Trusted executable paths, compiler permissions and Lua callbacks
stay local to the editor. A saved database selection overrides discovery.
The CLI’s `scoper config show --json` reports its settings and config paths.

## Choosing a path comparison

- `Path.normalize`, `key`, `is_under` and `key_under` are lexical. Pickers,
  globs and database filters keep the logical tree, including external sources
  and paths that do not exist yet. The Windows matcher and command inspector
  expand repeated short prefixes once per operation.
- `Path.selection` anchors configured roots and database locations. On POSIX
  it lets the OS traverse the prefix through the final `..` before cleaning
  the rest. A missing intermediate directory cannot redirect a selection.
- `Path.project_key` expands Windows short names for state, locks, cache
  directories and project comparisons. The session retains the opened key
  while the snapshot reports the user's root. A resolver can deliberately
  keep two logical symlink roots separate.
- The [clangd adapter](../lua/scoper/lsp.lua) checks real directories at
  launch, preparation and reload boundaries. A Git marker between roots
  separates checkouts. A transport retains its original directory so a
  retargeted link cannot transfer a running client. Avoid directory lookups
  in the shutdown polling loop, per-record classifiers and redraw callbacks.
- Executable discovery has its own trust checks. Keep the lexical workspace
  exclusion as well as the resolved one, including for Mason packages.

## Storage and migration

Both hosts initially use Neovim’s per-project data layout. Projects use
a hash of the normalized root, so opening a different directory can select
different state. Check `scoper status --json` for `result.root` and
`result.state_path`. `SCOPER_STATE_DIR` selects a custom store in both
hosts. The CLI also accepts `--state-dir` for one invocation.

[`state_json.lua`](../lua/scoper/state_json.lua) preserves the original
digits of large numeric IDs in unknown fields. Passing these through an
ordinary Lua number can change their value. [Migration](../lua/scoper/migration.lua)
uses the same codec to compare documents and detect divergent targets.

For a storage move, follow the [migration and rollback procedure](interface.md#state-migration).
A marker in the original directory points to the active store. Keep that
directory and continue using the original setting after migration.
An activated store validates the same bytes it hashes for conflict detection,
including on editor refresh. Writers lock the original store before the
target and recheck both markers before publishing. A second active marker
at the target blocks access through the original store.
A writer creates its owner record in a staging directory and checks creation
and close before publication. Lock cleanup refuses directory links
so stale-owner recovery cannot follow one to an unrelated marker.
Rebuildable caches have separate locations in the editor and CLI.

## Database publication

A selected build and an active scope are independent. Follow a request
through these steps to locate a selection, filtering or refresh problem.

1. **Select the source.** [`database.resolve`](../lua/scoper/database.lua)
   inspects paths without running a build. See [selection precedence](neovim.md#select-a-build).
2. **Plan the job.** [`preparation.plan`](../lua/scoper/preparation.lua)
   can reuse a complete `compile_commands.json` in place. A source with a
   different basename needs a full copy when unrestricted. A restricted
   filtered scope needs a filtered copy. A valid cache hit avoids parsing.
3. **Choose a worker.** In Neovim, [`pipeline.lua`](../lua/scoper/pipeline.lua)
   passes a captured job to the [companion or headless worker](neovim.md#standalone-companion-and-shared-state).
   An explicit CLI `database prepare` runs the job directly.
4. **Validate before filtering.** [`records.encode_file`](../lua/scoper/records.lua)
   reads one command at a time and accumulates retained JSON for publication.
   It checks standard fields directly and decodes more complex records.
   Both `command` and `arguments` must have the right type when supplied together.
   Invalid rows fail preparation even if their files would be excluded.
   [`cdb.classifier`](../lua/scoper/cdb.lua) resolves relative files against
   each command’s directory for matching. Output keeps original operands,
   number spellings, duplicate commands and source order. Up to 16 build
   directories have independent lexical caches per scan. An overflow slot
   handles further directories. The standard reader also caches up to 16
   decoded directory tokens of at most 4 KiB each, including escaped paths.
   The direct CLI similarly remembers validated native directory names
   for the current scan. An unknown directory always goes through validation.
5. **Publish the result.** [`cdb.run`](../lua/scoper/cdb.lua) checks the
   source generation and writes complete output under `objects/<digest>/`.
   The digest identifies immutable content. A short lock protects the
   metadata update. Other editors can keep using earlier objects.
   Both the full scan and row index append retained JSON to a LuaJIT
   buffer when available, with a table fallback. Hashing still needs one
   complete encoded string. For a large single-line object, libuv writes
   that string and the terminating newline together. Readback compares
   chunks of at most 256 KiB and checks the final newline between two
   file identity checks. A competing publisher must pass the same check.
6. **Deliver to clangd.** The pipeline rechecks the project, scope, selection
   and file identities before delivery. It tracks the last preparation and
   last worker attempt separately. The [LSP adapter](../lua/scoper/lsp.lua)
   decides whether a client needs a restart. Check
   [preparation status](neovim.md#inspect-the-last-preparation) when debugging.

## Cross-scope reuse

For filtered sources of at least 256 KiB, [the row index](../lua/scoper/row_index.lua)
stores byte offsets, lengths, file operands and directory changes in the project
cache. A successful full scan writes a private temporary file and renames it.
The index contains no compiler arguments. Each source path gets one replaceable
file with an 8 MiB payload limit. Smaller sources, paths containing a newline and
oversized indexes use the streaming reader.

On a scope change, the worker checks the source generation, validation mode
and index checksum. It matches paths in source order and reads selected rows
with bounded read-ahead. A large individual command can exceed the read-ahead
size. Both paths use the same canonical encoding and publication checks.
A source edit triggers full validation, including excluded records. No partial
index is used. A missing or damaged index is a cache miss. A complete warm
output hit still bypasses the index entirely.

See [current checks](validation.md#current-checks) for the worker, storage
and search regression tests.

## Lookup, cancellation and recovery

Validation and matching reuse up to 1,024 compiled globs in each Lua
process. Insertion evicts the oldest cache entry. A captured predicate
keeps its own matcher valid through eviction. Invalid validation attempts
stay out of the cache so subsequent use can still warn.

Large literal include sets have separate project-relative and external
indexes. A local match checks its component prefixes. Outside the project,
every admitting prefix supplies a possible exclusion base. One veto wins.
The explorer uses a sorted lower bound for descendant regions and prefix
lookups for ancestors. A glob contributes only its literal search boundary.
Exact file decisions still use the shared matcher. Directory probes and
realpath identities are reused within one database lookup only.

Requests can share a child only when their captured context, source
generation, cache destination, previous digest, timeout and fallback rules
agree. Each recipient rechecks the current selection and file identities.
A different context supersedes the old child. The latest worker owns the
displayed outcome. Status rechecks file stamps without parsing the database.

A worker stages cache writes inside its private job directory. A link or
rename publishes a complete file. If a nested mount prevents publication
across directories, the writer retries with a temporary sibling. Older
workers and synchronous calls can also use sibling files. The editor removes
only its own private job directory after exit. On `VimLeavePre` it stops
children, allows a shared 250 ms wait and suppresses late deliveries.
A hard kill of the editor itself can still leave scratch files. They are
never used as published objects.

Explicit cancellation ends startup waiting and drops the queued refresh.
A later scope edit can still trigger the watcher. The launcher and restart
comparison both include the project root so a delayed launch cannot pick
up the previous project's prepared command.

Repeated persisted selections keep their revision and avoid redundant
reloads. An external refresh still announces the new state. Dirty sessions
retain their retry path. A refused scope import checks for an overlay before
changing running configuration. The state schema and activation markers
are unchanged.
