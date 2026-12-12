# Makefile for scoper-lua — test, lint, format.
#
# Targets:
#   make test    — run plenary specs headlessly (clones plenary if absent)
#   make lint    — luacheck lua/, plugin/, cli/ and tests/
#   make check   — lint + fmt-check
#   make fmt-check — check formatting with stylua
#   make format  — stylua reformat in-place
#   make all     — lint + test
#
# The README's "Build and test" section gives the direct Neovim command
# for contributors running the suite without GNU make.

NVIM      ?= nvim
LUACHECK  ?= luacheck
STYLUA    ?= stylua

.PHONY: test lint format fmt-check check all clean

all: lint test

test:
	$(NVIM) --headless --noplugin -u NONE -l tests/run.lua

lint:
	$(LUACHECK) lua/ plugin/ cli/ tests/

format:
	$(STYLUA) lua/ plugin/ cli/ tests/

fmt-check:
	$(STYLUA) --check lua/ plugin/ cli/ tests/

check: lint fmt-check

# --clean: no user config or plugins (they could install things, or print
# messages). The path never leaves nvim, so output can't corrupt it.
clean:
	$(NVIM) --clean --headless \
		-c "lua vim.fn.delete(vim.fn.stdpath('cache') .. '/config-tests/cache/nvim/test-deps', 'rf')" -c qa
