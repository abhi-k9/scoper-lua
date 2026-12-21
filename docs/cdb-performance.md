# Compilation database performance

The [Linux samples](../validation/linux-cdb-matrix.json) compare host pin
`bd2e37b` with the Lua worker changes at `763ebb7`. Both paths use the
same reader and publisher. The companion also performs a capability check
in a fresh editor. The comparison includes intervening changes on `main`
to scope matching and project observation. Configure the worker host
according to availability and trust. These measurements support keeping
both execution paths.

At 500k entries and full retention, median cold preparation fell from
13.94 s to 4.84 s headless and from 13.53 s to 4.59 s with the companion.
Peak worker memory fell by about half on both hosts. At 1% retention,
peak memory barely changed. The biggest savings came from removing
retained-row storage and extra copies of the final array. The separate
phase run also showed variation, including a slower full-retention
headless hash and a roughly flat 25% headless filter. The hash algorithm
and object format are unchanged.

## On-demand inspection

Run this from the checkout in a disposable profile. The fixture writes
synthetic projects and state under a temporary directory, checks match
counts and worker reuse and prints raw JSON samples. Pass an older checkout
as a second argument for the full-stream control alone.

```sh
nvim --headless --noplugin -u NONE -i NONE -l validation/inspection.lua 7
nvim --headless --noplugin -u NONE -i NONE -l validation/inspection.lua 7 /path/to/base
```

Linux x86-64, Neovim 0.13.0, seven trials per size. Times in milliseconds
are median / nearest-rank p95, so p95 here is the slowest observation.
The first row uses `87a344c` and its existing validator and classifier to
select one file in process. The base had no inspector. The next row repeats
that control with the feature checkout. All other timings start at the Lua
API call and end on delivery, including process launch when needed. Changes
to files or project settings happen before timing. The OS page cache is
warm. Cold means no prior inspection process or preparation index.

| Operation | 100 | 8,000 | 25,000 | 60,000 |
|---|---:|---:|---:|---:|
| Full stream on base | 0.27 / 0.58 | 21.20 / 24.52 | 67.24 / 74.42 | 183.09 / 231.24 |
| Full stream on feature | 0.37 / 0.63 | 22.05 / 24.09 | 65.77 / 101.72 | 161.88 / 167.41 |
| First inspection | 14.59 / 17.59 | 36.61 / 42.17 | 94.45 / 110.90 | 230.86 / 273.08 |
| New worker after preparation | 15.66 / 16.47 | 23.60 / 28.58 | 47.71 / 52.66 | 83.92 / 116.40 |
| Repeat | 0.47 / 0.74 | 0.44 / 0.60 | 0.43 / 0.48 | 0.42 / 0.46 |
| Different file | 0.43 / 0.67 | 0.37 / 0.67 | 0.35 / 0.57 | 0.34 / 0.44 |
| Missing header | 0.31 / 0.54 | 0.33 / 0.59 | 0.28 / 0.30 | 0.27 / 0.31 |
| Two records | 0.47 / 0.72 | 0.42 / 0.48 | 0.39 / 1.40 | 0.34 / 0.50 |
| Scope edit | 0.45 / 1.04 | 0.40 / 0.61 | 0.46 / 0.90 | 0.40 / 0.46 |
| Atomic replacement | 0.99 / 1.63 | 28.05 / 35.04 | 105.54 / 158.02 | 293.88 / 353.89 |
| Switch build | 1.06 / 1.51 | 28.83 / 36.53 | 152.20 / 164.63 | 368.28 / 474.00 |
| Return after eviction | 0.95 / 1.11 | 31.19 / 36.42 | 128.00 / 168.98 | 394.19 / 465.09 |
| New project | 14.92 / 18.96 | 42.66 / 55.85 | 107.49 / 114.42 | 270.53 / 396.85 |

The 8,000-entry cold range was 34.14–42.17 ms. Repeats ranged from
0.33–0.60 ms. First inspection, reopening after preparation and changing
projects each launched one worker. The intervening queries launched zero.
The editor made 12 stat, lstat or realpath calls per ordinary request in
this fixture, 8 with the explicit build override, 13 after preparation and
11 in the fresh project. These counts exclude child I/O. Median Linux child
RSS immediately after the first query was 10.1, 13.7, 21.5 and 35.6 MiB
respectively, including the runtime and temporary allocations.

Preparation normally creates a row index at 256 KiB, so the 100-entry
database still streamed after preparation. Repeated scans at 8,000 entries
cost about 21 ms before process startup. Keeping one generation of offsets
in the worker makes different-file lookups cheap without indexing at
startup. An initial 50,000-record cap made repeated 60,000-entry lookups
take 230 ms. The worker now keeps at most 65,536 rows and 8 MiB of normalized
key bytes. Beyond either bound it keeps just the latest target's ranges.
Another target costs a fresh traversal. There is no persistent inspector
index. These observations are local evidence, not CI timing thresholds.

## Cold requests, cache hits and clangd

Each cell shows **pin → candidate**. Times are milliseconds. Memory is
worker peak RSS in MiB. Each value is the median of two runs with reversed
order. Each warm observation is itself the median of nine requests.

| Entries | Kept | Worker | Cold | Warm | Peak MiB | Ready |
|---:|---:|---|---:|---:|---:|---:|
| 10k | 1% | headless | 190.9 → 90.8 | 0.363 → 0.284 | 17.9 → 17.5 | 235.7 → 140.4 |
| 10k | 1% | companion | 128.4 → 103.0 | 0.286 → 0.487 | 15.3 → 15.5 | 191.3 → 148.9 |
| 10k | 25% | headless | 262.0 → 127.6 | 0.340 → 0.588 | 20.8 → 19.2 | 323.2 → 188.6 |
| 10k | 25% | companion | 196.6 → 155.1 | 0.426 → 0.391 | 18.0 → 16.1 | 255.1 → 222.1 |
| 10k | 75% | headless | 184.2 → 118.3 | 0.664 → 0.472 | 27.3 → 21.5 | 337.5 → 214.0 |
| 10k | 75% | companion | 178.2 → 95.3 | 0.429 → 0.300 | 24.4 → 19.7 | 263.7 → 182.2 |
| 10k | 100% | headless | 223.0 → 140.6 | 0.267 → 0.270 | 30.8 → 22.9 | 359.5 → 230.4 |
| 10k | 100% | companion | 342.8 → 97.1 | 0.354 → 0.240 | 28.7 → 19.7 | 480.9 → 191.8 |
| 100k | 1% | headless | 1284.7 → 672.0 | 0.303 → 0.163 | 30.2 → 29.8 | 1352.6 → 717.1 |
| 100k | 1% | companion | 1370.4 → 667.6 | 0.173 → 0.374 | 26.8 → 27.4 | 1458.5 → 771.2 |
| 100k | 25% | headless | 1494.0 → 819.0 | 0.180 → 0.177 | 54.7 → 37.2 | 1794.7 → 1096.4 |
| 100k | 25% | companion | 1475.5 → 1025.4 | 0.183 → 0.168 | 50.2 → 34.6 | 1787.6 → 1356.0 |
| 100k | 75% | headless | 1938.3 → 916.2 | 0.176 → 0.248 | 125.7 → 66.4 | 2535.4 → 1417.5 |
| 100k | 75% | companion | 1816.9 → 893.3 | 0.207 → 0.208 | 121.0 → 62.8 | 2541.3 → 1435.0 |
| 100k | 100% | headless | 2066.4 → 938.1 | 0.202 → 0.268 | 161.9 → 92.9 | 2830.9 → 1819.2 |
| 100k | 100% | companion | 2920.1 → 1020.1 | 0.328 → 0.356 | 156.9 → 85.4 | 3913.6 → 2129.1 |
| 500k | 1% | headless | 5327.3 → 2402.0 | 0.363 → 0.297 | 30.2 → 29.6 | 5423.8 → 2509.4 |
| 500k | 1% | companion | 4122.2 → 2448.9 | 0.244 → 0.390 | 26.9 → 27.3 | 4217.9 → 2525.2 |
| 500k | 25% | headless | 6525.6 → 3511.9 | 0.383 → 0.361 | 205.7 → 92.7 | 7732.5 → 4458.8 |
| 500k | 25% | companion | 6021.2 → 4007.0 | 0.407 → 0.271 | 197.7 → 90.2 | 7018.5 → 6009.3 |
| 500k | 75% | headless | 11243.2 → 6328.1 | 0.286 → 0.453 | 587.5 → 292.7 | 14623.1 → 10758.0 |
| 500k | 75% | companion | 12017.5 → 5480.5 | 0.179 → 0.265 | 576.6 → 290.1 | 16612.4 → 10962.5 |
| 500k | 100% | headless | 13940.1 → 4844.5 | 0.181 → 0.233 | 773.2 → 374.8 | 18431.4 → 9042.6 |
| 500k | 100% | companion | 13534.8 → 4593.2 | 0.606 → 0.230 | 754.0 → 372.7 | 19166.6 → 8418.0 |

Cold starts at the editor request and ends at delivery. Ready uses the
same start, then opens one real source with a fresh clangd. A diagnostic
guarded by `-DFROM_DATABASE` confirms that clangd loaded the published
database. Background indexing, configuration files and clang-tidy were
disabled. Full workspace indexing lies outside the measurement.
Peak RSS is the worker's high-water mark at the end of publication. It
excludes the parent editor and clangd. Dense results still require one
complete JSON string to compute the existing object digest.

Warm timings vary in both directions. To isolate repeated hits from process
startup and clangd teardown, a separate 10k fixture retained 25% of rows.
It primed each editor with 100 requests, then averaged 1,000 warm requests
per editor. Across six runs in rotating order the median cost was 71 µs
at the pin, 80 µs at the branch base `b6885de` and 80 µs at `e8af692`.
The difference from the host pin was already present at the branch base.

All warm calls used four editor `fs_stat` calls and launched zero workers.
Cold workers made 10 `fs_stat` calls at 10k entries and nine at both larger
sizes. These counts cover Lua calls to libuv. The 10k fixture
built a row index. The alternating directory headers pushed both larger
fixtures over the existing 8 MiB limit, so later scopes would scan again.
An unchanged output still uses the warm path.

## Where cold preparation spends time

This separate run uses one pair per cell with the same worker code at
`6533cd3`. Times are milliseconds, **pin → candidate**. The primary run
grouped scanning and encoding. These probes time both final array assembly
and retained-row serialization on either implementation.

| Entries | Kept | Worker | Start | Filter | Serialize | Hash | Publish |
|---:|---:|---|---:|---:|---:|---:|---:|
| 10k | 1% | headless | 30.6 → 17.0 | 233.9 → 66.7 | 2.1 → 0.2 | 0.7 → 0.1 | 2.9 → 3.4 |
| 10k | 1% | companion | 24.0 → 24.7 | 140.7 → 97.6 | 1.0 → 0.3 | 0.0 → 0.0 | 4.9 → 4.8 |
| 10k | 25% | headless | 28.9 → 17.9 | 290.4 → 82.8 | 8.4 → 3.0 | 4.8 → 2.3 | 7.3 → 4.9 |
| 10k | 25% | companion | 30.0 → 25.9 | 202.4 → 107.2 | 14.6 → 4.7 | 0.6 → 0.6 | 11.2 → 4.6 |
| 10k | 75% | headless | 17.9 → 26.2 | 160.8 → 88.3 | 19.7 → 6.0 | 9.1 → 12.0 | 14.9 → 5.7 |
| 10k | 75% | companion | 20.4 → 17.8 | 130.7 → 75.2 | 28.4 → 7.5 | 1.6 → 1.3 | 16.5 → 6.1 |
| 10k | 100% | headless | 17.3 → 19.4 | 148.2 → 84.7 | 33.6 → 9.6 | 10.9 → 14.0 | 11.3 → 5.1 |
| 10k | 100% | companion | 18.5 → 16.6 | 98.9 → 75.4 | 27.8 → 12.4 | 3.0 → 1.6 | 11.1 → 3.8 |
| 100k | 1% | headless | 21.6 → 19.3 | 1069.6 → 585.5 | 4.5 → 2.0 | 1.3 → 1.0 | 4.8 → 1.6 |
| 100k | 1% | companion | 16.6 → 44.7 | 862.5 → 542.1 | 7.2 → 1.8 | 0.2 → 0.2 | 4.1 → 3.3 |
| 100k | 25% | headless | 25.8 → 20.3 | 1480.2 → 642.8 | 87.2 → 28.9 | 110.0 → 30.2 | 25.5 → 8.2 |
| 100k | 25% | companion | 22.0 → 16.2 | 985.9 → 560.5 | 81.5 → 34.7 | 4.9 → 5.8 | 31.0 → 9.1 |
| 100k | 75% | headless | 29.7 → 35.7 | 1696.5 → 886.4 | 334.8 → 129.8 | 86.6 → 93.7 | 58.2 → 25.1 |
| 100k | 75% | companion | 18.2 → 51.3 | 2225.7 → 1592.1 | 686.6 → 314.1 | 15.8 → 85.1 | 68.9 → 162.0 |
| 100k | 100% | headless | 17.2 → 32.3 | 1353.6 → 1226.9 | 345.8 → 236.2 | 120.0 → 191.0 | 61.0 → 42.0 |
| 100k | 100% | companion | 23.1 → 24.0 | 1762.1 → 937.6 | 552.1 → 134.4 | 112.4 → 21.2 | 86.6 → 30.4 |
| 500k | 1% | headless | 25.0 → 31.0 | 8150.4 → 3215.3 | 36.3 → 11.6 | 10.7 → 6.4 | 17.3 → 8.4 |
| 500k | 1% | companion | 43.7 → 22.7 | 5886.3 → 5121.0 | 45.1 → 15.4 | 1.4 → 2.4 | 21.0 → 12.5 |
| 500k | 25% | headless | 21.8 → 39.9 | 7605.0 → 7509.3 | 496.4 → 365.5 | 136.3 → 390.9 | 164.8 → 121.1 |
| 500k | 25% | companion | 21.3 → 70.5 | 6322.9 → 4300.8 | 572.5 → 182.5 | 23.1 → 24.2 | 104.9 → 49.0 |
| 500k | 75% | headless | 23.3 → 43.2 | 11517.6 → 6103.9 | 2869.4 → 1080.1 | 810.7 → 442.4 | 552.8 → 112.5 |
| 500k | 75% | companion | 26.1 → 21.8 | 9257.0 → 4761.7 | 3187.9 → 733.6 | 111.0 → 72.9 | 773.4 → 103.6 |
| 500k | 100% | headless | 48.3 → 17.5 | 10243.2 → 7383.1 | 3361.8 → 1407.2 | 973.4 → 1374.0 | 1215.3 → 240.8 |
| 500k | 100% | companion | 20.8 → 24.4 | 9558.0 → 7013.3 | 3554.7 → 1390.3 | 126.8 → 115.2 | 587.2 → 191.7 |

- Start includes planning, selecting and probing a worker, spawning and
  loading the job up to entry into `cdb.run`.
- Filter includes input reads, validation, compacting argument arrays,
  path matching and building or abandoning the optional row index.
- Serialize covers encoding retained rows and completing the JSON array.
  Hash measures the output SHA-256 separately.
- Publish includes generation checks, directory creation, installing and
  verifying the object, locking and updating metadata. Exit and editor
  delivery account for time beyond these phases.

The host ran Linux x86-64, Neovim 0.13.0, Luvi 2.15.0 and clangd 23.1.0.
The primary run had two logical CPUs available and the phase run had one.
The two series ran on separate CPUs on a shared host. Other activity, OS
page caching, scheduler noise and clock probes affect these short runs.
Use them to identify costs. More repetitions on idle hardware are needed
for release thresholds, tail latency or a choice between worker hosts.

## Additional checks

The [standalone CLI comparison](../validation/performance.py) used seven
fresh processes per revision after warmup, comparing the pin to `e8af692`.
The 32,768-command cold median fell from 176.92 to 158.08 ms. Switching
scopes fell from 96.70 to 87.26 ms. Fresh-process warm hits rose from
13.35 to 14.36 ms. These wall times include starting a new CLI process.

A separate 10k scan escaped a slash in each working directory. Counters
around `Host.json.decode` and `Path.normalize` in the reader and classifier
showed 10,000 → 10 decoder calls and 10,000 → 16 normalizations. With direct
CLI native-directory validation enabled, normalizations fell from 20,000 to
18 after `e8af692`. This last optimization applies to direct CLI jobs. The
editor worker measurements above predate it. Both readers needed ten
`fs_read` calls and no per-row stat, lstat or realpath calls in this probe.

A four-way cache check alternated the pinned and updated plugins and their
headless and standalone workers. A 1% hit reused the same object. Expanding
to 25% reused the row index, and the other revision then reused that output.
Independent SHA-256 checks matched both retained arrays and the source.
The [live client check](validation.md#live-clangd-check) separately verifies
the managed startup gate and client isolation.

## Reproduce

Use a trusted Linux checkout and trusted absolute paths for Luvi and clangd.
The [driver](../validation/cdb_matrix.py) adds timing probes to disposable
copies of each checkout. It fails if the probe sites no longer match.
The [editor fixture](../validation/cdb_matrix.lua) uses isolated XDG paths
and the real asynchronous pipeline.

```sh
git worktree add --detach ../scoper-pin bd2e37b0039be6a7054f8122bf188c0c214379ad
python validation/runtime.py ./luvi
python validation/cdb_matrix.py matrix.json --base ../scoper-pin --pairs 2 \
  --luvi "$PWD/luvi" --clangd /absolute/path/to/clangd
git worktree remove ../scoper-pin
```

Omit `--luvi` for headless only or `--clangd` to skip readiness. Pass
`--sizes 10000` for a smaller run. Database sizes must be multiples of 200.
Each translation unit has two commands, one using `arguments` in a Debug
directory and one using `command` in a Release directory. Relative operands
include spaces and external paths. One source is materialized for diagnostics.
The remaining rows model database scale without a full build tree. Source
hashes vary with the absolute temporary directory. Every pair shares its
fixture. Every trial checks the source hash, exact retained counts and the
full ordered output hash against Python's independently encoded rows.
