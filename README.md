# Scoper for Neovim and the command line

Scoper limits file searches, grep results and clangd compilation databases to named project scopes. The plugin and standalone executable share their matcher, project state, writer locks and compilation database preparation.

## Install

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

The release includes all inputs for an offline rebuild with Python 3.9 or newer.

```sh
python scripts/build.py --luvi runtime/luvi --output ./scoper
./scoper version --json
```

On Windows, use `runtime/luvi.exe` and `scoper.exe`. In a source checkout, first run `python validation/runtime.py ./luvi` to download and verify the pinned runtime. A source build discovers ripgrep beside the executable or on PATH.

```sh
nvim --headless --noplugin -u NONE -l tests/run.lua
python validation/workflows.py ./scoper
python validation/baseline.py . --candidate --strict --units 128 --runs 3 --pairs 3
```

The editor suite uses Neovim 0.12.6 and downloads a commit-pinned Plenary on first use. CI exercises the reference matcher, shared storage, both database worker transports, concurrent publishers and an offline install/rebuild on native targets.

- [CLI commands, machine protocol and state migration](docs/interface.md)
- [Architecture and compatibility decisions](docs/architecture.md)
- [Validation results and measurement methods](docs/validation.md)
- [Rollout and editor integrations](docs/rollout.md)
