# clangd retains workers after rapid document changes and close

Standalone issue draft. No Neovim, plugins, configuration or existing project
are needed. Save [clangd_shutdown.py](https://github.com/abhi-k9/scoper-lua/blob/main/validation/clangd_shutdown.py) and run
with Python 3.9+ and a direct path to the clangd binary.

```sh
python3 clangd_shutdown.py /path/to/clangd --timeout 12
python3 clangd_shutdown.py /path/to/clangd --timeout 12 --wait-symbols
python3 clangd_shutdown.py /path/to/clangd --single
```

The script creates a temporary header, twelve C++ sources and a compilation
database. It initializes the server, then sends didOpen, one full didChange
and didClose per file with no delay. It waits for a successful shutdown
response, sends exit, closes stdin and waits for the child. The second run
waits for a documentSymbol response before each edit. Background indexing,
clang-tidy and user configuration are disabled in both. A timeout returns 1
and kills and reaps only the child of this disposable test. Do not use a
shell launcher. Initialization and protocol work have a separate 30 s limit.

**Expected** — Workers finish and the process exits with code 0 in both cases.

**Observed** — On x86-64 Linux the official 23.1.0 (ea7d852a70e8) and
22.1.6 (fc4aad7b5db3) binaries both acknowledged shutdown and logged
`LSP finished, exiting with status 0`. Both still had 15 threads at 12 s.
Both controls exited cleanly. In a separate sample before shutdown with
`-j=2`, thread count rose from 2 to 14 with the edits and stayed at 2
without them. Timing affects reproduction. The
[Windows audit](https://github.com/abhi-k9/nvim-config/actions/runs/52120615188)
with 23.1.0 and indexing enabled recorded 7 → 19 threads and no exit at 40 s.
The symbol control exited in 2 s. These are bounded observations.

With `--single` the program opens one file containing only
`int f() { return 1; }`, with no header or database. This also reproduced
the stall on both Linux versions. A [native Windows run with 23.1.0](https://github.com/abhi-k9/scoper-lua/actions/runs/52129768360)
also retained both the single-file and twelve-file children through 8 s.
Both Windows symbol controls exited with code 0. The twelve-file default makes the
timing window easier to hit.

## Confirmed Linux stacks

GDB 16.3 sampled the direct child two seconds after exit was sent in a
separate run of each release. Both samples had the same blocked frames
in [TUScheduler.cpp](https://github.com/llvm/llvm-project/blob/ea7d852a70e8bdfaf601d6626a760f9771b2c4b4/clang-tools-extra/clangd/TUScheduler.cpp).

| Threads | Frames from the samples |
| --- | --- |
| Main | `~TUScheduler` at 1660 waiting for `WorkerThreads` |
| 2 AST workers | `run` at 1461 → update task at 949 → `PreambleThread::update` at 460 → condition variable wait |
| 10 AST workers | `run` at 1454 waiting for the semaphore in `support/Threading.cpp` at 60 |

No preamble worker was running in either sample. The two occupied slots
explain the queue with `-j=2`. The samples identify the blocked waits.
They do not establish the exact interleaving that led to them.

## Suspected ordering

* [onShutdown](https://github.com/llvm/llvm-project/blob/ea7d852a70e8bdfaf601d6626a760f9771b2c4b4/clang-tools-extra/clangd/ClangdLSPServer.cpp#L712-L717)
  sets a flag and replies. [ClangdMain](https://github.com/llvm/llvm-project/blob/ea7d852a70e8bdfaf601d6626a760f9771b2c4b4/clang-tools-extra/clangd/tool/ClangdMain.cpp#L1095-L1111)
  logs before destruction and arms a five-minute abort watchdog. The
  [signal path](https://github.com/llvm/llvm-project/blob/ea7d852a70e8bdfaf601d6626a760f9771b2c4b4/clang-tools-extra/clangd/support/Shutdown.cpp#L25-L32)
  can abort on a second shutdown request.
* Opening requests diagnostics explicitly. Closing removes the document.
  In [TUScheduler](https://github.com/llvm/llvm-project/blob/ea7d852a70e8bdfaf601d6626a760f9771b2c4b4/clang-tools-extra/clangd/TUScheduler.cpp#L443-L545),
  stopping the preamble peer clears its pending request and lets its thread
  leave. The [AST worker](https://github.com/llvm/llvm-project/blob/ea7d852a70e8bdfaf601d6626a760f9771b2c4b4/clang-tools-extra/clangd/TUScheduler.cpp#L1395-L1411)
  still drains queued updates. If an open queues a mandatory preamble after
  the peer stops, the change may wait for that request to be consumed.
  The wait in PreambleThread::update does not check Done. The scheduler
  waits for workers during destruction. This ordering fits the controls.
  An instrumented scheduling trace could confirm the order of stop and enqueue.

[clangd#855](https://github.com/clangd/clangd/issues/855) discusses slow
post-exit cleanup on macOS. It does not establish this small edit/close
trigger. Searches of clangd and LLVM issues, open PRs and shutdown and
scheduler history found no exact match or verified fix. LLVM's
[signal handling](https://github.com/llvm/llvm-project/commit/19ac0eaf07)
and [stdlib indexing fix](https://github.com/llvm/llvm-project/commit/b494f67f67)
address different paths. The checked LLVM main TUScheduler.cpp matched
23.1.0 byte for byte.
