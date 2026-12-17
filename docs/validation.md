# Reference validation and performance

## Current checks

Start with the [build and test instructions](../README.md#build-and-test).
Run the commands from a Git checkout. The database fixture records the
revision with `git rev-parse HEAD`. A release archive includes the runtime
and sources for rebuilding, while the checkout also provides the test suite
and validation scripts.

| What changed | What to run | What to check |
|---|---|---|
| Path matching and scope queries | `nvim --headless --noplugin -u NONE -l tests/run.lua tests/scope_query_spec.lua` | Overlapping roots, excludes and missing paths preserve the expected membership. |
| Database records and cache hits | `nvim --headless --noplugin -u NONE -l tests/run.lua tests/lsp_spec.lua` | Relative files use the command directory. Invalid records preserve prior output. A warm hit retains the previous worker status. |
| Worker publication | `python validation/baseline.py . --candidate --strict --units 128 --runs 3 --pairs 3` | The three cold runs produce one digest. All six concurrent writers succeed. The fixture verifies retained rows and source hashes. |
| CLI, search and shared state | `python validation/workflows.py ./scoper` | Check long and unterminated grep lines, saved scopes with extension fields, config export, migration conflicts, missing targets and concurrent database writes. |
| Fresh picker | `node validation/fresh.mjs` with Node 22.18+ | Simulated editor events check early confirmation, workspace changes and the 200-result limit. Repeat the [picker walkthrough](../README.md#try-a-scope) in Fresh to check the editor integration. |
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

### Performance regression checks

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

The measurements below are snapshots of the cited revisions. The historical
reference results include behavior that later versions fixed.

## Cold preparation and bulk search

On Linux x86-64, Scoper at `7c017df` was compared with the released Lua v0.2.0 and Rust v0.1.0 packages. Each implementation ran 25 times in rotating order. The table gives median / p95 in milliseconds.

| Operation | Lua v0.2.0 | Updated Lua | Rust v0.1.0 |
|---|---:|---:|---:|
| Cold database, 8,192 records | 138.01 / 176.85 | 49.37 / 62.79 | 28.94 / 33.58 |
| Cold database, 65,536 records | 1,105.96 / 1,188.32 | 330.85 / 424.60 | 126.70 / 143.43 |
| Warm database, 65,536 records | 0.16 / 0.34 | 0.16 / 0.22 | 0.21 / 0.31 |
| Scoped file listing, 1,536 results | 26.52 / 39.46 | 15.35 / 26.29 | 5.62 / 7.85 |
| Scoped literal grep, 1,536 JSONL matches | 111.20 / 130.80 | 27.91 / 41.80 | 24.20 / 33.77 |
| File listing across 48 explicit roots, 768 results | 86.31 / 112.24 | 13.21 / 16.33 | 6.30 / 8.32 |

For each cold sample, a fresh Neovim 0.12.6 process with a private cache prepared the Debug database asynchronously. The warm sample immediately requested that result again. The C++ fixture includes duplicate translation units, command strings, argument lists and response files. Every run checked complete retained rows and the input hash. Both Lua revisions produced byte-identical output. Standard generator fields use the optimized reader. Records with extensions or Unicode escapes use the general JSON decoder and retain their original numeric spelling.

Search timings cover a fresh CLI process through consumption of its entire output. On the 4,096-file fixture, the active scope included `src/hot/**/*.cpp` and excluded `generated`. File listing emitted NUL-delimited paths and grep searched for the literal `Surface`. The separate 48-root fixture contained 16 files in each selected directory. Every sample checked the expected set and count. These figures measure local storage with a warm OS page cache. [Raw samples and source revisions](../validation/linux-bulk-comparison.json) · [C++ fixture](../validation/baseline.py)

## Standalone release candidate

The Linux run on `175b6df` used Neovim 0.12.6 and the standalone worker. Each fixture ran in 25 fresh editor processes. All 16 concurrent writers on the small fixture and all eight on the large fixture succeeded. Each fixture produced a single digest across cold runs, and the original databases retained their input hashes.

| Metric (p95) | 4,096 files | 32,768 files |
|---|---:|---:|
| Capture a scope query | 0.24 ms | 0.25 ms |
| Match all file paths | 5.57 ms | 49.17 ms |
| Cold database worker, including publication | 160.11 ms | 1,047.75 ms |
| Warm database preparation | 0.24 ms | 1.97 ms |
| Peak parent RSS | 23.25 MiB | 84.74 MiB |

The Linux host integration suites passed seven Telescope cases and 22 explorer cases. A live clangd 23.1.0 session attached, switched scope, answered hover and reattached with the full compilation database after disabling Scoper. Fresh 0.5.9 selected a saved scope and opened the chosen file. These checks exercise local workspaces. The timing fixture measures backend and worker behavior separately from terminal rendering.

A separate Telescope replay on `b2e3081` alternated two grep queries 25 times on a 511-file tree with 255 excluded matches, then checked an empty-result query. Time from prompt change to the first eligible results-buffer row was 4.28 ms median and 7.28 ms p95, compared with 6.94 ms and 11.92 ms on the pinned reference. Both used the same Telescope build and ripgrep. The probe observes Neovim’s results buffer before terminal paint. [Picker samples](../validation/linux-telescope.json)

[Small samples](../validation/linux-standalone-small.json) · [Large samples](../validation/linux-standalone-large.json)

## Extracted plugin review

The same Linux x86-64 machine ran the shared-core branch at `1a74c8b` and the updated plugin at `3e82c35`, using Neovim 0.12.6 and ripgrep 15.2.0. Each revision ran 25 fresh editors on the 4,096-file fixture and seven on the 32,768-file fixture. Runs were sequential by revision. The fixtures include two compile commands per translation unit. Workloads with fewer duplicate paths or longer compiler arguments can produce different timings.

| Median operation | 4,096 files before | 4,096 files after | 32,768 files before | 32,768 files after |
|---|---:|---:|---:|---:|
| Match every path, ms | 33.40 | 17.67 | 257.44 | 122.03 |
| Cold synchronous prepare, ms | 128.91 | 46.13 | 1,291.27 | 476.23 |
| Cold worker prepare, ms | 137.08 | 63.14 | 1,386.21 | 625.05 |
| First warm prepare after a cold call, ms | 0.152 | 0.114 | 0.141 | 0.182 |
| Parent peak RSS, MiB | 23.23 | 23.23 | 103.58 | 110.04 |

The updated plugin produced one byte digest per fixture across synchronous, cached, worker and concurrent results. The branch previously produced 40 digests on the small fixture and 17 on the large one. All 20 concurrent writers succeeded for the updated plugin, and both source databases retained their original hashes in each run. The largest fixture used about 6.5 MiB more peak parent memory and its first warm cache hit took 0.041 ms longer. The JSON report includes p95 values, raw samples, tool versions and source revisions. [Before and after samples](../validation/linux-review.json)

Run `python validation/baseline.py . --candidate --strict --runs 25 --pairs 8` for the small profile. Use `python validation/baseline.py . --candidate --strict --units 32768 --runs 7 --pairs 2` for the large profile. The historical measurements below characterize the original pinned implementation.

## Historical reference runs

Linux x86-64, kernel 6.18.57, glibc 2.41, four CPUs of cgroup quota, Python 3.12.14, upstream Neovim 0.12.6 release and ripgrep 15.2.0. The Neovim archive matched its release SHA-256. The source revision is `f08e94ad5bdea6c0bf70db1ff043f2c440eb9b32`. Plenary resolved to `74b06c6c75e4eeb3108ec01852001636d85a932b`. The fixture driver itself uses the standard library and the reference plugin without Plenary or user configuration.

| Suite | Local result and coverage |
|---|---|
| 25 standalone reference spec files | Plenary reported 398 successes, zero failures/errors, one native-Windows case marked pending on Linux. |
| Real host Telescope + ripgrep | 7 passed. File and live-grep jobs, brace/negated-class excludes, file-only scope, bounded roots, real fzf row parser, paths the backend expands, filename-only grep. |
| Real host Scoper explorer | 22 passed. Optional markers and filtering, redraw, directories/ancestors, disabled state and invalidation. |
| Adjacent host tests | 7 current-file search and 12 tab/session-scope cases passed. These check separate host features. They are excluded from the Scoper-specific totals. |
| Generated reference fixture | Ran the 4,096-file and 32,768-file profiles below. Compared complete retained JSON records in order for synchronous preparation, cached readback and the actual headless worker. Independently hashed both original databases before and after. |
| Existing upstream CI | At this SHA the full host suite passed on Ubuntu and standalone Scoper suites passed on Windows and Ubuntu. macOS in that workflow ran offline-seed tests. The manual Windows PDB/clangd job was skipped. [Upstream run](https://github.com/abhi-k9/nvim-config/actions/runs/46204056779) |

The first clean host bootstrap logged an optional MasonUpdate build error. The selected integration tests completed. They do not validate the entire installed toolchain. LSP restart tests exercise the real adapter control flow with controlled clients, workers and clocks. Live compiler execution, native Visual Studio, clangd indexing latency, WSL path interop and network-share locking require separate runs.

### Characterization by contract

| Contract | Executable evidence |
|---|---|
| Global cwd, overrides, config precedence, strict JSON, export/import, last good config | `state_spec`, `init_spec`, `project_config_spec`, `state_contract_spec` |
| Scope CRUD, disabled vs enabled-empty, exclusion precedence, dedup, relative/absolute paths, persistence, public returns | `commands_spec`, `state_spec`, `state_contract_spec`, new explicit build/scope round-trip |
| LPeg glob language, outside/overlapping roots, path identity, symlinks, aliases, conservative directory filtering | `path_spec`, `glob_roots_spec`, `unc_globs_spec`, `short_paths_spec`, `scope_query_spec` |
| Tool arguments, candidate discovery, real file/grep results, fallback and replacement refusal | `pickers_spec`, `picker_query_spec`, host `scoper_telescope_spec`, generated candidate counts |
| Missing/explicit/ambiguous/renamed builds, resolver invocation limits, CDBs, mode and command composition | `database_spec`, `pipeline_resolution_spec`, `lsp_spec`, `lsp_modes_spec`, two synthetic C++ build variants |
| Cold, warm, changed, missing and corrupt cache objects, original file integrity, order, response flags, duplicate TUs | `cache_names_spec`, `cache_failure_spec`, `lsp_spec`, generated oracle and concurrent cache readers/writers |
| Bad state, blocked/failed persistence, unsaved edits, multi-process conflict, dead/live/foreign lock | `state_io_spec`, `state_concurrency_spec`, its real `state_writer.lua` child |
| Delayed selectors, inflight cancellation, strict prepare, shutdown/reattach, option ownership and reconfiguration | `context_spec`, `lsp_inflight_spec`, `lsp_lifecycle_spec`, `lsp_modes_spec`, `lsp_spec` |
| Backend interaction, help, plain multiselect and escaping | `ui_spec`, `util_spec`, host explorer and Telescope specs |

### Timing method

Each Linux sample launches a fresh editor with an empty Scoper cache and private state. The same generated source tree is reused, so “cold” refers to Scoper's cache. Filesystem pages may be warm. C++ units have spaces in their paths and two entries per TU, one argv and one command string, in each of debug and release. `src/hot/**/*.cpp` admits half of the candidate files before the `generated` exclusion. The small fixture retains 3,072 of 8,192 database entries (1,874,940 input bytes). The large fixture retains 24,576 of 65,536 (15,182,748 bytes). These are synthetic projects with short compiler flags. They do not model a production build's longest command lines.

| Operation | 4,096 files, 25 samples median / p95 | 32,768 files, 7 samples median / max |
|---|---:|---:|
| Empty headless Neovim process, wall ms | 7.65 / 7.88 | 7.75 / 10.98 |
| Select named scope including save/event, ms | 1.04 / 1.20 | 0.69 / 0.88 |
| Capture bounded query, ms | 0.119 / 0.222 | 0.115 / 0.171 |
| Match all file paths with one captured predicate, ms | 32.33 / 35.48 | 243.18 / 298.04 |
| rg file candidates, first line / total, median ms | 3.21 / 4.92 | 3.50 / 10.39 |
| rg grep candidates, first line / total, median ms | 3.08 / 10.35 | 2.83 / 93.90 |
| Cold synchronous CDB prepare, ms | 113.84 / 140.11 | 1,223.84 / 1,268.27 |
| Cold async CDB prepare through real worker, elapsed ms | 125.01 / 137.27 | 1,190.09 / 1,326.13 |
| Warm CDB prepare, ms | 0.158 / 0.264 | 0.153 / 0.340 |
| Parent process peak RSS, MiB | 23.06 / 23.06 | 101.12 / 101.21 |

Scope capture and row matching are timed inside Neovim. The rg rows time backend stdout from launch, including consumption, before exact matcher/UI decoration. Native picker paint and per-keystroke UI latency are unmeasured. Worker time includes async dispatch, publication and callback. RSS is the process high-water mark and excludes simultaneously live child memory. The historical timing run predates the standalone Scoper CLI. The empty-editor measurement is a reference for process costs, not a prediction of Lua or Rust startup. The p95 is nearest-rank; the seven-sample tail is the maximum. [Small samples](../validation/linux-baseline.json) · [Large samples](../validation/linux-large.json)

### Correctness findings

On the small run, 14 of 16 concurrent callers succeeded, two received E739 while the other process created the directory, and every published object read back correctly. On the large run, four of four callers succeeded. Cold output varied across independent processes (20 distinct digests in 25 small runs, six in seven large runs). All complete kept rows and both source hashes matched expectations. Treat either failure of determinism or a rejected valid concurrent request as a defect for the new implementation. The baseline driver's `--strict` option enforces both. Ordinary baseline mode reports the known defects and fails on unexpected errors.

On the first native Scoper matrix run, Ubuntu and Windows passed the pinned suite and generated fixture. The macOS reference suite failed with 71 failed assertions. Paths in failure output show the same temp root as `/var/folders/…` and `/private/var/folders/…` across tempname, cwd and buffer names. The repeat uses a physically spelled TMPDIR for the original suite. Preserve this first run as evidence of alias-sensitive behavior. Test distinct logical project identities separately from comparison of editor-returned aliases during extraction. [First native run](https://github.com/abhi-k9/scoper-lua/actions/runs/46229920760)

The repeat on the same pinned sources passed the reference suite and 128-file, two-build fixture on all three native operating systems. Ubuntu and macOS each reported 398 successful cases and one Windows-only case pending. Windows reported 406 successes. Parsed ordered records and source integrity passed on every host. Three cold preparations yielded three distinct digests on Ubuntu/macOS and two on Windows. One of six macOS concurrent callers reported the known directory race; all six succeeded on Ubuntu and Windows. These are characterization results. The extracted publisher is evaluated separately with strict mode in each native CI job. [Native matrix and job logs](https://github.com/abhi-k9/scoper-lua/actions/runs/46230085803)

## Proposed acceptance gates

Run reference and candidate on the same host/filesystem with equivalent fixtures and a warm OS page cache. Compare at least 25 paired samples for release decisions. These budgets are proposed tolerances, not measurements of a candidate.

- Zero differential mismatches for supported membership, complete ordered CDB rows, original bytes, public command/event outcomes and stale-result rejection. The new publisher must pass strict mode. Vary worker scheduling, cancel during startup/read/publication/delivery, and test concurrent CLI-editor writes.
- At 4,096 files, p95 capture ≤0.30 ms, select ≤1.5 ms, captured batch ≤45 ms and warm in-process prepare ≤0.35 ms. The budgets allow roughly 25–35% over the measured reference tails. No synchronous process launch from a row/redraw callback.
- Cold worker p95 ≤175 ms on the small fixture. Start with ≤1.7 s and parent peak RSS ≤130 MiB on the large fixture. Collect 25 large samples and parent-plus-child memory before setting a total memory release limit. Keep cold work off the editor thread.
- Standalone `version --json` process p95 ≤10 ms on this machine is an initial product target. For real scoped file/grep first result, compare both exact-result pipelines including dispatch and decoding. Budget one CLI startup plus 1.25× the reference first-candidate tail, initially about 15–16 ms on the small tree. Measure on native Windows/macOS and local/network disks before imposing machine-independent thresholds.
- Replay real interactive picker queries while typing and switching scope with the same backend on both integrations. Record p50/p95 to first visible *eligible* result, dropped frames and canceled jobs. Proposed gate is ≤1.25× paired original p95, bounded concurrent jobs and zero obsolete results applied. Include an empty-result search and a query whose earliest candidates are all excluded.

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
one worker. The Neovim 0.13 Linux and Windows jobs run both commands when
the system clangd executable is installed.

On Windows, append a third argument to the second command for the path
to the pinned mason.nvim checkout (see the reference workflow). This run
copies the real server into a temporary versioned package, restricts the
server PATH to Mason's bin and checks the executable and flags at the RPC
boundary before forwarding the launch. The registry fixture works offline.
Run `tests/mason_clangd_spec.lua` for receipt validation and PATH ordering
on any OS, and `tests/lsp_modes_spec.lua` for server environment overrides.
