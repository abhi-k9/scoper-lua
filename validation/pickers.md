# Replaying Neovim picker filters

Run from the candidate checkout with Python 3.9+, Git, Neovim and ripgrep on
PATH. Use a POSIX host with directory symlinks. Point these variables at local
Git checkouts of the optional backends. The [sample file](linux-pickers.json)
records their revisions. No editor plugins are installed by the driver.

~~~sh
export PLENARY=/path/to/plenary.nvim
export TELESCOPE=/path/to/telescope.nvim
export FZF_LUA=/path/to/fzf-lua
python3 validation/pickers.py /path/to/clean-baseline /tmp/pickers.json --pairs 5
~~~

For a quick check use `--sizes 10000 --pairs 1`. For the dependency-free
fallback use `--backends native` without setting the three variables.

## What the clock covers

Each pair uses the same project path and input rows in fresh editors.
The driver alternates which checkout goes first. The timer starts at the
public find or grep adapter with backend modules loaded. It includes query
construction and the filter, including default Telescope entry creation
and fzf-lua decoration of eligible rows. First means the first returned
eligible entry or the first successful native predicate. Total ends when
the stream is exhausted or native find returns its first eligible file.

To isolate this work, the fixture supplies the state definition, producer
streams and UI sinks. It excludes editor startup, disk refresh, enumeration
by rg, findfile or vimgrep, terminal rendering and opening the selected
file. Native findfile still materializes its list in real use. The timings
measure the work Scoper does with that list. Native grep receives five hits
per buffer, as do both live grep adapters. The oracle checks each accepted
index and its order, or the exact first native filename.

Sparse admits every 100th file. Mostly admits nine of ten. Rejected rows
include nested generated and vendor components. Other inputs include
overlapping globs, repeated includes, overlapping external roots, a real
directory link and filenames with literal brackets, a dollar sign and
spaces. The Windows series replays drive and separator spellings through
the shared matcher on Linux. Native Windows filesystem and UI behavior
require separate testing.

A separate instrumented run counts query construction, Path.normalize,
Lua calls to libuv stat, lstat, access and realpath, filename conversion
and buffer lookups. These counters exclude calls inside Neovim's C code.
Retained KiB measures the change in Lua heap after two full collections,
with the producer data held live and UI results released. It includes
library caches, interned strings, hash table capacity and JIT bookkeeping.
It cannot measure peak resident memory or identify a leak by itself.

## Implementation notes

- Each command already compiled one query. A second cache spanning queries
  would risk stale filesystem decisions. Reuse identical regions only within
  the same query. Missing includes still contribute one diagnostic each.
- Telescope keeps user-provided entry makers and indexes in control. The
  normal file filter reuses the membership key for checking search roots
  and .git components. Every external root can still veto a result.
- Only a raw, explicitly delimited ripgrep color layout can bypass the
  fzf-lua action parser. The original row goes through its normal decorator.
  Ambiguous paths and other layouts use the backend parser. Buffer lookups
  and realpath calls for preview or selection still belong to the backend.
- Native find stops at the first eligible result for the prompt. The
  diagnostic helper can still count distinct files. Native grep compacts
  the private quickfix copy in order and remembers one buffer decision.
  The callbacks keep the opening scope. A closed source window or a
  cancelled prompt prevents editing.

## Linux sample

The [raw pairs and summaries](linux-pickers.json) cover all 42 cases.
The base is the supplied host revision. The measured candidate contains
the runtime changes and replay harness. Subsequent driver changes make
dependency checks conditional on selected backends. The three groups
(fzf, Telescope, native plus Windows) ran concurrently on separate logical
CPUs. Each series has five timed pairs and a separate counter pass.
Paired deltas subtract the baseline from the candidate for each pair.
Nearest-rank p95 equals the maximum with five samples. Treat it as a
description of this run. First-result times in particular vary between
fresh processes.

The following times are in milliseconds for 500,000 rows. The first-result
column and both total columns show medians. Brackets give the range.

| Adapter | Density | First, base → head | Total, base [min–p95] | Total, head [min–p95] |
|---|---|---:|---:|---:|
| Telescope find | sparse | 3.11 → 2.72 | 3,102.27 [3,031.20–3,632.51] | 1,202.64 [1,080.91–1,446.67] |
| Telescope find | mostly | 1.67 → 1.54 | 4,550.74 [4,468.97–4,594.02] | 3,115.34 [2,883.02–3,233.29] |
| Telescope grep | sparse | 2.92 → 2.88 | 1,241.54 [1,226.09–1,478.47] | 994.35 [945.49–1,215.41] |
| Telescope grep | mostly | 1.67 → 1.64 | 1,526.67 [1,507.44–1,679.74] | 1,137.99 [1,101.69–1,193.59] |
| fzf-lua find | sparse | 3.82 → 3.40 | 3,312.38 [3,064.31–3,505.04] | 1,035.86 [1,013.08–1,253.52] |
| fzf-lua find | mostly | 2.42 → 2.86 | 5,539.68 [5,337.10–5,662.93] | 4,081.80 [3,722.52–4,157.57] |
| fzf-lua grep | sparse | 19.17 → 2.93 | 22,056.43 [20,872.62–22,911.11] | 473.04 [446.60–486.09] |
| fzf-lua grep | mostly | 2.30 → 2.14 | 24,332.17 [24,040.16–25,952.99] | 4,111.53 [4,004.16–4,235.91] |
| Native find | sparse | 213.18 → 4.03 | 213.19 [193.17–231.52] | 4.04 [3.47–4.72] |
| Native find | mostly | 197.53 → 2.66 | 197.54 [163.13–224.39] | 2.67 [2.53–3.31] |
| Native grep | sparse | 5.64 → 2.85 | 1,599.64 [1,334.00–1,604.05] | 141.89 [115.92–177.85] |
| Native grep | mostly | 2.17 → 2.23 | 1,788.31 [1,741.20–2,129.15] | 335.28 [320.98–355.43] |
| Windows matcher | sparse | 3.23 → 2.88 | 6,463.81 [6,212.04–6,715.45] | 4,873.16 [4,522.31–5,192.16] |
| Windows matcher | mostly | 1.28 → 1.32 | 6,512.93 [6,373.91–6,916.47] | 5,444.15 [5,247.19–5,982.99] |

### Probe and memory checks

At 500k mostly included rows, Telescope find went from 950,058 to 500,021
normalizations. Native grep went from 500,000 to 100,000 buffer name reads.
The fzf-lua grep replay went from 1,500,005 stat calls to five root checks.
Its synthetic filenames had no loaded buffers, so both sides recorded zero
realpath calls. A separate check with a loaded file and 10,000 repetitions
of its actual colorized rg row found 30,000 stat and 10,000 realpath calls
in the baseline transform, and zero of either in the candidate transform.

Total filtering medians improved across the matrix. First results varied.
For example, mostly included fzf-lua find at 500k rose from 2.42 to 2.86 ms.
The largest retained heap shifts were also on mostly included 500k streams.
Telescope grep fell from 8,273 to 77 KiB. **fzf-lua grep grew from 160 to
8,343 KiB** with the producer still live. In a separate diagnostic, removing
the fixture references and collecting six times left about 815 KiB above
pre-fixture startup on the baseline and 781 KiB on the candidate, with
the transform still reachable. The additional 8 MiB disappeared when the
input was released. There is no per-row cache or forced garbage collection
in the plugin. Recheck memory with the target UI and its own row lifetime.
