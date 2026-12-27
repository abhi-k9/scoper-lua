# Validation and performance

## Current checks

Start with the [build and test instructions](../README.md#build-and-test).
Run the commands from a Git checkout. The database fixture records the
revision with `git rev-parse HEAD`. A release archive includes the runtime
and sources for rebuilding, while the checkout also provides the test suite
and validation scripts.

| What changed | What to run | What to check |
|---|---|---|
| Path matching and scope queries | `nvim --headless --noplugin -u NONE -l tests/run.lua tests/scope_query_spec.lua` | Overlapping roots, excludes and missing paths preserve the expected membership. |
| Compilation inspection | `make test` plus [inspection benchmarks](cdb-performance.md#on-demand-inspection) | Check `inspection_spec.lua` for portable records, `inspector_spec.lua` for actual children, cancellation and UI lifetimes, and `workflows.py` for the CLI. The live clangd check verifies flags and stable client IDs during inspection. |
| Database records and cache hits | `nvim --headless --noplugin -u NONE -l tests/run.lua tests/lsp_spec.lua` | Relative files use the command directory. Invalid records preserve prior output. A warm hit retains the previous worker status. |
| Worker publication | `python validation/baseline.py . --candidate --strict --units 128 --runs 3 --pairs 3` | The three cold runs produce one digest. All six concurrent writers succeed. The fixture verifies retained rows and source hashes. |
| CLI, search and shared state | `python validation/workflows.py ./scoper` | Check long and unterminated grep lines, saved scopes with extension fields, config export, migration conflicts, missing targets and concurrent database writes. |
| Fresh picker | `node validation/fresh.mjs` with Node 22.18+ | Simulated editor events check early confirmation, stale prompt callbacks, cancellation, workspace changes and the 200-result limit. Repeat the [picker walkthrough](../README.md#try-a-scope) in Fresh to check the editor integration. |
| Cross-scope reuse | `nvim --headless --noplugin -u NONE -l tests/run.lua tests/row_index_spec.lua` | Compare indexed bytes to a full filter. Exercise corrupt indexes, source replacement and validation policy changes. |
| Editor integration | `make test` and `make check` | Run every spec, then Luacheck and StyLua. The [testing guide](neovim.md#testing) includes the direct Neovim command. |

To check the companion, rebuild the CLI and set `SCOPER_EXECUTABLE` to its
absolute path before repeating the database tests. For the headless worker,
use a source checkout without a bundled executable, unset the variable and
keep `scoper` off PATH. Use separate runs so each starts with a fresh editor.

The [CI workflow](../.github/workflows/reference.yml) runs on pull requests
and pushes to `main` that touch the listed paths. Updating a PR cancels its
older run. To test a feature branch before opening a PR, use **Run workflow**
in GitHub Actions. Version tags still run the full matrix before release.

CI tests Neovim 0.12.0 and 0.13.0 on Linux, Windows and both macOS
architectures. Linux also tests 0.12.7, which backported a clangd
working-directory change. Each job checks database publication with both
the headless and CLI workers. The 0.13.0 jobs use the binaries from the
verified offline archives.

## Review checklist

Use a disposable profile and synthetic projects. Run the same checks on
both sides of a change when comparing behavior. Keep local state, test
outputs, credentials and generated archives outside the checkout.

- [ ] Review `git ls-files` and the diff, including fixtures, vendored sources,
  license notices, CI permissions and dependency revisions. Inspect examples
  and benchmark metadata for personal paths or private project names.
- [ ] Run `make check` and `make test` on the supported editors. Check that
  commands agree with the [help](../doc/scoper.txt) and [guide](neovim.md).
- [ ] Build the CLI. Run the workflow, publication, Fresh and live clangd
  checks above and below. Exercise both worker paths and compare picker
  output on identical fixtures. Keep the host lock unchanged for local checks.
- [ ] Run `python validation/distribution.py --checklist` to print a checked
  inventory of every tracked file and where it ships. This verifies regular
  text files, Python syntax, JSON, guide links, help tags and package inputs.
  It leaves code review and runtime testing to the steps above. Then run
  `python scripts/package.py --luvi ./luvi --output ./dist`. It verifies
  the pinned Luvi runtime before execution, unpacks the archive, tests it
  with an empty PATH and compares an offline rebuild byte for byte before
  publishing the archive.
- [ ] Verify native platform results and the archive set before release.
  Record the tested revision, editor versions and any skipped coverage.

## Performance regression checks

On Linux, build this checkout and a base checkout with the same Luvi binary.
Keep ripgrep on PATH. Run from the new checkout.

```sh
python validation/performance.py ./scoper --base ../base/scoper --output performance.json
```

The Linux 0.13.0 job runs this comparison against the PR base. Each build
gets a warmup and seven timed samples in alternating order on one runner.
A fresh process and isolated cache measure cold preparation of 32,768
commands, a switch to another scope, a warm hit, 16,384 membership checks
and 2,048 grep results. Each trial verifies the rows, paths and counts.
The matcher rate includes process startup and protocol encoding.

A workload fails the comparison if its median increases by more than 40%
and 10 ms, with at least five pairs slower by more than 25%. These initial
thresholds allow for shared-runner variation. Runs without a PR base report
the candidate alone. Find medians in the job summary and raw samples in the
`performance-linux` artifact for 30 days. The same job also runs the Fresh
prompt simulation.

## Cold preparation and bulk search

Use [the paired performance check](#performance-regression-checks) for CLI
search and database timings. For larger publication races in Neovim, run
the following with each worker. Each run checks the source digest and
retained command order. Each pair starts two independent writers.

```sh
python validation/baseline.py . --candidate --strict --runs 25 --pairs 8
python validation/baseline.py . --candidate --strict --units 32768 --runs 7 --pairs 2
```

For search, [replay the picker filters](../validation/pickers.md) with
identical fixtures and pinned dependencies. To isolate glob compilation
from picker and process startup, run the same driver against both checkouts.

```sh
nvim --headless --noplugin -u NONE -i NONE -l validation/globs.lua /path/to/checkout
```

Each invocation checks 128 patterns over 20 passes, then measures retained
Lua heap growth in KiB after 8,192 distinct patterns and garbage collection.
Alternate the checkout order in fresh processes. Report sample count, median,
p95 and range for each checkout. Heap growth excludes native allocations.

## Large mixed workspaces and real workers

[Reproduce the paired scale runs](scale.md) with a separate baseline checkout.
The [compilation database matrix](cdb-performance.md) measures both worker
hosts through a database-dependent clangd diagnostic.

`tests/worker_process_spec.lua` starts real headless children. File barriers
pause after a source read, before publication and before exit. Tests rewrite
an open database, replace a closed one, race independent publishers, cancel
a staged write and close the parent editor. Other cases change scope, build
or project before callback delivery. The CLI workflow checks
the final persisted winner and all four visible membership decisions after
a versioned write race.

### Worker synchronization

The gated child owns publication of `result.json.ready`. The parent may read
it as soon as the name exists, so the child writes the PID and both path
fields to a sibling, checks the write and close, then renames it into place.
Both readers validate the record once. The regression holds the child
before its first write and checks visibility and cancellation at that point.

The parent signals release. These signals and the state writers' ready and
start barriers are checked only for existence. The pipeline owns the private
job directory and removes it after worker exit, including on cancellation
and editor shutdown. Readers of the production worker result and the exit
fixture's PID report wait for successful process exit before opening them.

## Shutdown and recovery

Run `python validation/clangd_recovery.py` on Linux or Windows with Git and
Neovim on PATH. Two editors share a disposable Git project and have separate
homes and logs. A synthetic stdio server records launches and protocol events
by PID. File barriers hold the shutdown response or the process exit. The
fixture changes the server root to a symlink or Windows junction during
shutdown and holds an automatic refresh across late exit and deregistration.
It checks duplicate launches, client IDs, buffers, preserved callbacks,
timer completion, crash paths, the second editor and child exit during quit.
The deliberate failures use exit codes 17 and 18.

For the separate upstream behavior, run the
[standalone clangd reproduction and control](clangd-shutdown.md).

## Live clangd check

Run from the checkout with absolute paths to trusted executables. The second
command requires a freshly built companion.

```sh
nvim --headless --noplugin -u NONE -i NONE -l validation/clangd_lifecycle.lua /path/to/clangd
nvim --headless --noplugin -u NONE -i NONE -l validation/clangd_lifecycle.lua /path/to/clangd /path/to/scoper
```

The fixture starts two clients with `vim.lsp.enable()` and waits for diagnostics
controlled by the selected compiler flags. It checks the filtered rows,
switches Debug to Release and verifies one new client, a stable sibling
client and no restart on an unchanged automatic refresh. Each build launches
one worker. The fixture checks a clean exit for all three clients, including
the one replaced by the build switch. The Neovim 0.13 Linux and Windows jobs run both commands when
the system clangd executable is installed.

The first command also runs [the project alias probe](../validation/project_identity.lua)
in a separate editor. It compares a Git checkout with its POSIX symlink
or Windows short name, verifies the running command via `ps` or PowerShell,
and checks diagnostics, hover, definition and completion before and after
manual reload. Expect new client and process IDs. Windows requires Python
for `GetShortPathNameW` and `os.path.samefile`. If no distinct short name
exists, the probe reports that and exercises a junction.

On Windows, append a third argument to the second command for the path
to the pinned mason.nvim checkout (see the reference workflow). This run
copies the real server into a temporary versioned package, restricts the
server PATH to Mason's bin and checks the executable and flags at the RPC
boundary before forwarding the launch. The registry fixture works offline.
Run `tests/mason_clangd_spec.lua` for receipt validation and PATH ordering
on any OS, and `tests/lsp_modes_spec.lua` for server environment overrides.
