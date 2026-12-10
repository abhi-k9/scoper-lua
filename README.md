# Scoper for Neovim and the command line

Scoper limits file search, grep and clangd compilation databases to named project scopes. The Neovim plugin lives at the root of this checkout. The standalone executable shares its path and scope matcher with the plugin.

## Use the plugin

Add this checkout to Neovim’s runtime path or install it with your plugin manager. Run `:ScoperNew render`, `:ScoperAdd src/render`, and `:ScoperToggle` to enable a scope. Use `:ScoperFind` to search it. The [Neovim guide](docs/neovim.md) covers installation, scope management, pickers and clangd.

## Build the standalone matcher

Run these commands from the checkout with Python 3.9 or newer. The first command downloads the checksum-pinned Luvi 2.15.0 runtime. For an offline build, pass an existing Luvi executable to the second command. On Windows, use filenames ending in `.exe` for both executables.

```sh
python validation/runtime.py ./luvi
python scripts/build.py --luvi ./luvi --output ./scoper
./scoper version --json
```

Use `scoper api --protocol 1` to submit one UTF-8 JSON request on stdin. It supports `scope.match` for batch membership and `scope.query` for bounded search roots. See the [protocol and request example](docs/interface.md).

## Test this checkout

```sh
nvim --headless --noplugin -u NONE -l tests/run.lua
python validation/baseline.py . --candidate --strict --units 128 --runs 3 --pairs 3
```

The headless suite downloads a commit-pinned Plenary on its first run. The second command requires Git and ripgrep. It exercises both compilation database writers and verifies their output against an independent Python oracle. CI also builds the packaged matcher and compares it with the historical Neovim implementation on Linux, macOS and Windows.

The extracted plugin incorporates fixes from the [maintained host plugin at the reviewed revision](https://github.com/abhi-k9/nvim-config/tree/27f1f799663f8cb9e1a74ae49369ef0b54b5a9a5/scoper.nvim).

## Design and reference material

- [Existing behavior and dependency boundaries](docs/reference-behavior.md)
- [Reference tests, performance and confirmed issues](docs/validation.md)
- [Architecture decision, alternatives and storage migration](docs/architecture.md)
- [Proposed CLI and versioned machine interface](docs/interface.md)
- [Implementation sequence and editor feasibility](docs/rollout.md)

## Reproduce the baseline

Use Python 3.9+, Git, Neovim 0.12.6 and ripgrep. Run from this repository. The checkout commands require network access. An existing clean checkout at the same revision works offline.

```sh
git clone https://github.com/abhi-k9/nvim-config.git reference
git -C reference checkout --detach f08e94ad5bdea6c0bf70db1ff043f2c440eb9b32
python validation/baseline.py reference --runs 25
```

The driver checks the Git revision and plugin working tree, creates temporary stores and caches, generates two C++ builds and compares the filtered databases to an independently constructed expected sequence. It verifies both source files byte-for-byte, both command representations, arguments with spaces, response files, duplicate translation units, cache reuse, captured scope lifetime, build selection, toggle and reload. Each sample starts a fresh editor. Concurrent runs share cache storage across real editor and worker processes. `--strict` additionally requires a single output digest and zero cold directory-creation failures. Unexpected errors and incorrect outputs always fail. The historical timing profiles contain raw samples for [4,096 files](validation/linux-baseline.json) and [32,768 files](validation/linux-large.json).

Run the historical plugin suite from the reference checkout's `scoper.nvim` directory with `nvim --headless --noplugin -u NONE -l tests/run.lua`. From the reference checkout root, run `nvim --headless --noplugin -u NONE -l scoper.nvim/tests/run.lua tests/scoper_telescope_spec.lua` for real host integration. Substitute `tests/scoper_explorer_spec.lua` for explorer behavior. The reference suite normally fetches Plenary on the first run. The workflow preseeds the observed revision. Host tests additionally need the plugins from the reference lockfile, or the host's documented offline seed.

The GitHub Actions matrix runs the reference suite and a smaller generated fixture on Linux, macOS and Windows. Wall-clock thresholds belong on matched machines. The matrix checks correctness.
