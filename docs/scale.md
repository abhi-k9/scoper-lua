# Mixed C++ workspace measurements

Measured on Linux x86-64, Neovim 0.13.0, from the same machine and filesystem.
Each cell gives **base → candidate**, in milliseconds except peak RSS.
The baseline is [f680b42](https://github.com/abhi-k9/scoper-lua/commit/f680b42a42712de9b59c6aa419418cad97689144).
The measured implementation is [b84ab81](https://github.com/abhi-k9/scoper-lua/commit/b84ab8185e2d739c57f489040011a2a71f7973af).
A subsequent change preserves absolute bracket inputs on scope edits. The
fixture uses relative inputs without brackets.

| Operation | 1,000 rows | 10,000 rows | 100,000 rows |
|---|---:|---:|---:|
| Query construction including probes | 1.089 → 0.849 | 1.760 → 1.614 | 1.485 → 1.476 |
| Path decisions | 7.74 → 4.71 | 51.97 → 25.24 | 497.12 → 215.53 |
| Explorer directory decisions | 8.74 → 2.36 | 98.77 → 18.06 | 867.48 → 168.13 |
| Cold filter and publication | 12.57 → 11.20 | 97.53 → 76.80 | 1,000.19 → 702.82 |
| Warm hit | 0.261 → 0.267 | 0.269 → 0.223 | 0.302 → 0.267 |
| Different scope, same source | 11.46 → 8.69 | 72.74 → 43.95 | 742.59 → 443.38 |
| Neovim peak RSS, KiB | 12,544 → 12,544 | 16,788 → 16,800 | 47,996 → 48,208 |

These are medians of five alternating pairs. Each process gets empty XDG
directories. Cold means an empty Scoper cache. OS pages can be warm. Each
fixture creates 1,000 real directories split between the project and a
sibling generated source tree. The database mixes command strings and argv
arrays. The largest fixture repeats each translation unit with a distinct
command and output. Each scope admits 100 directories and keeps 10% of rows.
The harness checks every path decision, every pruned directory and the ordered
output IDs on disk. Warm runs must reuse the cold object. The two larger
sources built and reused a row index. The smallest stayed below its threshold.

Both revisions made 100 stat calls for the 100 unique query roots. Automatic
discovery used three stats and two readdir calls including end of directory.
An ordered list repeating the same three directory/file choices 40 times
used 160 → 3 stats. The explorer measurement covers pruning predicates over
unique directory paths. It excludes rendering and physical directory walks.
Peak process memory includes all phases and did not materially shrink.

## Standalone CLI

[The CLI benchmark](../validation/performance.py) measures entire processes,
including JSON transfer. These are seven-pair medians after warmup. The
database has 32,768 rows and the match request contains 16,384 paths.

| Operation | Base ms | Candidate ms |
|---|---:|---:|
| Cold | 152.04 | 146.76 |
| Switch | 89.19 | 85.05 |
| Warm | 12.28 | 12.33 |
| Match | 57.30 | 52.23 |
| Grep including traversal | 29.90 | 25.70 |

The largest gains here are in mixed-root editor workloads. Short timings,
particularly warm hits, are sensitive to system load. These results do not
estimate editor redraw latency or performance on Windows network shares.

## Reproduce

Use a clean baseline checkout at the revision above and build both CLIs with
the same verified Luvi runtime as described in the [README](../README.md).
Run from the candidate checkout with Neovim and ripgrep on PATH.

```sh
python validation/scale.py ../baseline --pairs 5
python validation/performance.py ./scoper --base ../baseline/scoper --output performance.json
```
