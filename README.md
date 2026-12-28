# Scoper for Neovim and the command line

Scoper limits file searches, grep results and clangd compilation databases to named project scopes. The plugin and standalone executable share their matcher, project state, writer locks and compilation database preparation.

In Neovim, run `:ScoperShow` to inspect the current file, edit the scope or select a build. Press `i` for [recorded compilation commands](docs/neovim.md#inspect-compilation-commands), `b` for compilation databases, `r` to refresh status, or `x` to cancel active preparation. See `:help scoper` for the command reference. For large workspaces, see the [paired measurements and reproducible fixtures](docs/scale.md).

## Install

The plugin supports **Neovim 0.12.x and 0.13.x**. The minimum version is 0.12.0. The standalone CLI includes its own Lua runtime and runs without Neovim.

- **Neovim only** — Follow the [lazy.nvim setup](docs/neovim.md#install-lazynvim). The plugin can prepare clangd databases in a headless Neovim process without installing the CLI.
- **CLI or offline installation** — Use a release archive. The same archive provides the plugin and an optional database worker for Neovim.

Download and unpack the archive for your platform from [GitHub Releases](https://github.com/abhi-k9/scoper-lua/releases). Add its `bin` directory to PATH. Each archive includes Scoper, ripgrep, the Neovim plugin, the Fresh picker, the pinned Luvi runtime and its notices. The Linux x86-64 archive requires glibc and also runs in glibc-based WSL distributions. macOS has separate arm64 and x86-64 archives. Windows uses the x64 ZIP.

Verify the downloaded checksum manifest with the GitHub CLI. Compare your archive with its entry in that manifest. For example, on Linux run these commands in the download directory.

```sh
gh attestation verify SHA256SUMS --repo abhi-k9/scoper-lua --bundle SHA256SUMS.sigstore.json
sha256sum --ignore-missing --check SHA256SUMS
```

On macOS, use `shasum -a 256 <archive>`. In PowerShell, use `Get-FileHash <archive> -Algorithm SHA256`. To uninstall, remove the unpacked directory and its PATH entry. To roll back, point PATH and the editor at the previous installation. Project state persists separately. Follow the [state migration procedure](docs/interface.md#state-migration) if a storage cutover also needs to be reversed.

This guide describes the checkout. The v0.2.1 archives predate the help file,
`:ScoperExplain`, `scope explain`, `doctor` and the v2 worker. Compilation inspection also requires a newer checkout. Check
`scoper version --json` for capabilities. To use the full set together,
[build from this checkout](#build-and-test) and load its plugin.

## Try a scope

Run these commands from the root of a project containing a `src` directory. Creating a scope also selects it. The example saves the selection for this project.

```sh
scoper scope create render
scoper include add src
scoper exclude add '**/generated/**'
scoper scope enable
scoper files
scoper grep -F -e viewport
scoper status --json
```

With a current build, run `scoper scope explain src/generated/viewport.cpp`.
The explanation should name `src` and `**/generated/**`. The path need not exist.

For a directory named `lib[ab]`, use its quoted absolute path to [include
it literally](docs/interface.md#explain-a-path). The relative pattern
`lib[ab]` selects `liba` and `libb`.

Expect files under `src` with generated directories excluded. A grep with no matches exits with code 1. Run `scoper scope disable` to turn filtering off while keeping the saved scope.

For an unpacked release, put these lines in your Neovim configuration and replace the path with the directory containing `lua/`, `plugin/` and `bin/`.

```lua
vim.opt.runtimepath:prepend("/absolute/path/to/scoper")
require("scoper").setup()
```

Open Neovim at the same project root. Run `:ScoperShow` to confirm the active scope and `:ScoperFind` to search it. If the editor was already open, use `:ScoperReload` to read changes saved by the CLI. Both use the same project state by default. For a custom location, set [`SCOPER_STATE_DIR`](docs/interface.md#state-migration) in both environments.

If the two hosts disagree, run [`scoper doctor --json`](docs/interface.md#diagnose-state-problems) from the same root. It checks the original and migrated stores without changing them.

Fresh 0.5.9 users can copy `adapters/fresh/scoper.ts` to the `plugins/` directory shown by `fresh --cmd config paths`. With Scoper on the workspace PATH, restart Fresh and run **Scoper: Find File**. Choose a saved scope, filter its files by typing, and select a result to open it. The picker leaves the active scope and clangd configuration intact.

## Quick reference

| Task | Neovim | CLI |
|---|---|---|
| Inspect the active scope | `:ScoperShow` | `scoper status` |
| Switch to a saved scope | `:ScoperUse render` | `scoper scope select render` |
| Explain a file decision | `:ScoperExplain src/main.cpp` | `scoper scope explain src/main.cpp` |
| Find files | `:ScoperFind` | `scoper files` |
| Search file contents | `:ScoperGrep viewport` | `scoper grep -e viewport` |
| Inspect compilation flags | `:ScoperCompileInfo` | `scoper compile-info src/main.cpp` |
| Select a build | `:ScoperDatabase build/debug` | `scoper database select build/debug` |

Use `:ScoperCompileInfo src/main.cpp` to inspect another file. Cycle through
duplicate entries with `]c` and `[c`. A header can have zero exact entries
even if clangd infers a command. The view separates recorded flags from
scope decisions. Treat both the view and [CLI output](docs/interface.md#inspect-a-compilation-command)
as sensitive. Neither runs the recorded command.

## Build and test

Run these commands from the root of a `scoper-lua` checkout with Git and a supported Neovim on PATH. CI runs the editor suite on 0.12.0 and 0.13.0 across native targets, and on 0.12.7 on Linux. The runner fetches its pinned copy of Plenary on first use and loads the plugin from the checkout.

```sh
nvim --headless --noplugin -u NONE -l tests/run.lua tests/path_spec.lua
```

A passing run reports zero failures and errors. Omit `tests/path_spec.lua` to run the full editor suite. The runner isolates your Neovim configuration. It needs only this checkout and its test dependencies. See [testing](docs/neovim.md#testing) for Make targets and [validation](docs/validation.md#current-checks) for checks by area.

To work on the standalone CLI or a module shared by both hosts, add Python 3.9+ and ripgrep (`rg`) to PATH. The first command downloads Luvi, the runtime that runs Lua outside Neovim, and checks its SHA-256 digest.

```sh
python validation/runtime.py ./luvi
python scripts/build.py --luvi ./luvi --output ./scoper
./scoper version --json
python validation/workflows.py ./scoper
```

For a full local pass, run `make check` with Luacheck and StyLua installed,
then `make test`. Run `python validation/distribution.py` to check release
inputs and documentation. See the [review checklist](docs/validation.md#review-checklist)
for the cross-host and packaging checks.

The version command returns `"ok": true`. The workflow test runs the CLI and Neovim against a temporary project and checks search results, database output and shared state. Rebuild the executable after editing Lua so this test exercises your changes in both hosts. On Windows, use `./luvi.exe` and `./scoper.exe` throughout. For an offline rebuild from an unpacked release, use its bundled `runtime/luvi` or `runtime/luvi.exe` as the build input.

For a database change, run the cold-cache fixture. It checks the retained records and their order, verifies that concurrent workers publish identical output, and checks the source database digest after the run.

```sh
python validation/baseline.py . --candidate --strict --units 128 --runs 3 --pairs 3
```

To exercise the freshly built CLI as Neovim’s worker, set `SCOPER_EXECUTABLE` to its absolute path. For example, run this from the checkout in a POSIX shell.

```sh
SCOPER_EXECUTABLE="$PWD/scoper" nvim --headless --noplugin -u NONE -l tests/run.lua tests/lsp_spec.lua
```

For a larger comparison, the [compilation database benchmark](docs/cdb-performance.md)
covers 10,000 to 500,000 commands, both workers and a real clangd diagnostic.
The [live client check](docs/validation.md#live-clangd-check) also switches
builds with another project open.

## Where to start in the code

Neovim loads the shared modules from `lua/scoper/`. The standalone CLI runs those same files with its own filesystem, JSON and process services. When adding a shared module used by the CLI, include it in `SHARED` in the build script so it ships in the executable. [CLI entry point](cli/main.lua) · [Build script](scripts/build.py)

| If you’re changing… | Follow this path |
|---|---|
| Database selection and caching | [`preparation.plan`](lua/scoper/preparation.lua) checks for a usable result or builds a job. In Neovim the [pipeline](lua/scoper/pipeline.lua) runs the job, checks for stale replies and reports worker status. The [clangd adapter](lua/scoper/lsp.lua) manages the client. |
| Command inspection | [Exact lookup](lua/scoper/inspection.lua) reads matching records and [compiler hints](lua/scoper/compiler.lua) interpret them. See [worker ownership](docs/architecture.md#command-inspection). |
| Cold database preparation | [`cdb.run`](lua/scoper/cdb.lua) builds a matcher for filtered jobs and publishes the result. [`records.encode_file`](lua/scoper/records.lua) validates each record before scope matching and preserves the order of retained commands. |
| Bulk file or grep results | Start with the output format in `cli/command.lua`. The search runner applies the scope to ripgrep’s output. It tries the compact-event parser for common grep records and uses the general decoder when the layout differs. [Command](cli/command.lua) · [Search runner](cli/search.lua) · [Event parser](cli/rg_json.lua) |
| Large IDs in saved state | Both hosts read and write state through `state_json.lua`. The codec keeps the original digits for large numbers, and migration compares the encoded documents. The workflow test edits a 33-digit ID’s surrounding state through both hosts and checks the ID on disk. [State codec](lua/scoper/state_json.lua) · [Migration](lua/scoper/migration.lua) · [Regression test](validation/workflows.py) |

- [CLI commands, machine protocol and state migration](docs/interface.md)
- [Architecture and compatibility decisions](docs/architecture.md)
- [Validation and measurement methods](docs/validation.md)
