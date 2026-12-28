# CLI and protocol v1

Run `scoper help` for command syntax. Global `--project-root PATH` defaults to the current directory. `--state-dir DIR` selects an explicit legacy storage directory for the invocation. `SCOPER_STATE_DIR` supplies the same choice to Neovim and the CLI. Use an absolute directory when sharing it between processes. An empty environment variable uses the default location. Explicit path options require a nonempty value.

## Commands

`scoper --help` lists the flags and build workflow. `scoper --help --json` returns
the text as `result.usage`. The stream protocol rejects the operation `help`
with a structured `unsupported_operation` error. Use `version --json` to
discover capabilities. Use `--` before a path beginning with a dash.

The CLI uses bundled ripgrep first, then absolute PATH entries outside the
project and process working directory. This also applies to `doctor`.
If search cannot start, check `scoper doctor --json` and the installation.

| Command | Behavior |
|---|---|
| `version [--json]` | Report the product version, supported protocol majors and capabilities. |
| `project info`, `status`, `doctor [--to DIR]` | Report the captured project, scope, state version, build selection and locations. Doctor also probes ripgrep and [checks state recovery](#diagnose-state-problems). |
| `scope list/show/create/select/delete/enable/disable/toggle` | Create selects the new scope. Show defaults to the active scope. Deleting the final scope is refused. Toggle requires `--if-version TOKEN` from a prior read. |
| `include add/remove/list/clear`, `exclude add/remove/list` | Supply one operand per path or pattern. Put `--` before dash-prefixed operands and quote shell globs. Bulk updates return individual outcomes. |
| `scope match PATH...`, `scope query` | Check membership or report bounded search roots using the saved scope. The API also accepts an unsaved snapshot. |
| `scope explain PATH` | Explain a single decision, including the decisive include and exclusion when present. |
| `files [--null\|--json\|--jsonl]`, `grep [-F] -e PATTERN [--json\|--jsonl]` | Traverse with ripgrep and apply the captured exact predicate. Grep uses smart-case regex matching or fixed strings with `-F`. Both accept `--scope NAME` for a temporary named selection. Missing restricted roots yield empty results. |
| `compile-info PATH [--json]` | [Inspect exact compilation entries](#inspect-a-compilation-command), scope decisions and preparation status. |
| `database list/current/select/clear/prepare` | Inspect candidates, save an explicit path or directory, or prepare the effective compilation database. Ambiguous discovery requires an explicit selection. Prepare is strict by default. With `--fallback`, inspect `disposition`, `diagnostic` and `argv` when preparation is unavailable. |
| `lsp info`, `lsp clangd-config` | Inspect the current mode or prepare the compilation database and report the command-line arguments to apply to clangd. `clangd-config` also accepts `--fallback`. The editor owns server restarts. |
| `config show/export`, `cache info` | Report configuration sources, export saved scope definitions to .scoper.json or locate the cache. Export uses no-clobber creation by default. Use `--overwrite` to replace a regular config file. |
| `state migrate --from DIR [--to DIR] [--dry-run\|--rollback]` | Inspect or apply an explicit cutover for the selected project root. |
| `completion bash\|zsh\|fish\|powershell` | Print shell completion definitions. |
| `api --protocol 1` | Process one UTF-8 JSON request, up to 1 MiB, from standard input. |

## Explain a path

For an existing directory named `lib[ab]`, pass its quoted absolute path to
`include add` to select it literally. The relative pattern `lib[ab]` matches
`liba` and `libb`. Both rules can coexist. Use the same form with
`include remove` to remove just that rule. Quote both forms to prevent shell
expansion. Use `scope explain` to check the persisted interpretation.

For a scope that includes `src` and excludes `**/generated/**`, run
`scoper scope explain src/generated/a.cpp --json`. The result inside the
protocol envelope looks like this on a case-sensitive filesystem.

```json
{"path":"src/generated/a.cpp","matched":false,"reason":"excluded","include":"src","exclude":"**/generated/**","relative":"src/generated/a.cpp"}
```

The API operation `scope.explain` accepts one `path` and an optional
`snapshot` in the same format as `scope.match`. A successful explanation
exits with code 0 for either decision. Read `matched` for membership.

| Reason | Meaning |
|---|---|
| `disabled` | Scoping is off. |
| `default` | The include list is empty and no exclusion applied. |
| `included` | The reported include admitted the path. |
| `no_include` | No include admitted the path. |
| `excluded` | The reported exclusion vetoed an otherwise eligible path. |

The matcher reports one decisive rule pair. For overlapping external roots,
an exclusion relative to any admitting include wins. `relative` is the
comparison string for that decision, after platform case folding. It can
be absolute outside the project when there are no includes. Membership
does not check existence or ripgrep ignore files.

## Inspect a compilation command

Use the saved scope and project selection, even when clangd integration is
disabled. The command reads the original database without generating a
filtered copy. A separate CLI process sees saved state and its own cache
location. An editor can have unsaved rules or a different prepared object.

```sh
scoper compile-info src/main.cpp
scoper compile-info 'src/file with spaces.cpp' --json
scoper compile-info include/engine.hpp --json
```

The protocol operation also uses the hyphenated name.

```json
{"protocol":1,"op":"compile-info","project_root":"/work/engine","input":{"path":"src/main.cpp"}}
```

| Field | Meaning |
|---|---|
| `root`, `path`, `scope`, `enabled` | Project, normalized source path, active name and filtering switch. |
| `decision` | Search membership with `matched`, `reason` and applicable `include` or `exclude`. |
| `mode`, `database`, `effective_database` | Configured integration mode, selected original and available Scoper target. The target is absent for native discovery, disabled integration or an unprepared copy. |
| `preparation` | `cached` for a current filtered object, `selected` for a complete build, `empty_scope` or `scope_disabled` for an unrestricted source, `pending` or `stale` for an unavailable current object, or `native` or `disabled`. |
| `lookup` | `stream` validates the source, `index` reuses preparation offsets and `memory` reuses a live editor worker's locations. `source_stamp` and optional `effective_stamp` identify observed generations. |
| `count`, `in_original`, `entries` | Exact matches in original order. Zero and an empty list are a successful result, including for a header. |
| `in_filtered` | Boolean derived from original membership and the filter decision only for a current filtered object. An absent field means unknown or inapplicable. |

Each entry preserves `file`, `directory`, an optional string `output` and
the original `arguments` and/or `command`. Read `entries[0]` in JSON clients
or `entries[1]` in Lua for the first record. When both forms are present,
hints use `arguments`. Otherwise `syntax` names the assumed quoting rules
and `tokens` is present only if splitting succeeded. `compiler` is the
candidate driver after recognized `wrappers`. Lists include `standards`,
`defines`, `undefines`, `includes`, `system_includes`, `flags` (other
option tokens), `response_files` and `warnings`. Consult the raw invocation
for ordering, unknown options and operands. The inspector uses native
path rules, resolves relative working directories against the project
and never guesses an effective standard or a clangd runtime command.

**Privacy** — use synthetic output in reports. Commands can expose secrets.
Only explicit inspection returns the invocation. Plain output escapes
control characters. JSON preserves the strings. No shell, compiler, wrapper
or response file is evaluated.

For `missing_database` or `ambiguous_database` run `scoper database list`
and `scoper database select build/debug`. Regenerate an `invalid_database`
and repeat a `stale` request after the writer finishes. These failures and
`too_large` exit with status 4. Inspection rejects more than 4,096 matching
records, 1 MiB of matching record bytes or 16,384 argument tokens in total.
The editor pipe also limits a reply to 4 MiB. Errors never silently truncate
the list of matches.

## Prepare a clangd database

To switch configurations, run `scoper database list --json`, then
`scoper database select out/debug` and `scoper database prepare --json`.
Run `scoper database clear` to resume configured selection. Missing or
ambiguous inputs return exit 4 with a selection hint. For `prepare_failed`,
inspect the reported source, finish or regenerate the build and retry.
The source is read-only. Each retained command stays in source order,
including separate commands for one translation unit.

Run these commands from the project root. In this example, the build
generator has already written `build/debug/compile_commands.json`.

```sh
scoper database list --json
scoper database select build/debug
scoper database prepare --json
```

Selection persists for the project across scope changes. Use
`scoper database clear` to return to automatic discovery. With the default
CLI mode, an enabled scope with includes or excludes produces a filtered
copy. For an unrestricted scope, Scoper can reuse a complete
`compile_commands.json` directly. A custom filename requires a copy under
the name clangd expects.

Inspect `result.source` for the original file, `result.directory` for the
directory clangd should read and `result.argv` for the flags to apply.
Filtered results also report `kept` and `total`. In `native` and `disabled`
modes the directory is null and the argument list is empty.

When the CLI reads records to produce a copy, each `directory` must be an
absolute path native to the current platform. Relative `file` values resolve
against that directory. A malformed record can fail the whole job even
outside the active scope. Different builds can name the same file. Preparation
retains all matching commands in input order, including distinct `arguments`,
`command` and `output` fields. It leaves the source database untouched.

On failure, check the diagnostic before choosing
`--fallback`, which may expose the full database to clangd.

When filtering a database of at least 256 KiB, `database prepare` and
`lsp clangd-config` may report `row_index`. A first scan can return `built`.
Another scope over the same source can return `reused`. A worker that
cannot maintain an index reports `skipped`. A warm output hit, an unfiltered
copy or a small source needs no index and omits the field. The first scan
pays the indexing cost. [How reuse works](architecture.md#cross-scope-reuse)

## Machine protocol

In JSON mode the executable writes an envelope with `protocol`, `ok` and either `result` or `error`. The API echoes an optional string `id`. API operation names join the command words with a dot, such as `scope.select` or `database.prepare`. Every request includes the absolute `project_root` and an `input` object. A persisted mutation can supply the opaque `if_version` at the top level. A concurrent publication or writer lock returns a structured failure. Retry by reading current state and reapplying the intended change.

```json
{"protocol":1,"id":"picker-17","op":"scope.match","project_root":"/work/engine","input":{"snapshot":{"enabled":true,"definition":{"include":["src/**/*.cpp"],"exclude":["**/generated/**"]}},"paths":["src/a.cpp","src/generated/b.cpp"]}}
```

```json
{"protocol":1,"id":"picker-17","ok":true,"result":{"matches":[true,false]}}
```

State and project config files require UTF-8. Saved scopes may contain fields added by other tools. Scoper preserves these fields in state. Both the CLI and Neovim export only `include` and `exclude` for each scope in `.scoper.json`. When building an API snapshot from `scope.show`, copy just these two arrays into `definition`. Extra snapshot fields are rejected.

`scope.query` returns `restricted`, `roots`, `excludes` and `missing`. An unrestricted query has null roots. A restricted query with an empty roots array has zero search candidates. For API mutations, pass `name` for a scope, `paths` for include/exclude changes, or `path` for a database selection. For grep, pass `pattern` and optional `literal`. To read a named scope for a search, pass `scope`.

Plain file listings use newline records. Plain grep terminates each result with a newline even when the source file lacks a final newline. JSON and JSONL preserve the original line ending. Use `files --null` for byte-exact path handling. Non-UTF-8 paths in file and grep records and response metadata (including project roots) use an object with a single base64 `bytes` member. Preserve this object when returning a path to a byte-aware operation such as `scope.match`. Diagnostic messages remain strings. In a malformed message, non-ASCII bytes are escaped as `\xNN`. Grep results include the path, one-based line and byte column, matching text and ripgrep submatch spans. JSONL emits a header, result records, and a final summary or error. A missing footer means the stream was interrupted. Callers should drain stdout and stderr concurrently. A missing ripgrep returns a dependency error. Cancellation stops the active search child.

| Exit | Meaning |
|---:|---|
| 0 | Successful operation, including an empty file listing or filtered database |
| 1 | Grep completed with zero matches |
| 2 | Usage, invalid input or unsupported protocol |
| 3 | Conflicting state, busy writer or migration conflict |
| 4 | Unavailable dependency, unsupported store or failed preparation |
| 5 | I/O or execution failure |
| 130 | Reported cancellation |

## Diagnose state problems

Run `scoper doctor --json` from the project root. To compare against a
proposed destination, use absolute paths and run
`scoper --state-dir LEGACY doctor --to TARGET --json`. The API operation
`doctor` accepts an optional `to` path. Without it, Scoper checks the active
target or the default portable location.

A completed inspection exits with code 0 even when it finds a problem.
Check `result.storage.healthy`, `status`, `guidance`, `source`, `target` and
`marker`. If the session cannot open, `result.load_error` replaces the usual
project details. Inspect that field separately for configuration errors.
Diagnosis does not take writer locks, create backups or change either copy.

| Storage status | Next step |
|---|---|
| `empty`, `local`, `matching` | Confirm the root and original state directory. Matching copies have identical normalized content. |
| `active`, `active_edited` | Continue using the original directory. Only preview rollback when `rollback_safe` is true. Target edits after activation are normal. |
| `target_only`, `divergent`, `source_changed` | Stop writers and back up both copies. Compare scopes, enabled flag, database selection and extension fields. Reconcile before moving state. |
| `missing_target`, `invalid_source`, `invalid_target` | Check permissions, restore a verified copy at the reported location, then reload. |
| `chained`, `different_target`, `same_store`, `invalid_marker`, `invalid_target_marker` | Inspect both directories and their markers. Resolve a second activation at its source before retrying the first. |

The report is a point-in-time observation. Repeat the migration dry run
and keep both backups until the CLI and editor agree.

## State migration

Both runtimes initially use the existing Neovim per-project data directory. `scoper status --json` reports the actual file. Use the containing directory as `--from`. The source filename includes the hash of the normalized root. Supply the original project root explicitly to preserve its identity.

1. Close older editors that write the legacy store. Run `scoper --project-root ROOT state migrate --from LEGACY --to TARGET --dry-run --json`. The result reports the source and target and whether the target exists. An ambiguous legacy document, invalid schema or divergent target produces an error.
2. Repeat without `--dry-run`. Scoper takes the writer locks, publishes and verifies the v1 document, and activates the new store for this project. Known fields are validated and unknown state fields survive the copy. Keep both directories. The old document stays available for recovery.
3. Continue configuring new processes with the original legacy directory. The per-project marker resolves the active target. If an installation used a custom directory, keep the same `SCOPER_STATE_DIR`. An interrupted import can be retried.
4. Use `state migrate --from LEGACY --rollback` to reactivate the original if the target is still at its cutover version. Subsequent edits require reconciliation before rollback. Reopening an older editor that predates activation markers would resume writing its original store.

Keep migrations to one hop. A target that already points to another store is rejected, including a reverse migration back to the original directory. To undo a move, use `--rollback`. If the activated file disappears or becomes invalid, saves are blocked. Restore a valid file and reload the editor state before retrying.

Unknown state fields can contain numeric IDs larger than Lua’s exact integer range. Neovim and the CLI preserve their JSON number spelling on subsequent saves and migration. An ID already rounded by an older release requires its original value to restore it.

Use absolute XDG directories. With an empty or relative XDG base, Scoper
uses the platform default. To keep an existing store selected after changing
this setting, follow the [data location guide](neovim.md#data-location).

When `--to` is omitted, the portable state directory uses XDG state on Linux, Application Support/Scoper/state on macOS, or LocalAppData/Scoper/state on Windows. Cache objects can be rebuilt. The user config file uses XDG config on Linux, Application Support/Scoper on macOS and AppData/Scoper on Windows. Put portable defaults in the v1 `settings` object in `config.json`. Use its optional `overrides` object for personal settings that take precedence over project settings. Project settings in `.scoper.json` apply at the exact project root. Neovim also honors trusted local setup and personal overrides.
