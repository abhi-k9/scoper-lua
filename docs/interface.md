# CLI and protocol v1

The packaged executable supports `help`, `version [--json]` and `api --protocol 1`. The API accepts one UTF-8 JSON object up to 1 MiB, with an absolute `project_root` and an optional string `id`. Supply paths as strings. The supported operations follow.

- `scope.match` takes `input.snapshot` and `input.paths` and returns one boolean per path in order.
- `scope.query` takes `input.snapshot` and returns `restricted`, `roots`, `excludes` and `missing`. Unrestricted queries return JSON null for `roots`. A restricted query can return an empty list when all selected roots are missing.

Each snapshot requires `enabled` and a `definition` object with string arrays `include` and `exclude`. The batch membership request below is executable today. For the larger command surface, stream formats, migration rules and editor integrations, the table and remaining sections describe the proposed interface.

| Command | Result |
|---|---|
| `scoper version --json` | Product version, supported protocol majors, capabilities. Available without an open project. |
| `scoper project info`, `scoper status`, `scoper doctor` | Effective root, config provenance, state and cache locations, active scope, selected/effective database, dependencies and diagnostics. Redact machine-specific environment values by default. |
| `scoper scope list/show/create/select/delete/enable/disable/toggle` | Noninteractive named-scope operations. Use explicit enable/disable in retryable scripts. A toggle requires a version precondition for safe retries. A new scope becomes active. Deleting the last scope is refused. |
| `scoper include add/remove/list/clear`, `scoper exclude add/remove/list` | Treat each argv operand as one path or pattern. Explicit `--` protects dash-prefixed input. Clear affects includes. A bulk operation returns an outcome per item. |
| `scoper files [--null\|--json\|--jsonl]`, `scoper grep [-F] -e PATTERN [--json\|--jsonl]` | Scoped files or matches from one captured query. A missing restricted root cannot widen a search. Hidden/ignore/follow choices are separate documented discovery knobs. Use rg's smart-case default for grep, regex unless literal mode is requested. |
| `scoper database list/current/select/clear/prepare` | Report all viable candidate paths and ambiguity, select an exact path or directory, or return the full/filtered effective CDB. No fuzzy build-name selection in v1. |
| `scoper lsp info`, `scoper lsp clangd-config --json` | Report mode, selection, source, freshness, preparation disposition, optional compile-commands directory and argv delta. Editor controls application and restart. |
| `scoper config show/export`, `scoper state migrate`, `scoper cache info` | Inspect effective configuration and provenance, export project JSON, explicitly migrate data and inspect immutable objects. Defer automatic object eviction until object lifetime is defined across processes. |
| `scoper completion bash\|zsh\|fish\|powershell` | Print completion metadata/scripts for the installed version. Completion of glob operands never expands a recursive tree. |
| `scoper api --protocol 1` | Read a single UTF-8 JSON request from stdin, write one response and exit. Suitable for long lists/Windows command-line limits. Accept only documented operation/field combinations. |

`--project-root PATH` resolves relative to invocation cwd and overrides discovery. Omission uses cwd. Editors pass the captured root explicitly, including for multi-root workspaces. Every CLI action is noninteractive; prompts belong to callers. `--json` writes one envelope to stdout even on a handled error. Human diagnostics go to stderr. `--null` writes only raw native filename bytes separated by NUL on stdout. On Windows use UTF-8 for valid Unicode names. On POSIX preserve non-UTF-8 filename bytes in NUL output. JSON path fields accept either a UTF-8 string or an object with a base64 `bytes` field. Never use a lossy replacement character for an operand that may be reopened.

### Request and response examples

A request for an exact batch membership check can use a captured, unsaved definition. The service derives comparison keys and cache paths itself. The request ID is opaque and scoped to the caller.

```json
{"protocol":1,"id":"picker-17","op":"scope.match","project_root":"/work/engine","input":{"snapshot":{"scope":"render","enabled":true,"definition":{"include":["src/**/*.cpp"],"exclude":["generated"]}},"paths":["src/a.cpp","src/generated/b.cpp"]}}
```

```json
{"protocol":1,"id":"picker-17","ok":true,"result":{"matches":[true,false]}}
```

A persisted mutation can include `if_version` from a prior state read. Tokens are opaque store-content versions scoped to the root, distinct from the adapter's local revision. Compare under the writer lock. Marker changes during migration must invalidate the token. A conflict has a stable code, a human message and optional structured details.

```json
{"protocol":1,"id":"select-9","op":"scope.select","project_root":"/work/engine","if_version":"v1-abc","input":{"name":"render"}}
```

```json
{"protocol":1,"id":"select-9","ok":false,"error":{"code":"state_conflict","message":"Project state changed before selection was saved.","details":{"applied":false,"persisted":false}}}
```

A database response distinguishes a saved build selection from its effective clangd input. `native` and `disabled` have a null managed directory. Zero kept rows is a valid filtered database. Preparation errors carry an explicit fallback disposition.

```json
{"protocol":1,"id":"prepare-3","ok":true,"result":{"mode":"filtered","source":"/work/engine/build/compile_commands.json","selection":"saved","freshness":"ready","kind":"filtered","directory":"/cache/scoper/objects/EXAMPLE","kept":31,"total":80,"source_generation":"g3","request_context":"r4"}}
```

Required envelope fields are `protocol`, `ok` and exactly one of `result` or `error`. Echo the request ID when supplied. Reject unsupported major versions/operations, malformed types, invalid paths, oversized requests and invalid state versions distinctly. Readers tolerate additive response fields. The CLI's product version and the .scoper.json and runtime-state schema versions evolve independently.

For large output use `--jsonl`. Start with a protocol/header record containing the captured root/version; then send typed file/match records in backend order. A match carries path, one-based line, byte-column and matched spans with explicit byte offsets. Finish with one summary or error record. A missing footer or nonzero error exit means incomplete output. Empty grep yields a complete empty result and exit 1. Default ordering follows traversal. Consumers requiring sorting can sort after collecting. Drain stdout and stderr concurrently, bound queues, and propagate cancellation/closed pipes to rg. Scope mutations are atomic even if the caller disappears. Treat their outcome as unknown until the next read when a response is lost.

| Exit | Meaning |
|---:|---|
| 0 | Successful operation, including a valid empty file listing or empty filtered CDB |
| 1 | Grep completed with zero matches |
| 2 | Usage, invalid input or unsupported protocol |
| 3 | State conflict, busy writer or migration conflict, distinguished by error code |
| 4 | Missing dependency/source, unsupported store or unavailable preparation |
| 5 | I/O, corrupt input or unexpected failure |
| 130 | Cooperative cancellation when the process can report it; callers also handle OS termination without a final record |

### Integration examples

```sh
scoper --project-root "/work/engine" scope select render --json
scoper --project-root "/work/engine" include add -- 'src/render/**'
scoper --project-root "/work/engine" files --null | fzf --read0 --print0
scoper --project-root "/work/engine" grep -F -e 'Surface' --jsonl
```

A Zellij pane can run the same terminal commands. A plugin spawns a command vector with an explicit cwd and parses JSON. For example, a grep backend can launch `["rg","--json","--smart-case","-e",pattern,"--",root1,root2]`, then apply the captured exact predicate. Scope patterns never become shell source. A CLI file traversal may delegate ignore traversal to rg. Project eligibility alone does not override ignored files, hidden files or binary search defaults. Pin/configure behavior such as `--no-config` explicitly and test explicit ignored file operands separately from directory roots.

### Compatibility and delivery

Build one versioned archive per supported OS/architecture containing the standalone launcher, pinned runtime modules and licenses. Set executable/module search paths relative to the installation. Publish checksums, a dependency manifest and an offline source-build procedure. Test Linux x86-64, macOS arm64/x86-64 and Windows x64 natively before promising each target. WSL uses its Linux package. Do not infer ABI or 8.3 behavior from emulation.

Discovery order for the adapter is a trusted explicit absolute path, a compatible companion installed beside the adapter, then the user's PATH. Probe `version --json` once per executable identity. Report major mismatch and resolved location in doctor/status, with concrete installation instructions. Preserve Neovim scope and picker functionality with the shared Lua core even without the launcher. In migration releases the existing headless worker may call that same core when the launcher is unavailable. Retire the old transport after packaged offline replacements pass on each platform. Keep strict prepare's existing refusal on failure. Offer a manual legacy plugin pin for rollback. Keep automatic downloads out of setup and startup.
