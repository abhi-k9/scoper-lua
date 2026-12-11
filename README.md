# Scoper for Neovim and the command line

Scoper limits file searches, grep results and clangd compilation databases to named project scopes. The plugin and standalone executable share their matcher, project state, writer locks and compilation database preparation.

## Install

The Neovim plugin requires Neovim 0.12 or newer. The supported release series are 0.12 and 0.13. The standalone CLI runs on its bundled Lua runtime.

Download and unpack the archive for your platform from [GitHub Releases](https://github.com/abhi-k9/scoper-lua/releases). Add its `bin` directory to PATH. Each archive includes Scoper, ripgrep, the Neovim plugin, the Fresh picker, the pinned Luvi runtime and its notices. The Linux x86-64 archive requires glibc and also runs in glibc-based WSL distributions. macOS has separate arm64 and x86-64 archives. Windows uses the x64 ZIP.

Verify the downloaded checksum manifest with the GitHub CLI. Compare your archive with its entry in that manifest. For example, on Linux run these commands in the download directory.

```sh
gh attestation verify SHA256SUMS --repo abhi-k9/scoper-lua --bundle SHA256SUMS.sigstore.json
sha256sum --ignore-missing --check SHA256SUMS
```

On macOS, use `shasum -a 256 <archive>`. In PowerShell, use `Get-FileHash <archive> -Algorithm SHA256`. To uninstall, remove the unpacked directory and its PATH entry. To roll back, point PATH and the editor at the previous installation. Project state persists separately. Follow the [state migration procedure](docs/interface.md#state-migration) if a storage cutover also needs to be reversed.

## Try a scope

Run these commands from a project containing a `src` directory.

```sh
scoper scope create render
scoper include add src
scoper exclude add '**/generated/**'
scoper scope enable
scoper files
scoper grep -F -e viewport
scoper status --json
```

Add the unpacked directory to Neovim’s runtime path or install `abhi-k9/scoper-lua` with your plugin manager. Open the same project root and run `:ScoperFind`. The default store is the per-project store used by Neovim. Existing installations can share an explicit directory through `SCOPER_STATE_DIR`. The [Neovim guide](docs/neovim.md) covers commands, pickers and clangd.

Fresh 0.5.9 users can copy `adapters/fresh/scoper.ts` to the `plugins/` directory shown by `fresh --cmd config paths`. With Scoper on the workspace PATH, restart Fresh and run **Scoper: Find File**. Choose a saved scope, filter its files by typing, and select a result to open it. The picker leaves the active scope and clangd configuration intact.

## Build and test

Run these commands from the root of a `scoper-lua` checkout with Git and a supported Neovim on PATH. CI runs the editor suite on 0.12.0 and 0.13.0 across native targets, and on 0.12.7 on Linux. The runner fetches its pinned copy of Plenary on first use and loads the plugin from the checkout.

```sh
nvim --headless --noplugin -u NONE -l tests/run.lua tests/path_spec.lua
```

A passing run reports zero failures and errors. Omit `tests/path_spec.lua` to run the full editor suite.

To work on the standalone CLI or a module shared by both hosts, add Python 3.9+ and ripgrep (`rg`) to PATH. The first command downloads Luvi, the runtime that runs Lua outside Neovim, and checks its SHA-256 digest.

```sh
python validation/runtime.py ./luvi
python scripts/build.py --luvi ./luvi --output ./scoper
./scoper version --json
python validation/workflows.py ./scoper
```

The version command returns `"ok": true`. The workflow test runs the CLI and Neovim against a temporary project and checks search results, database output and shared state. Rebuild the executable after editing Lua so this test exercises your changes in both hosts. On Windows, use `./luvi.exe` and `./scoper.exe` throughout. For an offline rebuild from an unpacked release, use its bundled `runtime/luvi` or `runtime/luvi.exe` as the build input.

For a database change, run the cold-cache fixture. It checks the retained records and their order, verifies that concurrent workers publish identical output, and checks the source database digest after the run.

```sh
python validation/baseline.py . --candidate --strict --units 128 --runs 3 --pairs 3
```

Set `SCOPER_EXECUTABLE` to the absolute path of your freshly built CLI to exercise it as Neovim’s database worker in this fixture.

## Where to start in the code

Neovim loads the shared modules from `lua/scoper/`. The standalone CLI runs those same files with its own filesystem, JSON and process services. When adding a shared module used by the CLI, include it in `SHARED` in the build script so it ships in the executable. [CLI entry point](cli/main.lua) · [Build script](scripts/build.py)

| If you’re changing… | Follow this path |
|---|---|
| Cold database preparation | `cdb.run` supplies the scope predicate, checks source freshness and publishes the result. `records.encode_file` reads and validates the compilation records and returns the filtered JSON in source order. [Worker](lua/scoper/cdb.lua) · [Record reader](lua/scoper/records.lua) |
| Bulk file or grep results | Start with the output format in `cli/command.lua`. The search runner applies the scope to ripgrep’s output. It tries the compact-event parser for common grep records and uses the general decoder when the layout differs. [Command](cli/command.lua) · [Search runner](cli/search.lua) · [Event parser](cli/rg_json.lua) |
| Large IDs in saved state | Both hosts read and write state through `state_json.lua`. The codec keeps the original digits for large numbers, and migration compares the encoded documents. The workflow test edits a 33-digit ID’s surrounding state through both hosts and checks the ID on disk. [State codec](lua/scoper/state_json.lua) · [Migration](lua/scoper/migration.lua) · [Regression test](validation/workflows.py) |

- [CLI commands, machine protocol and state migration](docs/interface.md)
- [Architecture and compatibility decisions](docs/architecture.md)
- [Validation results and measurement methods](docs/validation.md)
- [Rollout and editor integrations](docs/rollout.md)
